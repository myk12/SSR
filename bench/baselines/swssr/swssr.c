/* swssr.c - SW-SSR: SSR's protocol with the dataplane in software.
 *
 * The baseline that isolates what SSR's hardware buys. Same protocol
 * (docs/count_ack.md), same frames (fpga/rtl/ssr_packet.vh: 64-B header,
 * 1984-B fragment, ethertype 0x88B5), same clock (the SSR card's PHC, kept in
 * step across the nodes by the same ptp4l, read through control/ssr_clock.h),
 * same open-loop load and the same SUMMARY keys as bench/ssr_bench.c - but the
 * rounds are kept, the fragments sent, counted and checked, and the decision
 * taken by CPU threads on a kernel-bypass NIC (a ConnectX raw-packet QP),
 * the way a software synchronous SMR (Chora, Watchmaker) runs. What changes
 * against SSR is exactly the dataplane: a thread instead of a state machine.
 *
 * Threads, each pinned to its own core (--cores TX,RX,PROD,CONS):
 *
 *   TX    the round clock and the sender (ssr_core's boundary + ssr_tx_engine):
 *         at boundary + tx_start it sends the control frame (ack = the counts
 *         of the previous round), then admits fragments from the proposal ring
 *         until the cutoff, each to every peer, accounted at line rate.
 *   RX    the receiver and the decision (ssr_rx_engine + presence tracker +
 *         ssr_core's evaluation): stamps every frame when it polls it, filters
 *         by run / round / deadline, counts fragments as a prefix per peer,
 *         compares a peer's ack with its own vector (the witness test), and at
 *         the deadline of R+1 commits R (a quorum of witnesses) or halts.
 *   PROD  the application's producer: Poisson requests, one fragment each.
 *   CONS  the application's consumer: committed records, latency.
 *
 * A frame's arrival time is when the RX thread polled it, so a thread that
 * does not run when it should turns into a late frame, a missed deadline or a
 * late control frame - and, as in SSR, a halt. That is the point of the
 * baseline: the rounds this can sustain are bounded by the host's scheduling
 * noise, not by the wire.
 *
 * --transport udp runs the same code over UDP sockets on 127.0.0.1 (all nodes
 * on one host): a test of the protocol logic before the NICs are cabled, at
 * round lengths the kernel's UDP path can keep (hundreds of us), nothing more.
 */
#define _GNU_SOURCE
#include "ssr_clock.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <infiniband/verbs.h>
#include <inttypes.h>
#include <math.h>
#include <netinet/in.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <unistd.h>

/* ---- the frame: fpga/rtl/ssr_packet.vh, byte for byte ---- */
#define FRAME_BYTES   2048
#define HDR_BYTES     64
#define FRAG_BYTES    (FRAME_BYTES - HDR_BYTES)     /* 1984 */
#define ETHERTYPE     0x88B5
#define OFF_NODE      14
#define OFF_SOUND_SET 15    /* control frame: the sender's sound set (count_ack.md section 11) */
#define OFF_RUN       16
#define OFF_ROUND     20
#define OFF_LENGTH    28
#define OFF_KIND      30
#define OFF_FRAG_IDX  32
#define OFF_ACK       36    /* SW-SSR: 16-bit counts (big endian), 36..51; SSR's are 8-bit, 36..43 (64 a round
                             * at most). A round of SW-SSR holds more: 1.4-ms rounds leave a 100-us payload
                             * window (~290 fragments), and 64 a round was SSR's limit, not the host's */
#define ACK_BYTES     (2 * MAXN)
#define OFF_TX_TS     52    /* SW-SSR only, in SSR's reserved bytes: the sender's PHC ns at the post (control frames) */
#define KIND_CTRL     1
#define KIND_PAYLOAD  2
#define WIRE_EXTRA    24    /* FCS 4 + preamble 8 + IFG 12 */

#define MAXN    8           /* ack[] has 8 entries */
#define MAXF    1024        /* fragments a round (SSR's is 64: SSR_MAX_FRAGS) */
typedef uint16_t cnt_t;     /* a count of fragments */
#define D       8           /* round slots kept (counts, witnesses, pages) */

/* The application's probe header, the first 64 B of a fragment's payload
 * (as ssr-bench's, but with 64-bit PHC times: software can write them). */
#define PROBE_MAGIC 0x5357535352504231ULL   /* "SWSSRPB1" */
struct probe {
	uint64_t magic;
	uint32_t node, seq;
	uint64_t t0;        /* request created (its scheduled arrival) */
	uint64_t t1;        /* handed to the dataplane (in the proposal ring) */
	uint64_t t3;        /* TX admitted it */
	uint64_t t4;        /* the receiver's RX thread polled it */
	uint64_t pad[2];
};
_Static_assert(sizeof(struct probe) == 64, "one cache line");

