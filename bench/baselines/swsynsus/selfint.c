/* selfint.c - self-interference on a host data path, without any protocol.
 *
 * The claim it tests (bench/EVALUATION.md, C8 / S1): a host's timing tail
 * grows with the load of its OWN data path - the frames it sends and receives
 * and the payload it copies compete with its timing-critical threads for the
 * same cores' neighbours, caches, memory controller and PCIe. A software
 * dataplane for a synchronous protocol (SW-Synsus) is exactly that host, so the
 * bound its rounds need grows with its own load.
 *
 * Two hosts, the same program on each, every thread pinned:
 *
 *   PTX   the timing-critical sender: a 64-B probe at every multiple of
 *         --probe-ns on the PHC, t_sched; it spins to t_sched, stamps t_post,
 *         posts the probe (its own QP, ethertype 0x88B6) and reads the send
 *         completion's hardware stamp t_txhw (sent in the next probe).
 *   PRX   the timing-critical receiver: spins on the probe QP's completion
 *         queue, stamps t_seen when it sees a probe, with the completion's
 *         hardware stamp t_rxhw.
 *   BTX   the data path's sender, the load: 2048-B frames (64-B header +
 *         1984-B payload, Synsus's frame) to the peer at --load-pct of the line
 *         rate, each payload first copied out of a large application buffer
 *         (what SW-Synsus's producer does), posted from a ring.
 *   BRX   the data path's receiver: takes the peer's bulk frames and copies
 *         each payload into a large application buffer (SW-Synsus's consumer).
 *
 * The data path runs in LANES, a BTX/BRX pair each with its own QP and
 * ethertype (0x88B5, 0x89B5, ...), the load split evenly: one Ice Lake core
 * copies ~6 GB/s out of DRAM, so a single lane carried 46 Gb/s out and 37 in
 * on replica-s3, its receiver overflowed from 40 % on and the overload,
 * not the load, set the numbers (its PTP offset went from 10 ns to 1-3 us).
 * --cores ptx,prx,btx0,brx0[,btx1,brx1...]: one lane per pair of cores.
 *
 * Every probe splits into four parts, all on the PHC (ptp.sh keeps the two
 * ConnectX PHCs in step; hardware stamps converted by mlx5dv_ts_to_ns):
 *
 *   host TX   t_post  - t_sched    the sending thread is late
 *   NIC TX    t_txhw  - t_post     doorbell, descriptor and payload fetch
 *   network   t_rxhw  - t_txhw     wire, switch (its egress queue), wire
 *   host RX   t_seen  - t_rxhw     the receiving thread is late to see it
 *
 * and end to end = t_seen - t_sched, what a synchronous protocol's deadline
 * has to cover. host TX and host RX are the host alone: if they widen with
 * --load-pct, the interference is the host's own.
 *
 * Beyond the latency, three things a synchronous protocol on this host would
 * live or die by (EVALUATION.md S1a):
 *
 *   Violations   every probe later than --late-us (LATE: its time and parts)
 *                and every lost one (LOST): a synchronous round halts at its
 *                first late message, so what counts is how OFTEN the bound is
 *                broken, i.e. episodes per second, not the quantile.
 *   The loops    the period of the two spin loops (tx_loop: PTX waiting for
 *                its instant; rx_loop: PRX polling), the host's execution
 *                determinism without any NIC; GAP lines for every gap > 5 us.
 *                host RX is split into rx_thread (the part of t_seen - t_rxhw
 *                during which PRX was not polling: gaps > 1 us of its loop)
 *                and rx_deliver (the rest: PRX was polling and the completion
 *                was not yet there, the NIC -> memory path); tx_entry_late is
 *                how late PTX started spinning for its instant (blocked on
 *                the previous probe's completion).
 *   The clock    phc_window: the bracket of each PHC read (PTP_SYS_OFFSET_
 *                EXTENDED, every 2 ms; a PCIe read of the NIC's clock), and
 *                clk_err: |PHC - what the host's mapped clock said| at that
 *                sample, the error of every timestamp the host takes; plus
 *                the samples dropped. The protocol's guard must cover it.
 *
 * Output (stdout): per direction received here, a histogram of each part in
 * 10 ns bins (non-empty bins only; samples past 4 ms in the max's bin), the
 * LATE / LOST / GAP lines, and one SUMMARY line.
 */
#define _GNU_SOURCE
#include "synsus_clock.h"