static inline void be16w(uint8_t *p, uint16_t v) { p[0] = v >> 8; p[1] = v; }
static inline void be32w(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = v >> (24 - 8 * i); }
static inline void be64w(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = v >> (56 - 8 * i); }
static inline uint16_t be16r(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static inline uint32_t be32r(const uint8_t *p) { uint32_t v = 0; for (int i = 0; i < 4; i++) v = v << 8 | p[i]; return v; }
static inline uint64_t be64r(const uint8_t *p) { uint64_t v = 0; for (int i = 0; i < 8; i++) v = v << 8 | p[i]; return v; }

/* ---- options ---- */
static struct {
	int node, n, quorum;
	uint8_t mac[MAXN][6];
	const char *ibdev; int ibport;
	int udp; int udp_base;
	int unicast;        /* one copy per peer instead of one broadcast frame the switch replicates */
	const char *ssr_dev, *phc;
	uint64_t round_ns, tx_start_ns, guard_ns, prop_ns, ctrl_prop_ns;
	int frags;
	double gbps;
	uint32_t run_id;
	uint64_t start_ns;
	double seconds, interval_ns, load_pct;
	int cpu[4];
	int ring_log2;
	int print_phc;
} o = {
	.node = -1, .ibport = 1, .udp_base = 47000,
	.round_ns = 64000, .tx_start_ns = 500, .guard_ns = 200, .prop_ns = 6000, .ctrl_prop_ns = 5000,
	.frags = MAXF, .gbps = 100, .run_id = 1, .seconds = 10, .cpu = { -1, -1, -1, -1 }, .ring_log2 = 8,
};

/* derived, as ssrd's derive_round does for the hardware */
static uint64_t t_frame, t_ctrl, pay_start, cutoff, deadline;
static int frags_cap;

static volatile sig_atomic_t stop_flag;

/* ---- memory: one registered region ----
 *   ring    proposal ring, 2^ring_log2 entries of FRAME_BYTES (payload at +64)
 *   hdrs    per entry and peer, the 64-B header that goes in front of it
 *   ctrl    per peer, a control frame (sent inline)
 *   pool    receive buffers, NB x FRAME_BYTES */
#define NB      16384
static uint8_t *region;
static size_t region_bytes;
static uint8_t *ring, *hdrs, *pool;
static uint32_t ring_n, ring_mask;

/* ---- the proposal ring: PROD -> TX ---- */
static uint64_t ring_head __attribute__((aligned(64)));    /* PROD: entries written */
static uint64_t ring_next __attribute__((aligned(64)));    /* TX: entries admitted */
static uint64_t ring_done __attribute__((aligned(64)));    /* TX: entries whose sends completed (reusable) */

/* ---- round state shared by TX and RX ---- */
static cnt_t pcount[D][MAXN];             /* RX: fragments held from k in the round, a prefix */
static cnt_t self_sent[D];                /* TX: fragments sent in the round */
static uint64_t rx_round __attribute__((aligned(64)));     /* RX: the round its clock has opened */
static uint64_t tx_closed __attribute__((aligned(64)));    /* TX: the last round whose window closed */
static uint64_t start_round, stop_round;
/* RX: the sound set in force (written at each evaluation); TX reads it into
 * every control frame, as ssr_tx_engine latches ssr_core's. */
static uint8_t sound;

/* ---- records: RX -> CONS ---- */
struct record {
	uint64_t round, t5;
	cnt_t cnt[MAXN];
	uint8_t sound;
	uint32_t buf[MAXN][MAXF];
};
#define REC_N 1024          /* rounds the consumer may lag (a record carries MAXN x MAXF buffer ids) */
static struct record *recs;
static uint64_t rec_head __attribute__((aligned(64)));     /* RX */
static uint64_t rec_tail __attribute__((aligned(64)));     /* CONS */
/* buffers back: CONS -> RX */
static uint32_t *freeq;
static uint64_t free_head __attribute__((aligned(64)));    /* CONS */
static uint64_t free_tail __attribute__((aligned(64)));    /* RX */

/* ---- the halt ---- */
static int halted;                  /* reason: 1 no quorum, 2 transport error, 3 TX fell a round behind */
static uint64_t halt_round;
static uint8_t halt_witness;

/* ---- counters: one block per thread, each on its own cache lines ---- */
static struct {
	uint64_t ctrl_sent, frags_sent, tx_late_max, tx_late_over_guard, tx_wait_rx_max, tx_rounds, tx_late_max_at;
	uint64_t tx_gap_max, tx_gap_max_at, tx_last;
} __attribute__((aligned(64))) stx;
static struct {
	uint64_t frames, ctrl_late, ctrl_early, pay_late, gap, wrong_run, ack_disagree, ack_unready, commits, rx_gap_max,
		 lost_records, ctrl_hop_max, rq_empty, rx_gap_max_at;
} __attribute__((aligned(64))) srx;
static struct {
	uint64_t proposed, rejected, sched_late, sched_lag_max;
} __attribute__((aligned(64))) spr;
static struct {
	uint64_t committed, peer_reqs, seen_late, records;
} __attribute__((aligned(64))) scs;

static inline uint64_t now_ns(void) { return ssr_clock_now(); }

/* ---- histograms: 10 ns bins to 4 ms, as ssr-bench ---- */
#define HB_NS 10
#define HB_N  400000
struct hist { uint64_t n, sum, min, max, over; uint32_t b[HB_N]; };
enum { H_OWN, H_PEER, H_WAIT_TX, H_HOP, H_TO_DECIDE, H_TO_APP, H_CTRL_HOP, H_N };
static const char *hname[H_N] = { "commit latency (own)", "peers' total", "  t1->t3 wait for TX", "  t3->t4 hop (poll)",
				  "  t4->t5 to decision", "  t5->t6 to app", "control frame hop" };
static struct hist *H[H_N];
static void hadd(struct hist *h, int64_t v)
{
	if (v < 0) v = 0;
	h->n++; h->sum += v;
	if (h->n == 1 || (uint64_t)v < h->min) h->min = v;
	if ((uint64_t)v > h->max) h->max = v;
	if (v / HB_NS < HB_N) h->b[v / HB_NS]++; else h->over++;
}
static double hpct(const struct hist *h, double q)
{
	uint64_t want = (uint64_t)ceil(q * h->n), seen = 0;
	if (!h->n) return 0;
	for (int i = 0; i < HB_N; i++) {
		seen += h->b[i];
		if (seen >= want) return (i + 0.5) * HB_NS / 1e3;
	}
	return h->max / 1e3;
}

/* ---- transport ---- */
static struct ibv_context *ctx;
static struct ibv_pd *pd;
static struct ibv_mr *mr;
static struct ibv_cq *scq, *rcq;
static struct ibv_qp *qp;
static struct ibv_flow *flow;
static int usock = -1;
#define CTRL_WRID UINT64_MAX
/* The last peer a frame goes to: its copy carries the completion, so an
 * entry is reusable only when every copy has been read by the NIC. */
#define LAST_PEER (o.node == o.n - 1 ? o.n - 2 : o.n - 1)

static void die(const char *what) { perror(what); exit(1); }

static void verbs_open(void)
{
	struct ibv_device **l = ibv_get_device_list(NULL);
	int i;

	for (i = 0; l && l[i]; i++)
		if (!strcmp(ibv_get_device_name(l[i]), o.ibdev))
			ctx = ibv_open_device(l[i]);
	if (!ctx) { fprintf(stderr, "no RDMA device %s\n", o.ibdev); exit(1); }
	pd = ibv_alloc_pd(ctx);
	mr = ibv_reg_mr(pd, region, region_bytes, IBV_ACCESS_LOCAL_WRITE);
	if (!pd || !mr) die("ibv_reg_mr");
	scq = ibv_create_cq(ctx, 8192, NULL, NULL, 0);
	rcq = ibv_create_cq(ctx, 8192, NULL, NULL, 0);
	if (!scq || !rcq) die("ibv_create_cq");
	struct ibv_qp_init_attr qa = {
		.send_cq = scq, .recv_cq = rcq, .qp_type = IBV_QPT_RAW_PACKET, .sq_sig_all = 0,
		.cap = { .max_send_wr = 4096, .max_recv_wr = 4096, .max_send_sge = 2, .max_recv_sge = 1, .max_inline_data = HDR_BYTES },
	};
	qp = ibv_create_qp(pd, &qa);
	if (!qp) die("ibv_create_qp (raw packet: root / CAP_NET_RAW)");
	struct ibv_qp_attr a = { .qp_state = IBV_QPS_INIT, .port_num = o.ibport };
	if (ibv_modify_qp(qp, &a, IBV_QP_STATE | IBV_QP_PORT)) die("QP INIT");
	a.qp_state = IBV_QPS_RTR;
	if (ibv_modify_qp(qp, &a, IBV_QP_STATE)) die("QP RTR");
	a.qp_state = IBV_QPS_RTS;
	if (ibv_modify_qp(qp, &a, IBV_QP_STATE)) die("QP RTS");
	/* Steer only our frames - our MAC and SSR's ethertype - to this QP; the
	 * kernel keeps everything else on the port. */
	struct flow_eth { struct ibv_flow_attr attr; struct ibv_flow_spec_eth eth; } fl = {
		.attr = { .type = IBV_FLOW_ATTR_NORMAL, .size = sizeof fl, .num_of_specs = 1, .port = o.ibport },
		.eth = { .type = IBV_FLOW_SPEC_ETH, .size = sizeof(struct ibv_flow_spec_eth) },
	};
	if (o.unicast)
		memcpy(fl.eth.val.dst_mac, o.mac[o.node], 6);
	else
		memset(fl.eth.val.dst_mac, 0xff, 6);
	memset(fl.eth.mask.dst_mac, 0xff, 6);
	fl.eth.val.ether_type = htons(ETHERTYPE);
	fl.eth.mask.ether_type = 0xffff;
	_Static_assert(offsetof(struct flow_eth, eth) == sizeof(struct ibv_flow_attr), "the spec follows the attr unpadded");
	flow = ibv_create_flow(qp, &fl.attr);
	if (!flow) die("ibv_create_flow");
}

static void udp_open(void)
{
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK), .sin_port = htons(o.udp_base + o.node) };
	int sz = 64 << 20;

	usock = socket(AF_INET, SOCK_DGRAM | SOCK_NONBLOCK, 0);
	if (usock < 0 || bind(usock, (void *)&a, sizeof a)) die("udp bind");
	setsockopt(usock, SOL_SOCKET, SO_RCVBUFFORCE, &sz, sizeof sz);
	setsockopt(usock, SOL_SOCKET, SO_SNDBUFFORCE, &sz, sizeof sz);
}