#include <arpa/inet.h>
#include <getopt.h>
#include <infiniband/mlx5dv.h>
#include <infiniband/verbs.h>
#include <inttypes.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

#define FRAME   2048
#define HDR     64
#define PAYLOAD (FRAME - HDR)
#define WIRE    (FRAME + 24)            /* + FCS, preamble, IFG */
#define ET_BULK  0x88B5
#define ET_PROBE 0x88B6
#define MAGIC    0x53454c46494e5431ULL  /* "SELFINT1" */

static struct {
	const char *ibdev, *phc;
	uint8_t mac[6], peer[6];
	int cpu[2 + 2 * 8];         /* PTX, PRX, then BTX, BRX of each lane */
	int lanes;
	uint64_t start_ns, probe_ns, warmup_ns;
	double seconds, load_pct, gbps;
	size_t app_bytes;
	uint64_t late_ns;
} o = { .probe_ns = 20000, .warmup_ns = 500000000ULL, .seconds = 10, .gbps = 100, .app_bytes = 256 << 20, .late_ns = 10000,
	.lanes = 1,
	.cpu = { -1, -1, -1, -1 } };

static volatile sig_atomic_t stop_flag;
static uint64_t t_end;
static inline uint64_t now_ns(void) { return synsus_clock_now(); }

static void die(const char *w) { perror(w); exit(1); }
static void pin(int cpu)
{
	cpu_set_t s;
	if (cpu < 0) return;
	CPU_ZERO(&s); CPU_SET(cpu, &s);
	if (pthread_setaffinity_np(pthread_self(), sizeof s, &s)) fprintf(stderr, "cannot pin to cpu %d\n", cpu);
}

/* ---- histograms: 10 ns bins to 4 ms ---- */
#define HB 10
#define HN 400000
enum { P_E2E, P_HTX, P_NTX, P_NET, P_HRX, P_RXTH, P_RXDL, P_RXLOOP, P_TXLOOP, P_TXENTRY, P_PHCW, P_CLKERR, P_N };
static const char *pname[P_N] = { "e2e", "host_tx", "nic_tx", "network", "host_rx", "rx_thread", "rx_deliver",
				  "rx_loop", "tx_loop", "tx_entry_late", "phc_window", "clk_err" };
struct hist { uint64_t n, over; int64_t min, max; double sum; uint64_t b[HN]; };   /* 64-bit bins: a 20-min point spins ~2e10 loop iterations */
static struct hist *H[P_N];
static void hadd(struct hist *h, int64_t v)
{
	if (v < 0) v = 0;
	if (!h->n || v < h->min) h->min = v;
	if (v > h->max) h->max = v;
	h->n++; h->sum += v;
	if (v / HB < HN) h->b[v / HB]++; else h->over++;
}
static double hq(const struct hist *h, double q)
{
	uint64_t want = (uint64_t)ceil(q * h->n), seen = 0;
	for (int i = 0; i < HN; i++) if ((seen += h->b[i]) >= want) return (i + 0.5) * HB / 1e3;
	return h->max / 1e3;
}

/* ---- events: late and lost probes, loop gaps ---- */
struct ev { uint64_t t; int64_t e2e, htx, hrx, rxth; };
#define NEV (1 << 21)
static struct ev *late_ev;
static uint64_t *lost_ev, n_late, n_lost_ev;
struct gap { uint64_t t, len; };
#define NGAP (1 << 20)
static struct gap *gap_ev[2];           /* 0 rx, 1 tx */
static uint64_t n_gap[2];
static uint64_t win_start;              /* start + warmup: everything is counted from here to t_end */
static inline int in_win(uint64_t t) { return t >= win_start && t < t_end; }
static inline void gap_add(int k, uint64_t t, uint64_t len)
{
	if ((int64_t)len > 5000 && in_win(t) && n_gap[k] < NGAP) gap_ev[k][n_gap[k]++] = (struct gap){ t, len };
}

/* the clock thread, every accepted sample: before the fit, so the model is
 * still the one every timestamp so far was taken with */
static void clock_hook(uint64_t m, uint64_t p, int64_t w)
{
	const struct synsus_clock_model *c = &synsus_clock_cur;     /* written only by this thread */
	int64_t dt = (int64_t)(m - c->m_ref);
	uint64_t model = c->p_ref + (uint64_t)(dt + (int64_t)((double)dt * (c->rate - 1.0)));
	if (!in_win(p)) return;
	hadd(H[P_PHCW], w);
	hadd(H[P_CLKERR], llabs((int64_t)(p - model)));
}