/* Send one frame made of a 64-B header and (for a fragment) the payload to
 * one peer. wrid != 0: signal its completion with it. */
static int xsend(int peer, uint8_t *hdr, uint8_t *pay, uint32_t pay_len, uint64_t wrid, int signal)
{
	if (o.udp) {
		struct sockaddr_in a = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK), .sin_port = htons(o.udp_base + peer) };
		struct iovec v[2] = { { hdr, HDR_BYTES }, { pay, pay_len } };
		struct msghdr m = { .msg_name = &a, .msg_namelen = sizeof a, .msg_iov = v, .msg_iovlen = pay_len ? 2 : 1 };
		return sendmsg(usock, &m, 0) < 0 ? -1 : 0;
	}
	struct ibv_sge sg[2] = { { (uintptr_t)hdr, HDR_BYTES, mr->lkey }, { (uintptr_t)pay, pay_len, mr->lkey } };
	struct ibv_send_wr wr = { .wr_id = wrid, .sg_list = sg, .num_sge = pay_len ? 2 : 1, .opcode = IBV_WR_SEND,
				  .send_flags = (signal ? IBV_SEND_SIGNALED : 0) | (pay_len ? 0 : IBV_SEND_INLINE) }, *bad;
	return ibv_post_send(qp, &wr, &bad);
}

#define RQ_DEPTH 4096
static int rq_posted;           /* RX: buffers in the receive queue */

static void post_rx(uint32_t b)
{
	struct ibv_sge sg = { (uintptr_t)(pool + (size_t)b * FRAME_BYTES), FRAME_BYTES, mr->lkey };
	struct ibv_recv_wr wr = { .wr_id = b, .sg_list = &sg, .num_sge = 1 }, *bad;
	if (ibv_post_recv(qp, &wr, &bad)) die("ibv_post_recv");
	rq_posted++;
}

/* RX's free buffers. Verbs: the receive queue holds up to RQ_DEPTH, the rest
 * wait in the spare stack - pages held for the consumer leave the queue, and
 * the spares refill it, so a consumer a few ms behind does not empty it (an
 * empty queue drops frames, a dropped fragment is a gap, a gap halts).
 * UDP: the spare stack is what recv() reads into. */
static uint32_t *rx_spare;
static int rx_nspare;

static void give_back(uint32_t b)
{
	if (!o.udp && rq_posted < RQ_DEPTH) post_rx(b);
	else rx_spare[rx_nspare++] = b;
}

static void rq_refill(void)
{
	while (!o.udp && rq_posted < RQ_DEPTH && rx_nspare)
		post_rx(rx_spare[--rx_nspare]);
}

/* ---- TX ---- */
static void fill_hdr(uint8_t *h, int peer, uint64_t round, int kind, uint16_t len, uint16_t idx)
{
	memset(h, 0, HDR_BYTES);
	if (peer < 0)
		memset(h, 0xff, 6);         /* broadcast: the switch replicates it to every peer, as for SSR */
	else
		memcpy(h, o.mac[peer], 6);
	memcpy(h + 6, o.mac[o.node], 6);
	be16w(h + 12, ETHERTYPE);
	h[OFF_NODE] = o.node;
	be32w(h + OFF_RUN, o.run_id);
	be64w(h + OFF_ROUND, round);
	be16w(h + OFF_LENGTH, len);
	h[OFF_KIND] = kind;
	be16w(h + OFF_FRAG_IDX, idx);
}

static void tx_reap(void)
{
	struct ibv_wc wc[64];
	int n, i;
	uint64_t t = now_ns();

	/* every TX loop passes here: the longest it was away is how long it was not running */
	if (stx.tx_last >= start_round * o.round_ns && t - stx.tx_last > stx.tx_gap_max) {
		stx.tx_gap_max = t - stx.tx_last;
		stx.tx_gap_max_at = t;
	}
	stx.tx_last = t;

	if (o.udp) {        /* sendmsg copied it */
		__atomic_store_n(&ring_done, ring_next, __ATOMIC_RELEASE);
		return;
	}
	n = ibv_poll_cq(scq, 64, wc);
	for (i = 0; i < n; i++) {
		if (wc[i].status != IBV_WC_SUCCESS) {
			fprintf(stderr, "send completion: %s\n", ibv_wc_status_str(wc[i].status));
			halted = 2;
			stop_flag = 1;
		}
		if (wc[i].wr_id != CTRL_WRID)
			__atomic_store_n(&ring_done, wc[i].wr_id + 1, __ATOMIC_RELEASE);
	}
}

static void pin(int cpu)
{
	cpu_set_t s;

	if (cpu < 0)
		return;
	CPU_ZERO(&s);
	CPU_SET(cpu, &s);
	if (pthread_setaffinity_np(pthread_self(), sizeof s, &s))
		fprintf(stderr, "cannot pin to cpu %d\n", cpu);
}