/* ---- verbs: raw-packet QPs, the probe's and one per bulk lane, each steered by ethertype ---- */
static struct ibv_context *ctx;
static struct ibv_pd *pd;
static struct mlx5dv_clock_info clk;
struct qpx { struct ibv_qp *qp; struct ibv_cq_ex *scq, *rcq; struct ibv_mr *smr, *rmr; };   /* send / receive memory */
static struct qpx probe;
static uint8_t *pr_tx, *pr_rx, *app_src, *app_dst;
struct lane { struct qpx q; uint8_t *tx_ring, *rx_pool; uint64_t tx_frames, tx_full, rx_frames; int i; };
static struct lane lane[8];
#define NTX 4096
#define NRX 4096
#define PRN 256

static uint64_t hw_ns(uint64_t raw)
{
	/* the kernel keeps the clock info page current; re-read it each time */
	mlx5dv_get_clock_info(ctx, &clk);
	return mlx5dv_ts_to_ns(&clk, raw);
}

static void qp_open(struct qpx *q, uint8_t *smem, size_t sbytes, uint8_t *rmem, size_t rbytes, uint16_t et, int depth)
{
	struct ibv_cq_init_attr_ex ca = { .cqe = depth * 2, .wc_flags = IBV_WC_EX_WITH_COMPLETION_TIMESTAMP };
	q->scq = ibv_create_cq_ex(ctx, &ca);
	q->rcq = ibv_create_cq_ex(ctx, &ca);
	if (!q->scq || !q->rcq) die("ibv_create_cq_ex (completion timestamps)");
	q->smr = ibv_reg_mr(pd, smem, sbytes, IBV_ACCESS_LOCAL_WRITE);
	q->rmr = ibv_reg_mr(pd, rmem, rbytes, IBV_ACCESS_LOCAL_WRITE);
	if (!q->smr || !q->rmr) die("ibv_reg_mr");
	struct ibv_qp_init_attr qa = {
		.send_cq = ibv_cq_ex_to_cq(q->scq), .recv_cq = ibv_cq_ex_to_cq(q->rcq), .qp_type = IBV_QPT_RAW_PACKET,
		.cap = { .max_send_wr = depth, .max_recv_wr = depth, .max_send_sge = 1, .max_recv_sge = 1, .max_inline_data = HDR },
	};
	q->qp = ibv_create_qp(pd, &qa);
	if (!q->qp) die("ibv_create_qp (raw packet: root)");
	struct ibv_qp_attr a = { .qp_state = IBV_QPS_INIT, .port_num = 1 };
	if (ibv_modify_qp(q->qp, &a, IBV_QP_STATE | IBV_QP_PORT)) die("QP INIT");
	a.qp_state = IBV_QPS_RTR;
	if (ibv_modify_qp(q->qp, &a, IBV_QP_STATE)) die("QP RTR");
	a.qp_state = IBV_QPS_RTS;
	if (ibv_modify_qp(q->qp, &a, IBV_QP_STATE)) die("QP RTS");
	struct flow_eth { struct ibv_flow_attr attr; struct ibv_flow_spec_eth eth; } fl = {
		.attr = { .type = IBV_FLOW_ATTR_NORMAL, .size = sizeof fl, .num_of_specs = 1, .port = 1 },
		.eth = { .type = IBV_FLOW_SPEC_ETH, .size = sizeof(struct ibv_flow_spec_eth) },
	};
	memcpy(fl.eth.val.dst_mac, o.mac, 6);
	memset(fl.eth.mask.dst_mac, 0xff, 6);
	fl.eth.val.ether_type = htons(et);
	fl.eth.mask.ether_type = 0xffff;
	_Static_assert(offsetof(struct flow_eth, eth) == sizeof(struct ibv_flow_attr), "the spec follows the attr unpadded");
	if (!ibv_create_flow(q->qp, &fl.attr)) die("ibv_create_flow");
}

static void post_rx(struct qpx *q, uint8_t *buf, uint64_t id)
{
	struct ibv_sge sg = { (uintptr_t)buf, FRAME, q->rmr->lkey };
	struct ibv_recv_wr wr = { .wr_id = id, .sg_list = &sg, .num_sge = 1 }, *bad;
	if (ibv_post_recv(q->qp, &wr, &bad)) die("ibv_post_recv");
}