static void *tx_thread(void *arg)
{
	(void)arg;
	pin(o.cpu[0]);
	for (uint64_t R = start_round; R <= stop_round && !stop_flag; R++) {
		uint64_t b = R * o.round_ns, t, late;
		cnt_t ack[MAXN] = { 0 };
		int k;

		while ((t = now_ns()) < b + o.tx_start_ns)
			tx_reap();
		late = t - (b + o.tx_start_ns);
		if (late > stx.tx_late_max) { stx.tx_late_max = late; stx.tx_late_max_at = t; }
		if (late > o.guard_ns) stx.tx_late_over_guard++;
		if (late > o.round_ns) {        /* a whole round lost: we are no longer in step */
			halted = 3; halt_round = R; stop_flag = 1;
			break;
		}
		/* the counts of R-1 are final once RX's clock has passed R's boundary */
		while (__atomic_load_n(&rx_round, __ATOMIC_ACQUIRE) < R && !stop_flag)
			;
		t = now_ns() - t;
		if (t > stx.tx_wait_rx_max) stx.tx_wait_rx_max = t;
		if (R > start_round) {
			for (k = 0; k < o.n; k++)
				ack[k] = k == o.node ? self_sent[(R - 1) % D] : pcount[(R - 1) % D][k];
		}
		self_sent[R % D] = 0;
		for (k = o.unicast ? 0 : -1; k < (o.unicast ? o.n : 0); k++) {
			uint8_t h[HDR_BYTES];
			if (k == o.node)
				continue;
			fill_hdr(h, k, R, KIND_CTRL, 0, 0);
			h[OFF_SOUND_SET] = __atomic_load_n(&sound, __ATOMIC_RELAXED);
			for (int j = 0; j < MAXN; j++)
				be16w(h + OFF_ACK + 2 * j, ack[j]);
			be64w(h + OFF_TX_TS, now_ns());
			if (xsend(k < 0 ? 0 : k, h, NULL, 0, CTRL_WRID, k < 0 || k == LAST_PEER)) {
				perror("send (control frame)");
				halted = 2; halt_round = R; stop_flag = 1;
			}
			stx.ctrl_sent++;
		}
		if (R == stop_round)
			break;      /* the last control frame carries the last round's ack; no payload */

		/* the payload window: fragments START by the cutoff, one every
		 * (N-1) frame times: a receiver takes N-1 senders on one port */
		uint64_t t_free = b + pay_start, f = 0;
		while (!stop_flag) {
			t = now_ns();
			if ((t > t_free ? t : t_free) > b + cutoff || f >= (uint64_t)frags_cap)
				break;
			tx_reap();
			if (ring_next == __atomic_load_n(&ring_head, __ATOMIC_ACQUIRE))
				continue;
			uint32_t e = ring_next & ring_mask;
			uint8_t *ent = ring + (size_t)e * FRAME_BYTES;
			struct probe *p = (struct probe *)(ent + HDR_BYTES);
			uint64_t start = t > t_free ? t : t_free;
			p->t3 = t;
			for (k = o.unicast ? 0 : -1; k < (o.unicast ? o.n : 0); k++) {
				uint8_t *h;
				if (k == o.node)
					continue;
				h = hdrs + ((size_t)e * MAXN + (k < 0 ? 0 : k)) * HDR_BYTES;
				fill_hdr(h, k, R, KIND_PAYLOAD, FRAG_BYTES, (uint16_t)f);
				if (xsend(k < 0 ? 0 : k, h, ent + HDR_BYTES, FRAG_BYTES, ring_next, k < 0 || k == LAST_PEER)) {
					perror("send (fragment)");
					halted = 2; halt_round = R; stop_flag = 1;
				}
			}
			ring_next++;
			f++;
			stx.frags_sent++;
			t_free = start + (uint64_t)(o.n - 1) * t_frame;
		}
		self_sent[R % D] = (cnt_t)f;
		__atomic_store_n(&tx_closed, R, __ATOMIC_RELEASE);
		stx.tx_rounds++;
	}
	/* let the last sends complete */
	for (uint64_t give_up = now_ns() + 10000000; ring_done < ring_next && now_ns() < give_up; )
		tx_reap();
	return NULL;
}

/* ---- RX ---- */
static uint8_t witness[D];
/* A peer's ack that arrived while our TX had not yet published its own count
 * for the round (it was descheduled between the cutoff and the publication):
 * compared at the decision instead. The count is final at the cutoff, as in
 * the hardware; only its publication was late, and judging it late would halt
 * SW-SSR for a reason SSR does not have. TX still not done at the deadline is
 * a real miss. */
static uint8_t pend_ack[D][MAXN][ACK_BYTES], pend_mask[D];   /* the frame's ack bytes */
static uint32_t pages[D][MAXN][MAXF];

static void open_round(uint64_t r)
{
	memset(pcount[r % D], 0, sizeof pcount[0]);
	witness[r % D] = 0;
	pend_mask[r % D] = 0;
}

/* A peer's ack equals ours over the members of S (count_ack.md section 11). */
static int agrees(const cnt_t *row, const uint8_t *ack, uint8_t S)
{
	for (int k = 0; k < o.n; k++)
		if ((S >> k & 1) && row[k] != be16r(ack + 2 * k))
			return 0;
	return 1;
}

/* Our own row about round r: what we hold of every peer, and what we sent. */
static int own_row(uint64_t r, cnt_t *row)
{
	if (__atomic_load_n(&tx_closed, __ATOMIC_ACQUIRE) < r)
		return 0;       /* TX has not closed r: it is behind its own window */
	memset(row, 0, MAXN * sizeof *row);
	for (int k = 0; k < o.n; k++)
		row[k] = k == o.node ? self_sent[r % D] : pcount[r % D][k];
	return 1;
}