static void eth_hdr(uint8_t *h, uint16_t et)
{
	memset(h, 0, HDR);
	memcpy(h, o.peer, 6);
	memcpy(h + 6, o.mac, 6);
	h[12] = et >> 8; h[13] = et & 0xff;
}

/* ---- the probe: 64 B ---- */
struct probe_body {             /* after the 14-B Ethernet header */
	uint64_t magic, seq, t_sched, t_post, prev_seq, prev_txhw;
} __attribute__((packed));

static void *ptx_thread(void *arg)
{
	(void)arg;
	pin(o.cpu[0]);
	uint64_t seq = 0, prev_seq = UINT64_MAX, prev_txhw = 0;
	uint64_t t = (o.start_ns / o.probe_ns + 1) * o.probe_ns;
	struct ibv_poll_cq_attr pa = {};
	while (t < t_end) {
		uint64_t c = now_ns(), prev;
		if (in_win(t)) hadd(H[P_TXENTRY], c > t ? (int64_t)(c - t) : 0);
		while (c < t) {                        /* the timing-critical spin */
			prev = c;
			c = now_ns();
			if (in_win(t) && c >= prev) hadd(H[P_TXLOOP], (int64_t)(c - prev));   /* c < prev: the mapped clock stepped back */
			gap_add(1, prev, c - prev);
		}
		uint64_t tp = c;
		uint8_t *f = pr_tx + (seq % PRN) * HDR;
		eth_hdr(f, ET_PROBE);
		struct probe_body b = { MAGIC, seq, t, tp, prev_seq, prev_txhw };
		memcpy(f + 14, &b, sizeof b);
		struct ibv_sge sg = { (uintptr_t)f, HDR, probe.smr->lkey };
		struct ibv_send_wr wr = { .wr_id = seq, .sg_list = &sg, .num_sge = 1, .opcode = IBV_WR_SEND,
					  .send_flags = IBV_SEND_SIGNALED | IBV_SEND_INLINE }, *bad;
		if (ibv_post_send(probe.qp, &wr, &bad)) die("probe post");
		/* its completion, with the time the NIC sent it */
		while (ibv_start_poll(probe.scq, &pa) == ENOENT) ;
		if (probe.scq->status == IBV_WC_SUCCESS) { prev_seq = seq; prev_txhw = hw_ns(ibv_wc_read_completion_ts(probe.scq)); }
		ibv_end_poll(probe.scq);
		seq++;
		t += o.probe_ns;
	}
	return NULL;
}

static uint64_t rx_probes, rx_lost;
static void *prx_thread(void *arg)
{
	(void)arg;
	pin(o.cpu[1]);
	struct ibv_poll_cq_attr pa = {};
	uint64_t last_seq = UINT64_MAX, last_rxhw = 0, last_post = 0, expect = 0;
	int first = 1;
	struct gap ring[64];                       /* the loop's recent gaps > 1 us */
	unsigned ri = 0;
	memset(ring, 0, sizeof ring);
	uint64_t prev = now_ns();
	while (!stop_flag) {
		uint64_t c = now_ns(), g = c - prev;
		prev = c;
		if ((int64_t)g < 0) continue;                  /* the mapped clock stepped back: no gap */
		if (in_win(c)) hadd(H[P_RXLOOP], (int64_t)g);
		if (g > 1000) { ring[ri++ % 64] = (struct gap){ c - g, g }; gap_add(0, c - g, g); }
		if (ibv_start_poll(probe.rcq, &pa) == ENOENT) continue;
		do {
			uint64_t ts = now_ns();                 /* t_seen */
			uint64_t rxhw = hw_ns(ibv_wc_read_completion_ts(probe.rcq));
			uint64_t id = probe.rcq->wr_id;
			struct probe_body b;
			memcpy(&b, pr_rx + id * FRAME + 14, sizeof b);
			if (probe.rcq->status == IBV_WC_SUCCESS && b.magic == MAGIC) {
				rx_probes++;
				if (!first && b.seq != expect) {
					rx_lost += b.seq - expect;
					for (uint64_t q = expect; q < b.seq && n_lost_ev < NEV; q++) {
						uint64_t tq = b.t_sched - (b.seq - q) * o.probe_ns;
						if (in_win(tq)) lost_ev[n_lost_ev++] = tq;
					}
				}
				first = 0; expect = b.seq + 1;
				if (b.t_sched >= win_start) {
					int64_t e2e = (int64_t)(ts - b.t_sched), hrx = (int64_t)(ts - rxhw), th = 0;
					/* how much of [t_rxhw, t_seen] PRX spent not polling */
					for (int k = 0; k < 64; k++) {
						uint64_t a0 = ring[k].t > rxhw ? ring[k].t : rxhw;
						uint64_t a1 = ring[k].t + ring[k].len < ts ? ring[k].t + ring[k].len : ts;
						if (ring[k].len && a1 > a0) th += (int64_t)(a1 - a0);
					}
					hadd(H[P_E2E], e2e);
					hadd(H[P_HTX], (int64_t)(b.t_post - b.t_sched));
					hadd(H[P_HRX], hrx);
					hadd(H[P_RXTH], th);
					hadd(H[P_RXDL], hrx - th);
					if (e2e > (int64_t)o.late_ns && n_late < NEV)
						late_ev[n_late++] = (struct ev){ b.t_sched, e2e, (int64_t)(b.t_post - b.t_sched), hrx, th };
					/* the previous probe's send stamp arrives with this one */
					if (b.prev_seq == last_seq && last_seq != UINT64_MAX) {
						hadd(H[P_NTX], (int64_t)(b.prev_txhw - last_post));
						hadd(H[P_NET], (int64_t)(last_rxhw - b.prev_txhw));
					}
				}
				last_seq = b.seq; last_rxhw = rxhw; last_post = b.t_post;
			}
			post_rx(&probe, pr_rx + id * FRAME, id);
		} while (ibv_next_poll(probe.rcq) != ENOENT);
		ibv_end_poll(probe.rcq);
	}
	return NULL;
}