static void evaluate(uint64_t r, uint64_t t)
{
	cnt_t row[MAXN];
	uint8_t w;

	if (pend_mask[r % D] && own_row(r, row))
		for (int k = 0; k < o.n; k++)
			if ((pend_mask[r % D] >> k & 1) && agrees(row, pend_ack[r % D][k], sound))
				witness[r % D] |= 1u << k;
	w = (witness[r % D] & sound) | (uint8_t)(1u << o.node);

	if (__builtin_popcount(w) < o.quorum) {
		halted = 1; halt_round = r; halt_witness = w; stop_flag = 1;
		return;
	}
	uint8_t used = sound;      /* what was compared under: what is committed of whom */
	__atomic_store_n(&sound, w, __ATOMIC_RELAXED);
	srx.commits++;
	/* the pages of a node outside it were never part of any comparison */
	for (int k = 0; k < o.n; k++)
		if (k != o.node && !(used >> k & 1))
			for (int f = 0; f < pcount[r % D][k]; f++)
				give_back(pages[r % D][k][f]);
	if (rec_head - __atomic_load_n(&rec_tail, __ATOMIC_ACQUIRE) >= REC_N) {
		/* the consumer is a ring behind: drop the record, keep the buffers */
		srx.lost_records++;
		for (int k = 0; k < o.n; k++)
			if (k != o.node && (used >> k & 1))
				for (int f = 0; f < pcount[r % D][k]; f++)
					give_back(pages[r % D][k][f]);
		return;
	}
	struct record *rec = &recs[rec_head % REC_N];
	rec->round = r;
	rec->t5 = t;
	rec->sound = w;
	for (int k = 0; k < o.n; k++) {
		rec->cnt[k] = !(used >> k & 1) ? 0 : k == o.node ? self_sent[r % D] : pcount[r % D][k];
		if (k != o.node)
			memcpy(rec->buf[k], pages[r % D][k], rec->cnt[k] * sizeof(uint32_t));
	}
	__atomic_store_n(&rec_head, rec_head + 1, __ATOMIC_RELEASE);
}

static void on_frame(uint32_t b, uint64_t t, uint64_t cur)
{
	uint8_t *fr = pool + (size_t)b * FRAME_BYTES;
	int k = fr[OFF_NODE], kind = fr[OFF_KIND];
	uint64_t r = be64r(fr + OFF_ROUND);

	srx.frames++;
	if (be16r(fr + 12) != ETHERTYPE || be32r(fr + OFF_RUN) != o.run_id || k >= o.n || k == o.node || !(sound & (1u << k))) {
		srx.wrong_run++;
		give_back(b);
		return;
	}
	if (kind == KIND_PAYLOAD) {
		uint16_t idx = be16r(fr + OFF_FRAG_IDX);
		if (r != cur) {                         /* only the open round counts */
			srx.pay_late++;
		} else if (idx == pcount[r % D][k] && idx < MAXF) {
			pages[r % D][k][idx] = b;
			pcount[r % D][k]++;
			((struct probe *)(fr + HDR_BYTES))->t4 = t;
			return;                         /* kept until the consumer is done with it */
		} else {
			srx.gap++;
		}
		give_back(b);
		return;
	}
	/* a control frame of round r: its ack is about r - 1 */
	uint64_t b_r = r * o.round_ns;
	if (r != cur || t > b_r + deadline) {
		if (r > cur) srx.ctrl_early++; else srx.ctrl_late++;
	} else if (r > start_round) {
		cnt_t row[MAXN];
		uint64_t hop = t - be64r(fr + OFF_TX_TS);
		hadd(H[H_CTRL_HOP], (int64_t)hop);
		if (hop > srx.ctrl_hop_max) srx.ctrl_hop_max = hop;
		if (fr[OFF_SOUND_SET] != sound)
			srx.ack_disagree++;     /* another sound set: not a witness, whatever its ack */
		else if (!own_row(r - 1, row)) {
			srx.ack_unready++;
			memcpy(pend_ack[(r - 1) % D][k], fr + OFF_ACK, ACK_BYTES);
			pend_mask[(r - 1) % D] |= 1u << k;
		}
		else if (!agrees(row, fr + OFF_ACK, sound))
			srx.ack_disagree++;
		else
			witness[(r - 1) % D] |= 1u << k;
	}
	give_back(b);
}

static void *rx_thread(void *arg)
{
	uint64_t opened = start_round - 1, evaluated = start_round - 1, last = 0;
	(void)arg;
	pin(o.cpu[1]);
	while (!stop_flag) {
		uint32_t bufs[64];
		int n = 0, i;
		uint64_t t, cur;

		/* buffers the consumer is done with */
		while (free_tail != __atomic_load_n(&free_head, __ATOMIC_ACQUIRE))
			give_back(freeq[free_tail++ % NB]);
		__atomic_store_n(&free_tail, free_tail, __ATOMIC_RELEASE);

		if (o.udp) {
			while (n < 64 && rx_nspare) {
				uint32_t bb = rx_spare[rx_nspare - 1];
				if (recv(usock, pool + (size_t)bb * FRAME_BYTES, FRAME_BYTES, 0) <= 0)
					break;
				rx_nspare--;
				bufs[n++] = bb;
			}
		} else {
			struct ibv_wc wc[64];
			n = ibv_poll_cq(rcq, 64, wc);
			rq_posted -= n > 0 ? n : 0;
			if (!rq_posted) srx.rq_empty++;
			for (i = 0; i < n; i++) {
				if (wc[i].status != IBV_WC_SUCCESS) {
					fprintf(stderr, "recv completion: %s\n", ibv_wc_status_str(wc[i].status));
					halted = 2; stop_flag = 1;
				}
				bufs[i] = (uint32_t)wc[i].wr_id;
			}
			rq_refill();
		}
		t = now_ns();
		/* stalls count from the start: before it the thread only waits */
		if (last >= start_round * o.round_ns && t - last > srx.rx_gap_max) { srx.rx_gap_max = t - last; srx.rx_gap_max_at = t; }
		last = t;
		cur = t / o.round_ns;
		/* open the rounds our clock has reached before looking at what
		 * arrived: a frame is judged by the round it arrived in */
		while (opened < cur && opened < stop_round)
			open_round(++opened);
		for (i = 0; i < n; i++)
			on_frame(bufs[i], t, cur);
		__atomic_store_n(&rx_round, opened, __ATOMIC_RELEASE);
		/* round r is decided at r+1's deadline */
		while (evaluated + 1 < stop_round && t >= (evaluated + 2) * o.round_ns + deadline && !stop_flag)
			evaluate(++evaluated, t);
		if (evaluated + 1 >= stop_round)
			break;
	}
	return NULL;
}

/* ---- the application ---- */
#define OWN_N (1u << 20)
static uint64_t *own_t0, *own_t1;

static void *prod_thread(void *arg)
{
	uint64_t t_start = start_round * o.round_ns, t_end = t_start + (uint64_t)(o.seconds * 1e9), next = t_start;
	uint32_t seq = 0;
	unsigned short xs[3] = { (unsigned short)o.node, (unsigned short)getpid(), 0x5353 };
	(void)arg;
	pin(o.cpu[2]);
	while (!stop_flag && next < t_end) {
		uint64_t t;
		while ((t = now_ns()) < next && !stop_flag)
			;
		if (t < next)
			break;      /* stopped while waiting */
		if (t - next > spr.sched_lag_max) spr.sched_lag_max = t - next;
		if (t - next > 20000) spr.sched_late++;
		spr.proposed++;
		if (ring_head - __atomic_load_n(&ring_done, __ATOMIC_ACQUIRE) >= ring_n) {
			spr.rejected++;
		} else {
			uint8_t *ent = ring + (size_t)(ring_head & ring_mask) * FRAME_BYTES;
			struct probe *p = (struct probe *)(ent + HDR_BYTES);
			p->magic = PROBE_MAGIC;
			p->node = o.node;
			p->seq = seq;
			p->t0 = next;
			p->t1 = now_ns();
			p->t3 = p->t4 = 0;
			own_t0[seq % OWN_N] = next;
			own_t1[seq % OWN_N] = p->t1;
			seq++;
			__atomic_store_n(&ring_head, ring_head + 1, __ATOMIC_RELEASE);
		}
		next += (uint64_t)(-log(1.0 - erand48(xs)) * o.interval_ns);
	}
	/* Stay until the run ends. A thread that exits unmaps its stack, and the
	 * TLB shootdown interrupts every other core of the process: at 3.0 s, the
	 * end of the load, it halted the two nodes left in two runs out of two. */
	while (!stop_flag)
		usleep(1000);
	return NULL;
}

static void *cons_thread(void *arg)
{
	uint64_t own_seq = 0;
	(void)arg;
	pin(o.cpu[3]);
	while (1) {
		if (rec_tail == __atomic_load_n(&rec_head, __ATOMIC_ACQUIRE)) {
			if (stop_flag && rec_tail == __atomic_load_n(&rec_head, __ATOMIC_ACQUIRE))
				break;
			continue;
		}
		struct record *rec = &recs[rec_tail % REC_N];
		uint64_t t6 = now_ns();
		scs.records++;
		if (t6 - rec->t5 > 50000) scs.seen_late++;
		for (int i = 0; i < rec->cnt[o.node]; i++, own_seq++) {
			hadd(H[H_OWN], (int64_t)(t6 - own_t0[own_seq % OWN_N]));
			scs.committed++;
		}
		for (int k = 0; k < o.n; k++) {
			if (k == o.node)
				continue;
			for (int f = 0; f < rec->cnt[k]; f++) {
				uint32_t b = rec->buf[k][f];
				const struct probe *p = (const struct probe *)(pool + (size_t)b * FRAME_BYTES + HDR_BYTES);
				if (p->magic == PROBE_MAGIC) {
					hadd(H[H_PEER], (int64_t)(t6 - p->t0));
					hadd(H[H_WAIT_TX], (int64_t)(p->t3 - p->t1));
					hadd(H[H_HOP], (int64_t)(p->t4 - p->t3));
					hadd(H[H_TO_DECIDE], (int64_t)(rec->t5 - p->t4));
					hadd(H[H_TO_APP], (int64_t)(t6 - rec->t5));
				}
				scs.peer_reqs++;
				while (free_head - __atomic_load_n(&free_tail, __ATOMIC_ACQUIRE) >= NB)
					;
				freeq[free_head % NB] = b;
				__atomic_store_n(&free_head, free_head + 1, __ATOMIC_RELEASE);
			}
		}
		__atomic_store_n(&rec_tail, rec_tail + 1, __ATOMIC_RELEASE);
	}
	return NULL;
}

/* ---- setup ---- */

/* All memory on the NIC's NUMA node and out of automatic NUMA balancing, as
 * ssr-bench does (bench/ssr_bench.c bind_memory_to_nic_node: the balancer's
 * hinting faults stalled pinned threads for ms on the two-node Xeons). */
static void bind_memory_to_nic_node(void)
{
	char sys[256];
	unsigned long mask;
	int node = -1;
	FILE *f;

	if (o.udp) {
		/* no NIC: the node of the TX core. Unbound, the balancer's first scan
		 * (~1 s after the start) stalled the threads 170-200 us and halted a
		 * node at 500 us rounds, in two runs out of two. */
		for (int n = 0; n < 8 && node < 0 && o.cpu[0] >= 0; n++) {
			snprintf(sys, sizeof sys, "/sys/devices/system/cpu/cpu%d/node%d", o.cpu[0], n);
			if (access(sys, F_OK) == 0)
				node = n;
		}
	} else {
		snprintf(sys, sizeof sys, "/sys/class/infiniband/%s/device/numa_node", o.ibdev);
		f = fopen(sys, "r");
		if (f) {
			if (fscanf(f, "%d", &node) != 1) node = -1;
			fclose(f);
		}
	}
	if (node < 0 || node >= (int)(8 * sizeof mask))
		return;
	mask = 1UL << node;
	if (syscall(SYS_set_mempolicy, 2 /* MPOL_BIND */, &mask, 8 * sizeof mask + 1))
		perror("set_mempolicy");
}
static void derive(void)
{
	o.quorum = o.n / 2 + 1;
	t_frame = (uint64_t)ceil((FRAME_BYTES + WIRE_EXTRA) * 8 / o.gbps);
	t_ctrl = (uint64_t)ceil((HDR_BYTES + WIRE_EXTRA) * 8 / o.gbps);
	/* As ssrd's derive_round: the control frame at tx_start, its N-1 copies
	 * back to back, then the payload. The deadline waits for a slow peer
	 * (guard) whose control frame took ctrl_prop to be polled; the cutoff is
	 * the last start whose N-1 copies are polled at every peer before that
	 * peer's boundary, a fast peer (guard) included. tx_start doubles as the
	 * settle time: TX reads the counts only after RX has opened the round. */
	pay_start = o.tx_start_ns + (uint64_t)(o.n - 1) * t_ctrl;
	deadline = o.tx_start_ns + (uint64_t)(o.n - 1) * t_ctrl + o.guard_ns + o.ctrl_prop_ns;
	if (o.round_ns < (uint64_t)(o.unicast ? o.n - 1 : 1) * t_frame + o.prop_ns + o.guard_ns + pay_start) {
		fprintf(stderr, "round %" PRIu64 " ns has no room for a fragment (prop %" PRIu64 ", guard %" PRIu64 ")\n",
			o.round_ns, o.prop_ns, o.guard_ns);
		exit(1);
	}
	cutoff = o.round_ns - (uint64_t)(o.unicast ? o.n - 1 : 1) * t_frame - o.prop_ns - o.guard_ns;
	frags_cap = (int)((cutoff - pay_start) / ((uint64_t)(o.n - 1) * t_frame)) + 1;
	if (frags_cap > o.frags) frags_cap = o.frags;
	if (deadline >= o.round_ns) {
		fprintf(stderr, "deadline %" PRIu64 " is past the round\n", deadline);
		exit(1);
	}
}

static int parse_macs(const char *s)
{
	int n = 0;
	while (*s && n < MAXN) {
		unsigned m[6];
		if (sscanf(s, "%x:%x:%x:%x:%x:%x", &m[0], &m[1], &m[2], &m[3], &m[4], &m[5]) != 6)
			return -1;
		for (int i = 0; i < 6; i++) o.mac[n][i] = m[i];
		n++;
		s = strchr(s, ',');
		if (!s) break;
		s++;
	}
	return n;
}