static void *btx_thread(void *arg)
{
	struct lane *L = arg;
	struct qpx bulk = L->q;
	uint8_t *tx_ring = L->tx_ring;
	pin(o.cpu[2 + 2 * L->i]);
	if (o.load_pct <= 0) return NULL;
	const double fps = o.load_pct / 100.0 * o.gbps * 1e9 / (WIRE * 8.0) / o.lanes;
	uint64_t posted = 0, done = 0, btx_full = 0;
	const uint64_t nsrc = o.app_bytes / o.lanes / PAYLOAD, src0 = L->i * nsrc;
	uint64_t src = 0;
	struct ibv_poll_cq_attr pa = {};
	while (now_ns() < o.start_ns) ;
	const uint64_t t0 = now_ns();
	while (!stop_flag && now_ns() < t_end) {
		/* reclaim: every 32nd send is signalled and covers the 31 before it */
		if (ibv_start_poll(bulk.scq, &pa) != ENOENT) {
			do done = bulk.scq->wr_id + 1; while (ibv_next_poll(bulk.scq) != ENOENT);
			ibv_end_poll(bulk.scq);
		}
		uint64_t due = (uint64_t)((now_ns() - t0) * 1e-9 * fps);
		if (posted >= due) continue;
		if (posted - done >= NTX - 64) { btx_full++; continue; }
		struct ibv_send_wr wr[16], *bad;
		struct ibv_sge sg[16];
		int k = 0;
		while (k < 16 && posted < due && posted - done < NTX - 64) {
			uint8_t *slot = tx_ring + (posted % NTX) * FRAME;
			memcpy(slot + HDR, app_src + (src0 + src++ % nsrc) * PAYLOAD, PAYLOAD);   /* the producer's copy */
			sg[k] = (struct ibv_sge){ (uintptr_t)slot, FRAME, bulk.smr->lkey };
			wr[k] = (struct ibv_send_wr){ .wr_id = posted, .sg_list = &sg[k], .num_sge = 1, .opcode = IBV_WR_SEND,
						      .send_flags = (posted % 32 == 31) ? IBV_SEND_SIGNALED : 0, .next = NULL };
			if (k) wr[k - 1].next = &wr[k];
			k++; posted++;
		}
		if (ibv_post_send(bulk.qp, wr, &bad)) die("bulk post");
	}
	L->tx_frames = posted; L->tx_full = btx_full;
	return NULL;
}