static void usage(const char *p)
{
	fprintf(stderr,
		"usage: %s --node I (--macs M0,M1,.. --ibdev mlx5_0 [--ibport 1] | --udp N [--udp-base P])\n"
		"          (--ssr-dev /dev/ssrN | --phc /dev/ptpN) --start-ns PHC_NS\n"
		"          [--round-ns T] [--tx-start-ns S] [--guard-ns G] [--prop-ns P] [--ctrl-prop-ns C] [--frags F]\n"
		"          [--run-id X] [--seconds S] [--load-pct L | --interval-ns I] [--cores tx,rx,prod,cons] [--ring-log2 L]\n"
		"       %s (--ssr-dev ... | --phc ...) --print-phc     the PHC's time now, ns (to pick --start-ns)\n", p, p);
	exit(1);
}

static void on_signal(int s) { (void)s; stop_flag = 1; }

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "node", 1, 0, 'n' }, { "macs", 1, 0, 'm' }, { "ibdev", 1, 0, 'd' }, { "ibport", 1, 0, 'p' },
		{ "udp", 1, 0, 'u' }, { "udp-base", 1, 0, 'U' }, { "ssr-dev", 1, 0, 's' }, { "phc", 1, 0, 'P' },
		{ "round-ns", 1, 0, 'T' }, { "tx-start-ns", 1, 0, 'S' }, { "guard-ns", 1, 0, 'g' }, { "prop-ns", 1, 0, 'r' },
		{ "ctrl-prop-ns", 1, 0, 'c' }, { "frags", 1, 0, 'f' }, { "run-id", 1, 0, 'R' }, { "start-ns", 1, 0, 'a' },
		{ "seconds", 1, 0, 't' }, { "interval-ns", 1, 0, 'i' }, { "cores", 1, 0, 'C' }, { "ring-log2", 1, 0, 'L' },
		{ "print-phc", 0, 0, 'Q' }, { "gbps", 1, 0, 'G' }, { "load-pct", 1, 0, 'l' }, { "unicast", 0, 0, 'Y' }, { 0 } };
	pthread_t th[4], clk;
	int c, i;

	while ((c = getopt_long(argc, argv, "", lo, NULL)) != -1) {
		switch (c) {
		case 'n': o.node = atoi(optarg); break;
		case 'm': o.n = parse_macs(optarg); break;
		case 'd': o.ibdev = optarg; break;
		case 'p': o.ibport = atoi(optarg); break;
		case 'u': o.udp = 1; o.unicast = 1; o.n = atoi(optarg); break;
		case 'U': o.udp_base = atoi(optarg); break;
		case 's': o.ssr_dev = optarg; break;
		case 'P': o.phc = optarg; break;
		case 'T': o.round_ns = strtoull(optarg, 0, 0); break;
		case 'S': o.tx_start_ns = strtoull(optarg, 0, 0); break;
		case 'g': o.guard_ns = strtoull(optarg, 0, 0); break;
		case 'r': o.prop_ns = strtoull(optarg, 0, 0); break;
		case 'c': o.ctrl_prop_ns = strtoull(optarg, 0, 0); break;
		case 'f': o.frags = atoi(optarg); break;
		case 'R': o.run_id = strtoul(optarg, 0, 0); break;
		case 'a': o.start_ns = strtoull(optarg, 0, 0); break;
		case 't': o.seconds = atof(optarg); break;
		case 'i': o.interval_ns = atof(optarg); break;
		case 'C': sscanf(optarg, "%d,%d,%d,%d", &o.cpu[0], &o.cpu[1], &o.cpu[2], &o.cpu[3]); break;
		case 'L': o.ring_log2 = atoi(optarg); break;
		case 'Q': o.print_phc = 1; break;
		case 'G': o.gbps = atof(optarg); break;
		case 'l': o.load_pct = atof(optarg); break;
		case 'Y': o.unicast = 1; break;
		default: usage(argv[0]);
		}
	}
	if (o.ssr_dev) ssr_clock_open_for_ssr(o.ssr_dev);
	else if (o.phc) ssr_clock_open(o.phc);
	else usage(argv[0]);
	if (o.print_phc) {
		printf("%" PRIu64 "\n", now_ns());
		return 0;
	}
	if (o.node < 0 || o.node >= o.n || o.n < 2 || o.n > MAXN || !o.start_ns || (!o.udp && !o.ibdev) || o.frags > MAXF)
		usage(argv[0]);
	if (o.udp)
		for (i = 0; i < o.n; i++) {      /* only for the frames' MAC fields */
			o.mac[i][0] = 0x02;
			o.mac[i][5] = i;
		}
	derive();
	sound = (uint8_t)((1u << o.n) - 1);     /* the run starts with everyone in */
	/* load: % of this configuration's capacity, frags_cap fragments a round */
	if (!o.interval_ns)
		o.interval_ns = (double)o.round_ns / frags_cap * 100 / (o.load_pct ? o.load_pct : 10);
	start_round = (o.start_ns + o.round_ns - 1) / o.round_ns;
	stop_round = start_round + (uint64_t)ceil((o.seconds * 1e9 + 100e6) / o.round_ns);

	bind_memory_to_nic_node();
	ring_n = 1u << o.ring_log2;
	ring_mask = ring_n - 1;
	region_bytes = (size_t)ring_n * FRAME_BYTES + (size_t)ring_n * MAXN * HDR_BYTES + (size_t)NB * FRAME_BYTES;
	region = mmap(NULL, region_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
	if (region == MAP_FAILED) die("mmap");
	ring = region;
	hdrs = ring + (size_t)ring_n * FRAME_BYTES;
	pool = hdrs + (size_t)ring_n * MAXN * HDR_BYTES;
	recs = calloc(REC_N, sizeof *recs);
	freeq = calloc(NB, sizeof *freeq);
	rx_spare = calloc(NB, sizeof *rx_spare);
	own_t0 = calloc(OWN_N, sizeof *own_t0);
	own_t1 = calloc(OWN_N, sizeof *own_t1);
	for (i = 0; i < H_N; i++)
		H[i] = calloc(1, sizeof *H[i]);
	if (o.udp) {
		udp_open();
		for (i = 0; i < NB; i++) rx_spare[rx_nspare++] = i;
	} else {
		verbs_open();
		for (i = NB - 1; i >= 0; i--) rx_spare[rx_nspare++] = i;
		rq_refill();
	}
	if (mlockall(MCL_CURRENT | MCL_FUTURE))
		perror("mlockall");
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);

	printf("SW-SSR node %d of %d, %s, round %" PRIu64 " ns: frame %" PRIu64 " ns, tx_start %" PRIu64 ", deadline %" PRIu64
	       ", payload [%" PRIu64 ", %" PRIu64 "] = %d fragments, prop %" PRIu64 " ctrl_prop %" PRIu64 " guard %" PRIu64 "\n",
	       o.node, o.n, o.udp ? "UDP loopback (test)" : o.ibdev, o.round_ns, t_frame, o.tx_start_ns, deadline,
	       pay_start, cutoff, frags_cap, o.prop_ns, o.ctrl_prop_ns, o.guard_ns);
	printf("rounds %" PRIu64 "..%" PRIu64 ", load 1 request per %.0f ns (%.1f %% of %d fragments a round)\n",
	       start_round, stop_round, o.interval_ns, 100.0 * o.round_ns / o.interval_ns / frags_cap, frags_cap);
	fflush(stdout);
	if (now_ns() + 50000000 > start_round * o.round_ns) {
		fprintf(stderr, "--start-ns is less than 50 ms ahead\n");
		return 1;
	}
	/* Everything not pinned (main, the clock thread) off the four pinned
	 * cores, as ssr-bench does: on all cores the clock thread could land on a
	 * spinner's core and be preempted there inside its seqlock write, and
	 * every thread reading the clock spun until it got the core back, all at
	 * once for 0.7-3 ms (found by selfint, 2026-10-09). */
	{
		cpu_set_t rest;
		sched_getaffinity(0, sizeof rest, &rest);
		for (i = 0; i < 4; i++) if (o.cpu[i] >= 0) CPU_CLR(o.cpu[i], &rest);
		sched_setaffinity(0, sizeof rest, &rest);
	}
	pthread_create(&clk, NULL, ssr_clock_thread, (void *)&stop_flag);
	pthread_create(&th[1], NULL, rx_thread, NULL);
	pthread_create(&th[3], NULL, cons_thread, NULL);
	pthread_create(&th[0], NULL, tx_thread, NULL);
	pthread_create(&th[2], NULL, prod_thread, NULL);
	pthread_join(th[1], NULL);      /* RX ends the run: the last round decided, or a halt */
	stop_flag = 1;
	pthread_join(th[0], NULL);
	pthread_join(th[2], NULL);
	pthread_join(th[3], NULL);
	pthread_join(clk, NULL);

	if (halted)
		printf("HALTED: reason %d (%s) round %" PRIu64 " (%" PRIu64 " rounds after the start) witness 0x%02x\n",
		       halted, halted == 1 ? "no quorum" : halted == 2 ? "transport error" : "TX lost a round",
		       halt_round, halt_round - start_round, halt_witness);
	printf("tx: %" PRIu64 " control frames, %" PRIu64 " fragments, late max %.2f us at %+.1f ms (%" PRIu64 " > guard), waited for rx max %.2f us,"
	       " loop gap max %.2f us at %+.1f ms\n",
	       stx.ctrl_sent, stx.frags_sent, stx.tx_late_max / 1e3, ((double)stx.tx_late_max_at - start_round * o.round_ns) / 1e6,
	       stx.tx_late_over_guard, stx.tx_wait_rx_max / 1e3, stx.tx_gap_max / 1e3,
	       ((double)stx.tx_gap_max_at - start_round * o.round_ns) / 1e6);
	printf("rx: %" PRIu64 " frames, poll gap max %.2f us at %+.1f ms, ctrl late %" PRIu64 " early %" PRIu64 ", payload late %" PRIu64
	       ", gaps %" PRIu64 ", ack disagree %" PRIu64 " unready %" PRIu64 ", foreign %" PRIu64 ", commits %" PRIu64 ", records lost %" PRIu64 ", rq empty %" PRIu64 "\n",
	       srx.frames, srx.rx_gap_max / 1e3, ((double)srx.rx_gap_max_at - start_round * o.round_ns) / 1e6, srx.ctrl_late, srx.ctrl_early, srx.pay_late, srx.gap, srx.ack_disagree,
	       srx.ack_unready, srx.wrong_run, srx.commits, srx.lost_records, srx.rq_empty);
	for (i = 0; i < H_N; i++)
		if (H[i]->n)
			printf("%-24s n %9" PRIu64 "  mean %8.2f  p50 %8.2f  p99 %8.2f  p99.9 %8.2f  max %9.2f us\n", hname[i], H[i]->n,
			       H[i]->sum / 1e3 / H[i]->n, hpct(H[i], .5), hpct(H[i], .99), hpct(H[i], .999), H[i]->max / 1e3);
	{
		double sec = o.seconds;
		struct hist *h = H[H_OWN];
		printf("SUMMARY node=%d mode=swssr arrivals=poisson interval_ns=%.0f seconds=%.3f proposed=%" PRIu64 " rejected=%" PRIu64
		       " committed=%" PRIu64 " offered_rps=%.1f committed_rps=%.1f records=%" PRIu64 " lost=%" PRIu64
		       " own_unmatched=0 own_synced=1 torn=0 seen_late=%" PRIu64 " sched_late=%" PRIu64 " sched_stalls=0"
		       " sched_lag_max_us=%.1f sched_lag_max_at_s=0 peers=%" PRIu64
		       " lat_min=%.2f lat_p50=%.2f lat_p90=%.2f lat_p99=%.2f lat_p999=%.2f lat_max=%.2f lat_mean=%.2f"
		       " halted=%d halt_round_rel=%" PRIu64 " round_ns=%" PRIu64 " frags_cap=%d tx_late_max_us=%.2f rx_gap_max_us=%.2f"
		       " ctrl_late=%" PRIu64 " pay_late=%" PRIu64 " ack_disagree=%" PRIu64 " hop_max_us=%.2f ctrl_hop_max_us=%.2f tx_gap_max_us=%.2f\n",
		       o.node, o.interval_ns, sec, spr.proposed, spr.rejected, scs.committed, spr.proposed / sec, scs.committed / sec,
		       scs.records, srx.lost_records, scs.seen_late, spr.sched_late, spr.sched_lag_max / 1e3, scs.peer_reqs,
		       h->n ? h->min / 1e3 : 0, hpct(h, .5), hpct(h, .9), hpct(h, .99), hpct(h, .999), h->max / 1e3,
		       h->n ? h->sum / 1e3 / h->n : 0, halted, halted ? halt_round - start_round : 0, o.round_ns, frags_cap,
		       stx.tx_late_max / 1e3, srx.rx_gap_max / 1e3, srx.ctrl_late, srx.pay_late, srx.ack_disagree,
		       H[H_HOP]->max / 1e3, srx.ctrl_hop_max / 1e3, stx.tx_gap_max / 1e3);
	}
	return halted ? 2 : 0;
}