static void *brx_thread(void *arg)
{
	struct lane *L = arg;
	struct qpx bulk = L->q;
	uint8_t *rx_pool = L->rx_pool;
	pin(o.cpu[3 + 2 * L->i]);
	struct ibv_poll_cq_attr pa = {};
	uint64_t dst = 0, brx_frames = 0;
	const uint64_t ndst = o.app_bytes / o.lanes / PAYLOAD, dst0 = L->i * ndst;
	while (!stop_flag) {
		if (ibv_start_poll(bulk.rcq, &pa) == ENOENT) continue;
		do {
			uint64_t id = bulk.rcq->wr_id;
			if (bulk.rcq->status == IBV_WC_SUCCESS) {
				memcpy(app_dst + (dst0 + dst++ % ndst) * PAYLOAD, rx_pool + id * FRAME + HDR, PAYLOAD);  /* the consumer's copy */
				brx_frames++;
			}
			post_rx(&bulk, rx_pool + id * FRAME, id);
		} while (ibv_next_poll(bulk.rcq) != ENOENT);
		ibv_end_poll(bulk.rcq);
	}
	L->rx_frames = brx_frames;
	return NULL;
}

static void parse_mac(const char *s, uint8_t *m)
{
	if (sscanf(s, "%hhx:%hhx:%hhx:%hhx:%hhx:%hhx", &m[0], &m[1], &m[2], &m[3], &m[4], &m[5]) != 6) {
		fprintf(stderr, "bad MAC %s\n", s); exit(2);
	}
}

static void bind_numa(void)
{
	char p[128]; int node = -1; FILE *f;
	snprintf(p, sizeof p, "/sys/class/infiniband/%s/device/numa_node", o.ibdev);
	if ((f = fopen(p, "r"))) { if (fscanf(f, "%d", &node) != 1) node = -1; fclose(f); }
	if (node < 0) return;
	unsigned long mask = 1UL << node;
	if (syscall(SYS_set_mempolicy, 2 /* MPOL_BIND */, &mask, 8 * sizeof mask + 1)) perror("set_mempolicy");
}

static void *xalloc(size_t n)
{
	void *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
	if (p == MAP_FAILED) die("mmap");
	return p;
}

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "ibdev", 1, 0, 'd' }, { "phc", 1, 0, 'P' }, { "mac", 1, 0, 'm' }, { "peer-mac", 1, 0, 'M' },
		{ "cores", 1, 0, 'c' }, { "start-ns", 1, 0, 's' }, { "seconds", 1, 0, 'S' }, { "load-pct", 1, 0, 'l' },
		{ "probe-ns", 1, 0, 'p' }, { "warmup-ms", 1, 0, 'w' }, { "app-mib", 1, 0, 'a' }, { "print-phc", 0, 0, 'Q' }, { "late-us", 1, 0, 'L' }, { 0 } };
	int c, print_phc = 0;
	while ((c = getopt_long(argc, argv, "", lo, NULL)) != -1) {
		switch (c) {
		case 'd': o.ibdev = optarg; break;
		case 'P': o.phc = optarg; break;
		case 'm': parse_mac(optarg, o.mac); break;
		case 'M': parse_mac(optarg, o.peer); break;
		case 'c': {
			int n = 0;
			for (char *t = strtok(optarg, ","); t && n < 2 + 2 * 8; t = strtok(NULL, ",")) o.cpu[n++] = atoi(t);
			if (n < 4 || n % 2) { fprintf(stderr, "--cores ptx,prx,btx0,brx0[,btx1,brx1...]\n"); return 2; }
			o.lanes = (n - 2) / 2;
			break;
		}
		case 's': o.start_ns = strtoull(optarg, NULL, 0); break;
		case 'S': o.seconds = atof(optarg); break;
		case 'l': o.load_pct = atof(optarg); break;
		case 'p': o.probe_ns = strtoull(optarg, NULL, 0); break;
		case 'w': o.warmup_ns = strtoull(optarg, NULL, 0) * 1000000ULL; break;
		case 'a': o.app_bytes = (size_t)atoi(optarg) << 20; break;
		case 'Q': print_phc = 1; break;
		case 'L': o.late_ns = (uint64_t)(atof(optarg) * 1000); break;
		default:
			fprintf(stderr, "usage: %s --phc /dev/ptpN [--print-phc] | --ibdev D --mac M --peer-mac M --cores ptx,prx,btx0,brx0[,btx1,brx1...]\n"
					"          --start-ns PHC_NS [--seconds 10] [--load-pct 0] [--probe-ns 20000] [--warmup-ms 500] [--app-mib 256] [--late-us 10]\n", argv[0]);
			return 2;
		}
	}
	if (!o.phc) { fprintf(stderr, "--phc needed\n"); return 2; }
	synsus_clock_open(o.phc);
	if (print_phc) { printf("%" PRIu64 "\n", now_ns()); return 0; }
	if (!o.ibdev || !o.start_ns) { fprintf(stderr, "--ibdev and --start-ns needed\n"); return 2; }

	bind_numa();
	if (mlockall(MCL_CURRENT | MCL_FUTURE)) perror("mlockall");
	for (int i = 0; i < P_N; i++) H[i] = xalloc(sizeof(struct hist));
	late_ev = xalloc(NEV * sizeof *late_ev);
	lost_ev = xalloc(NEV * sizeof *lost_ev);
	gap_ev[0] = xalloc(NGAP * sizeof(struct gap));
	gap_ev[1] = xalloc(NGAP * sizeof(struct gap));
	pr_tx = xalloc((size_t)PRN * HDR);
	pr_rx = xalloc((size_t)PRN * FRAME);
	app_src = xalloc(o.app_bytes);
	app_dst = xalloc(o.app_bytes);
	memset(app_src, 0x5a, o.app_bytes);
	for (int k = 0; k < o.lanes; k++) {
		lane[k].i = k;
		lane[k].tx_ring = xalloc((size_t)NTX * FRAME);
		lane[k].rx_pool = xalloc((size_t)NRX * FRAME);
		for (int i = 0; i < NTX; i++) eth_hdr(lane[k].tx_ring + (size_t)i * FRAME, ET_BULK + 0x100 * k);
	}

	struct ibv_device **l = ibv_get_device_list(NULL);
	for (int i = 0; l && l[i]; i++) if (!strcmp(ibv_get_device_name(l[i]), o.ibdev)) ctx = ibv_open_device(l[i]);
	if (!ctx) { fprintf(stderr, "no RDMA device %s\n", o.ibdev); return 1; }
	if (!(pd = ibv_alloc_pd(ctx))) die("ibv_alloc_pd");
	if (mlx5dv_get_clock_info(ctx, &clk)) { fprintf(stderr, "mlx5dv_get_clock_info failed: no hardware stamps\n"); return 1; }
	for (int k = 0; k < o.lanes; k++)
		qp_open(&lane[k].q, lane[k].tx_ring, (size_t)NTX * FRAME, lane[k].rx_pool, (size_t)NRX * FRAME, ET_BULK + 0x100 * k, NTX);
	qp_open(&probe, pr_tx, (size_t)PRN * HDR, pr_rx, (size_t)PRN * FRAME, ET_PROBE, PRN);
	for (int k = 0; k < o.lanes; k++)
		for (int i = 0; i < NRX; i++) post_rx(&lane[k].q, lane[k].rx_pool + (size_t)i * FRAME, i);
	for (int i = 0; i < PRN; i++) post_rx(&probe, pr_rx + (size_t)i * FRAME, i);

	t_end = o.start_ns + (uint64_t)(o.seconds * 1e9);
	win_start = o.start_ns + o.warmup_ns;
	synsus_clock_hook = clock_hook;
	uint64_t dropped0 = synsus_clock_dropped;
	pthread_t clk_t, ptx, prx, btx[8], brx[8];
	/* Everything not pinned (main, the clock thread) off the pinned cores, as
	 * synsus-bench does. Left on all cores, the clock thread was sometimes placed
	 * on a spinner's core and preempted there inside its seqlock write: every
	 * thread reading the clock then spun until the scheduler gave it the core
	 * back, all four stalled at once for 0.7-3 ms (S1, 2026-10-09). */
	cpu_set_t rest;
	sched_getaffinity(0, sizeof rest, &rest);
	for (int i = 0; i < 2 + 2 * o.lanes; i++) if (o.cpu[i] >= 0) CPU_CLR(o.cpu[i], &rest);
	sched_setaffinity(0, sizeof rest, &rest);
	pthread_create(&clk_t, NULL, synsus_clock_thread, (void *)&stop_flag);
	pthread_create(&prx, NULL, prx_thread, NULL);
	for (int k = 0; k < o.lanes; k++) pthread_create(&brx[k], NULL, brx_thread, &lane[k]);
	pthread_create(&ptx, NULL, ptx_thread, NULL);
	for (int k = 0; k < o.lanes; k++) pthread_create(&btx[k], NULL, btx_thread, &lane[k]);

	while (now_ns() < t_end + 200000000ULL) usleep(10000);
	pthread_join(ptx, NULL);
	for (int k = 0; k < o.lanes; k++) pthread_join(btx[k], NULL);
	stop_flag = 1;
	pthread_join(prx, NULL);
	for (int k = 0; k < o.lanes; k++) pthread_join(brx[k], NULL);
	pthread_join(clk_t, NULL);
	uint64_t btx_frames = 0, btx_full = 0, brx_frames = 0;
	for (int k = 0; k < o.lanes; k++) {
		btx_frames += lane[k].tx_frames; btx_full += lane[k].tx_full; brx_frames += lane[k].rx_frames;
	}

	double secs = o.seconds;
	printf("load %.0f %% of %.0f Gb/s in %d lane(s): bulk sent %.3f Gb/s (%" PRIu64 " frames, ring full %" PRIu64 "), received %.3f Gb/s; "
	       "probes received %" PRIu64 ", lost %" PRIu64 "\n",
	       o.load_pct, o.gbps, o.lanes, btx_frames * WIRE * 8.0 / secs / 1e9, btx_frames, btx_full, brx_frames * WIRE * 8.0 / secs / 1e9,
	       rx_probes, rx_lost);
	for (int p = 0; p < P_N; p++) {
		struct hist *h = H[p];
		if (!h->n) continue;
		printf("%-8s n %8" PRIu64 "  mean %8.3f  p50 %8.3f  p99 %8.3f  p99.9 %8.3f  p99.99 %8.3f  max %8.3f us\n", pname[p], h->n,
		       h->sum / h->n / 1e3, hq(h, .5), hq(h, .99), hq(h, .999), hq(h, .9999), h->max / 1e3);
	}
	for (int p = 0; p < P_N; p++) {
		for (int i = 0; i < HN; i++)
			if (H[p]->b[i]) printf("HIST %s %d %" PRIu64 "\n", pname[p], i * HB, H[p]->b[i]);
		if (H[p]->over) printf("HIST %s %" PRId64 " %" PRIu64 "\n", pname[p], H[p]->max / HB * HB, H[p]->over);
	}
	for (uint64_t i = 0; i < n_late; i++)
		printf("LATE %" PRIu64 " %" PRId64 " %" PRId64 " %" PRId64 " %" PRId64 "\n", late_ev[i].t, late_ev[i].e2e,
		       late_ev[i].htx, late_ev[i].hrx, late_ev[i].rxth);
	for (uint64_t i = 0; i < n_lost_ev; i++) printf("LOST %" PRIu64 "\n", lost_ev[i]);
	for (int k = 0; k < 2; k++)
		for (uint64_t i = 0; i < n_gap[k]; i++)
			printf("GAP %s %" PRIu64 " %" PRIu64 "\n", k ? "tx" : "rx", gap_ev[k][i].t, gap_ev[k][i].len);
	printf("SUMMARY load_pct=%.0f tx_gbps=%.3f rx_gbps=%.3f probes=%" PRIu64 " lost=%" PRIu64 " e2e_p50=%.3f e2e_p99=%.3f "
	       "e2e_p999=%.3f e2e_max=%.3f htx_p999=%.3f hrx_p999=%.3f net_p999=%.3f late=%" PRIu64 " late_us=%.1f "
	       "gaps_rx=%" PRIu64 " gaps_tx=%" PRIu64 " rxloop_max=%.3f txloop_max=%.3f phcw_p50=%.3f phcw_p99=%.3f phcw_max=%.3f "
	       "clkerr_p99=%.3f clkerr_max=%.3f clk_samples=%" PRIu64 " clk_dropped=%" PRIu64 "\n",
	       o.load_pct, btx_frames * WIRE * 8.0 / secs / 1e9, brx_frames * WIRE * 8.0 / secs / 1e9, rx_probes, rx_lost,
	       hq(H[P_E2E], .5), hq(H[P_E2E], .99), hq(H[P_E2E], .999), H[P_E2E]->max / 1e3,
	       hq(H[P_HTX], .999), hq(H[P_HRX], .999), H[P_NET]->n ? hq(H[P_NET], .999) : 0, n_late, o.late_ns / 1e3,
	       n_gap[0], n_gap[1], H[P_RXLOOP]->max / 1e3, H[P_TXLOOP]->max / 1e3,
	       hq(H[P_PHCW], .5), hq(H[P_PHCW], .99), H[P_PHCW]->max / 1e3, hq(H[P_CLKERR], .99), H[P_CLKERR]->max / 1e3,
	       H[P_PHCW]->n, synsus_clock_dropped - dropped0);
	return 0;
}
