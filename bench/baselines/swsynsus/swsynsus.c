/* swsynsus.c - SW-Synsus: Synsus's protocol with the dataplane in software.
 *
 * The baseline that isolates what Synsus's hardware buys. Same protocol
 * (docs/count_ack.md), same frames (fpga/rtl/synsus_packet.vh: 64-B header,
 * 960-B fragment in a 1-KiB frame since rev106, ethertype 0x88B5), a PTP clock
 * (each ConnectX port's own PHC, kept in step by ptp.sh's ptp4l, read through
 * control/synsus_clock.h),
 * same open-loop load and the same SUMMARY keys as bench/synsus_bench.c - but the
 * rounds are kept, the fragments sent, counted and checked, and the decision
 * taken by CPU threads on a kernel-bypass NIC (a ConnectX raw-packet QP),
 * the way a software synchronous SMR (Chora, Watchmaker) runs. What changes
 * against Synsus is exactly the dataplane: a thread instead of a state machine.
 *
 * Threads, each pinned to its own core (--cores TX,RX,PROD,CONS):
 *
 *   TX    the round clock and the sender (synsus_core's boundary + synsus_tx_engine):
 *         at boundary + tx_start it sends the control frame (ack = the counts
 *         of the previous round), then admits fragments from the proposal ring
 *         until the cutoff, each to every peer, accounted at line rate.
 *   RX    the receiver and the decision (synsus_rx_engine + presence tracker +
 *         synsus_core's evaluation): stamps every frame when it polls it, filters
 *         by run / round / deadline, counts fragments as a prefix per peer,
 *         compares a peer's ack with its own vector (the witness test), and at
 *         the deadline of R+1 commits R (a quorum of witnesses) or halts.
 *   PROD  the application's producer: Poisson requests, one fragment each.
 *   CONS  the application's consumer: committed records, latency.
 *
 * A frame's arrival time is when the RX thread polled it, so a thread that
 * does not run when it should turns into a late frame, a missed deadline or a
 * late control frame - and, as in Synsus, a halt. That is the point of the
 * baseline: the rounds this can sustain are bounded by the host's scheduling
 * noise, not by the wire.
 *
 * --transport udp runs the same code over UDP sockets on 127.0.0.1 (all nodes
 * on one host): a test of the protocol logic before the NICs are cabled, at
 * round lengths the kernel's UDP path can keep (hundreds of us), nothing more.
 */
#define _GNU_SOURCE
#include "synsus_clock.h"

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

/* ---- the frame: fpga/rtl/synsus_packet.vh, byte for byte ---- */
#define FRAME_BYTES   1024          /* Synsus's frame = page since rev106 (was 2048 until 2026-10-13) */
#define HDR_BYTES     64
#define FRAG_BYTES    (FRAME_BYTES - HDR_BYTES)     /* 960 = 15 x 64-B commands */
#define ETHERTYPE     0x88B5
#define OFF_NODE      14
#define OFF_SOUND_SET 15    /* control frame: the sender's sound set (count_ack.md section 11) */
#define OFF_RUN       16
#define OFF_ROUND     20
#define OFF_LENGTH    28
#define OFF_KIND      30
#define OFF_FRAG_IDX  32
#define OFF_ACK       36    /* SW-Synsus: 16-bit counts (big endian), 36..51; Synsus's are 8-bit, 36..43 (64 a round
                             * at most). A round of SW-Synsus holds more: 1.4-ms rounds leave a 100-us payload
                             * window (~290 fragments), and 64 a round was Synsus's limit, not the host's */
#define ACK_BYTES     (2 * MAXN)
#define OFF_TX_TS     52    /* SW-Synsus only, in Synsus's reserved bytes: the sender's PHC ns at the post (control frames) */
#define KIND_CTRL     1
#define KIND_PAYLOAD  2
#define WIRE_EXTRA    24    /* FCS 4 + preamble 8 + IFG 12 */

#define MAXN    8           /* ack[] has 8 entries */
#define MAXF    4096        /* fragments a round (Synsus's is 64: SYNSUS_MAX_FRAGS); 1024 until 2026-10-14 capped rounds >= 500 us with 1-KiB frames */
#define TX_CHAIN 8          /* fragments posted in one ibv_post_send (TX, broadcast) */
typedef uint16_t cnt_t;     /* a count of fragments */
#define D       8           /* round slots kept (counts, witnesses, pages) */

/* The application's probe header, the first 64 B of a fragment's payload
 * (as synsus-bench's, but with 64-bit PHC times: software can write them). */
#define PROBE_MAGIC 0x535753594E504231ULL   /* "SWSYNPB1" */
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
	const char *synsus_dev, *phc;
	uint64_t round_ns, tx_start_ns, guard_ns, prop_ns, ctrl_prop_ns;
	int frags;
	double gbps;
	uint32_t run_id;
	uint64_t start_ns;
	double seconds, interval_ns, load_pct;
	int cpu[4];
	int ring_log2;
	int print_phc;
	const char *coord;      /* node: the coordinator's IP:PORT (recovery on); coordinator: --coord-port */
	int coord_port, coordinator;
	uint64_t margin_ns;     /* coordinator: E's margin past the furthest reply (synsusd's join_margin_us) */
} o = {
	.node = -1, .ibport = 1, .udp_base = 47000,
	.round_ns = 64000, .tx_start_ns = 500, .guard_ns = 200, .prop_ns = 6000, .ctrl_prop_ns = 5000,
	.frags = MAXF, .gbps = 100, .run_id = 1, .seconds = 10, .cpu = { -1, -1, -1, -1 }, .ring_log2 = 8,
	.coord_port = 47300, .margin_ns = 500000,
};

/* derived, as synsusd's derive_round does for the hardware */
static uint64_t t_frame, t_ctrl, pay_start, cutoff, deadline;
static int frags_cap;

static volatile sig_atomic_t stop_flag;

/* ---- memory: one registered region ----
 *   ring    proposal ring, 2^ring_log2 entries of FRAME_BYTES (payload at +64)
 *   hdrs    per entry and peer, the 64-B header that goes in front of it
 *   ctrl    per peer, a control frame (sent inline)
 *   pool    receive buffers, NB x FRAME_BYTES */
#define NB      65536       /* (N-1) x MAXF x the rounds a page is held (was 16384 with MAXF 1024) */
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
 * every control frame, as synsus_tx_engine latches synsus_core's. */
static uint8_t sound;

/* ---- records: RX -> CONS ---- */
struct record {
	uint64_t round, t5;
	uint32_t own_first;         /* the proposal-ring entry of our first fragment in the round */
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

/* ---- recovery: the dataplane's side (README "Recovery") ----
 * A halt no longer ends the process: the node fails stop (TX sends nothing,
 * RX drains and drops) and waits for a Start. halted_run is the run it halted
 * in: a node is live in a round iff the run in force there is not halted_run
 * (run ids are never reused within a point). The control thread (CTL) takes a
 * Start(run, E, members) only for the run it promised; TX and RX each switch
 * to it at the boundary into E, as synsus_core's activation does: round E-1 sends
 * no payload (it is never evaluated), E is the new run's first round, its
 * control frames carry no ack, the sound set restarts as the members. */
struct act { uint32_t run; uint8_t members; uint64_t E; };
static struct act pend;                                   /* CTL: the Start accepted last */
static uint64_t pend_seq __attribute__((aligned(64)));   /* CTL: bumped once pend is written */
static uint64_t tx_seq_seen, rx_seq_seen;                 /* the Start TX / RX have switched to */
static uint32_t halted_run;                               /* 0: never halted */
static uint32_t rx_run;                                   /* RX: the run in force */
static uint64_t rx_E;                                     /* RX: its first round */
/* RX: the halt record the recovery rule reads (our row about the halt round,
 * the set it was compared under), kept until the next halt */
static struct { uint64_t round, t, last_commit; cnt_t row[MAXN]; uint8_t used, reason; } hrec;
static uint64_t last_commit;                              /* RX: last round committed (0: none) */
static uint64_t ev_count __attribute__((aligned(64)));   /* halts + switches: CTL reports on a change */
/* committed vectors (RX) and own fragments per round (TX), for the decisions */
#define CH 4096
static struct { uint64_t round; uint8_t used; cnt_t cnt[MAXN]; } chist[CH];
static struct { uint64_t round; uint32_t first; uint16_t sent; uint8_t decided; } ohist[CH];
/* an outage: from the last commit before a halt to the first one after it (a stall before the halt counts) */
static struct { uint64_t halts, rejoins, switches, outage_ns, t_halt, t_commit, rejoin_pending, own_decided; } srec;
/* events, printed at the end (EVENT lines) */
#define EV_N 4096
static struct { uint64_t t, round; int kind, reason; uint8_t w; } evlog[EV_N];
static int nev;
static void ev_add(int kind, int reason, uint64_t round, uint64_t t, uint8_t w)
{
	if (nev < EV_N)
		evlog[nev++] = (typeof(evlog[0])){ t, round, kind, reason, w };
}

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

static inline uint64_t now_ns(void) { return synsus_clock_now(); }

/* ---- histograms: 10 ns bins to 20 ms. synsus-bench's 4 ms is not enough
 * here: SW-Synsus commits in ~3.3 ms at its shortest round (1.4 ms) and up to
 * ~12 ms when its ring fills, so every percentile above 4 ms read as the
 * max (2026-10-13). 8 MB a histogram. ---- */
#define HB_NS 10
#define HB_N  2000000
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
	/* Steer only our frames - our MAC and Synsus's ethertype - to this QP; the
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
static void fill_hdr(uint8_t *h, int peer, uint32_t run, uint64_t round, int kind, uint16_t len, uint16_t idx)
{
	memset(h, 0, HDR_BYTES);
	if (peer < 0)
		memset(h, 0xff, 6);         /* broadcast: the switch replicates it to every peer, as for Synsus */
	else
		memcpy(h, o.mac[peer], 6);
	memcpy(h + 6, o.mac[o.node], 6);
	be16w(h + 12, ETHERTYPE);
	h[OFF_NODE] = o.node;
	be32w(h + OFF_RUN, run);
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
	uint32_t run = o.run_id;        /* the run in force */
	uint64_t E = start_round;       /* its first round */
	(void)arg;
	pin(o.cpu[0]);
	for (uint64_t R = start_round; R <= stop_round && !stop_flag; R++) {
		uint64_t b = R * o.round_ns, t, late, ps;
		cnt_t ack[MAXN] = { 0 };
		int k, quiet = 0, live;

		while ((t = now_ns()) < b + o.tx_start_ns)
			tx_reap();
		late = t - (b + o.tx_start_ns);
		/* a Start for E: E-1 sends no payload, from E on its run is ours */
		ps = __atomic_load_n(&pend_seq, __ATOMIC_ACQUIRE);
		if (ps != tx_seq_seen) {
			if (R >= pend.E) {
				run = pend.run; E = R;
				__atomic_store_n(&tx_seq_seen, ps, __ATOMIC_RELEASE);
			} else if (R + 1 == pend.E)
				quiet = 1;
		}
		live = __atomic_load_n(&halted_run, __ATOMIC_ACQUIRE) != run;
		ohist[R % CH].round = R;
		ohist[R % CH].first = (uint32_t)ring_next;
		ohist[R % CH].sent = 0;
		ohist[R % CH].decided = 0;
		if (!live) {                    /* failed stop: nothing leaves us until a Start */
			self_sent[R % D] = 0;
			__atomic_store_n(&tx_closed, R, __ATOMIC_RELEASE);
			if (late > o.round_ns)
				R = t / o.round_ns - 1; /* stalled while down: skip to now */
			continue;
		}
		if (late > stx.tx_late_max) { stx.tx_late_max = late; stx.tx_late_max_at = t; }
		if (late > o.guard_ns) stx.tx_late_over_guard++;
		if (late > o.round_ns) {        /* a whole round lost: we are no longer in step */
			halted = 3; halt_round = R;
			__atomic_store_n(&halted_run, run, __ATOMIC_RELEASE);   /* RX records it */
			self_sent[R % D] = 0;
			__atomic_store_n(&tx_closed, R, __ATOMIC_RELEASE);
			R = t / o.round_ns - 1;
			continue;
		}
		/* the counts of R-1 are final once RX's clock has passed R's boundary */
		while (__atomic_load_n(&rx_round, __ATOMIC_ACQUIRE) < R && !stop_flag)
			;
		t = now_ns() - t;
		if (t > stx.tx_wait_rx_max) stx.tx_wait_rx_max = t;
		if (R > E) {
			for (k = 0; k < o.n; k++)
				ack[k] = k == o.node ? self_sent[(R - 1) % D] : pcount[(R - 1) % D][k];
		}
		self_sent[R % D] = 0;
		for (k = o.unicast ? 0 : -1; k < (o.unicast ? o.n : 0); k++) {
			uint8_t h[HDR_BYTES];
			if (k == o.node)
				continue;
			fill_hdr(h, k, run, R, KIND_CTRL, 0, 0);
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
		if (quiet) {    /* the round before an activation: never evaluated, so no payload */
			__atomic_store_n(&tx_closed, R, __ATOMIC_RELEASE);
			stx.tx_rounds++;
			continue;
		}

		/* the payload window: fragments START by the cutoff, one every
		 * (N-1) frame times: a receiver takes N-1 senders on one port */
		uint64_t t_free = b + pay_start, f = 0;
		while (!stop_flag) {
			t = now_ns();
			if ((t > t_free ? t : t_free) > b + cutoff || f >= (uint64_t)frags_cap)
				break;
			if (__atomic_load_n(&halted_run, __ATOMIC_ACQUIRE) == run)
				break;      /* RX halted us in this round: stop sending */
			tx_reap();
			if (ring_next == __atomic_load_n(&ring_head, __ATOMIC_ACQUIRE))
				continue;
			if (!o.unicast && !o.udp) {
				/* Broadcast: the fragments ready now, up to TX_CHAIN, as one
				 * chain of work requests - one ibv_post_send, one doorbell, the
				 * last one signalled (the send queue completes in order, so
				 * ring_done may jump to it). One post a fragment cost ~465 ns
				 * on the Xeon hosts with 1-KiB frames (the uncached doorbell
				 * write, as synsus-bench's), so TX sent ~213 of the 591 a round
				 * the window holds (2026-10-13). A chain is sent at line rate,
				 * so it may run at most TX_CHAIN periods ahead of the pacing
				 * ((N-1) frame times a fragment): unpaced, two senders' whole
				 * windows (~0.5 MB each at 90 %) met at a receiver's port, the
				 * switch dropped fragments, an ack disagreed and all three
				 * halted. The one-post-a-fragment path never needed this: the
				 * post itself was slower than the pacing. */
				struct ibv_sge sg[TX_CHAIN][2];
				struct ibv_send_wr wr[TX_CHAIN], *bad;
				uint64_t head = __atomic_load_n(&ring_head, __ATOMIC_ACQUIRE);
				const uint64_t ahead = (uint64_t)TX_CHAIN * (o.n - 1) * t_frame;
				int c = 0;

				if ((t > t_free ? t : t_free) > t + ahead)
					continue;           /* ahead of the pacing: wait */
				while (c < TX_CHAIN && ring_next + c != head && f + c < (uint64_t)frags_cap) {
					uint64_t start = t > t_free ? t : t_free;
					uint32_t e = (ring_next + c) & ring_mask;
					uint8_t *ent = ring + (size_t)e * FRAME_BYTES, *h = hdrs + (size_t)e * MAXN * HDR_BYTES;

					if (start > b + cutoff || start > t + ahead)
						break;
					((struct probe *)(ent + HDR_BYTES))->t3 = t;
					fill_hdr(h, -1, run, R, KIND_PAYLOAD, FRAG_BYTES, (uint16_t)(f + c));
					sg[c][0] = (struct ibv_sge){ (uintptr_t)h, HDR_BYTES, mr->lkey };
					sg[c][1] = (struct ibv_sge){ (uintptr_t)(ent + HDR_BYTES), FRAG_BYTES, mr->lkey };
					wr[c] = (struct ibv_send_wr){ .wr_id = ring_next + c, .sg_list = sg[c], .num_sge = 2,
								      .opcode = IBV_WR_SEND, .next = &wr[c + 1] };
					t_free = start + (uint64_t)(o.n - 1) * t_frame;
					c++;
				}
				if (!c)
					break;              /* the next start would be past the cutoff */
				wr[c - 1].next = NULL;
				wr[c - 1].send_flags = IBV_SEND_SIGNALED;
				if (ibv_post_send(qp, wr, &bad)) {
					perror("send (fragments)");
					halted = 2; halt_round = R; stop_flag = 1;
				}
				ring_next += c;
				f += c;
				stx.frags_sent += c;
				continue;
			}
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
				fill_hdr(h, k, run, R, KIND_PAYLOAD, FRAG_BYTES, (uint16_t)f);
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
		ohist[R % CH].sent = (uint16_t)f;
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
 * SW-Synsus for a reason Synsus does not have. TX still not done at the deadline is
 * a real miss. */
static uint8_t pend_ack[D][MAXN][ACK_BYTES], pend_mask[D];   /* the frame's ack bytes */
static uint32_t pages[D][MAXN][MAXF];
static uint8_t held[D];     /* the slot's pages are ours until its evaluation hands them on */

static void open_round(uint64_t r)
{
	/* a round never evaluated (a halt, the round before an activation): its
	 * pages go back before the slot is reused */
	if (held[r % D])
		for (int k = 0; k < o.n; k++)
			if (k != o.node)
				for (int f = 0; f < pcount[r % D][k]; f++)
					give_back(pages[r % D][k][f]);
	held[r % D] = 1;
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

/* RX fails stop: the halt record, and from now on nothing of this run is
 * judged or sent (TX checks halted_run). */
static void note_halt(int reason, uint64_t r, const cnt_t *row, uint8_t w, uint64_t t)
{
	hrec.round = r; hrec.t = t; hrec.reason = reason; hrec.used = sound;
	hrec.last_commit = last_commit;
	memcpy(hrec.row, row, sizeof hrec.row);
	halted = reason; halt_round = r; halt_witness = w;
	srec.halts++;
	if (!srec.rejoin_pending) srec.t_halt = srec.t_commit ? srec.t_commit : t;  /* an outage lasts from its first halt */
	srec.rejoin_pending = 1;
	ev_add(1, reason, r, t, w);
	__atomic_store_n(&halted_run, rx_run, __ATOMIC_RELEASE);
	__atomic_add_fetch(&ev_count, 1, __ATOMIC_RELEASE);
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
		cnt_t hr[MAXN] = { 0 };
		for (int k = 0; k < o.n; k++)
			hr[k] = k == o.node ? self_sent[r % D] : pcount[r % D][k];
		note_halt(1, r, hr, w, t);
		return;
	}
	uint8_t used = sound;      /* what was compared under: what is committed of whom */
	__atomic_store_n(&sound, w, __ATOMIC_RELAXED);
	srx.commits++;
	held[r % D] = 0;
	chist[r % CH].used = used;
	for (int k = 0; k < MAXN; k++)
		chist[r % CH].cnt[k] = k >= o.n || !(used >> k & 1) ? 0 : k == o.node ? self_sent[r % D] : pcount[r % D][k];
	chist[r % CH].round = r;
	__atomic_store_n(&last_commit, r, __ATOMIC_RELEASE);
	if (srec.rejoin_pending) {      /* the first commit since a halt: the node is back */
		srec.rejoin_pending = 0;
		srec.rejoins++;
		srec.outage_ns += t - srec.t_halt;
		ev_add(2, 0, r, t, w);
	}
	srec.t_commit = t;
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
	rec->own_first = ohist[r % CH].round == r ? ohist[r % CH].first : 0;
	for (int k = 0; k < o.n; k++) {
		rec->cnt[k] = !(used >> k & 1) ? 0 : k == o.node ? self_sent[r % D] : pcount[r % D][k];
		if (k != o.node)
			memcpy(rec->buf[k], pages[r % D][k], rec->cnt[k] * sizeof(uint32_t));
	}
	__atomic_store_n(&rec_head, rec_head + 1, __ATOMIC_RELEASE);
}

static void on_frame(uint32_t b, uint64_t t, uint64_t cur, int live)
{
	uint8_t *fr = pool + (size_t)b * FRAME_BYTES;
	int k = fr[OFF_NODE], kind = fr[OFF_KIND];
	uint64_t r = be64r(fr + OFF_ROUND);

	srx.frames++;
	if (!live) {                /* failed stop: drained, not judged */
		give_back(b);
		return;
	}
	if (be16r(fr + 12) != ETHERTYPE || be32r(fr + OFF_RUN) != rx_run || k >= o.n || k == o.node || !(sound & (1u << k))) {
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
	} else if (r > rx_E) {      /* the run's first control frames carry no ack */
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
	uint64_t end = stop_round * o.round_ns + deadline;    /* stop_round - 1 decided */
	(void)arg;
	rx_run = o.run_id; rx_E = start_round;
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
		while (opened < cur && opened < stop_round) {
			uint64_t r = opened + 1, ps = __atomic_load_n(&pend_seq, __ATOMIC_ACQUIRE);
			if (ps != rx_seq_seen && r >= pend.E) {
				/* the activation: what the old run still owes first (E-2,
				 * decided at E-1's deadline), then E is the new run's first
				 * round; E-1 is never evaluated */
				while (halted_run != rx_run && evaluated + 1 <= r - 2 && t >= (evaluated + 2) * o.round_ns + deadline)
					evaluate(++evaluated, t);
				rx_run = pend.run; rx_E = r;
				__atomic_store_n(&sound, pend.members, __ATOMIC_RELAXED);
				evaluated = r - 1;
				srec.switches++;
				ev_add(3, 0, r, t, pend.members);
				__atomic_store_n(&rx_seq_seen, ps, __ATOMIC_RELEASE);
				__atomic_add_fetch(&ev_count, 1, __ATOMIC_RELEASE);
			}
			open_round(++opened);
		}
		int live = __atomic_load_n(&halted_run, __ATOMIC_ACQUIRE) != rx_run;
		/* TX halted us (a lost round): the record is ours to write */
		if (!live && hrec.round < rx_E && halted == 3) {
			cnt_t hr[MAXN] = { 0 };
			uint64_t r = evaluated + 1;
			for (int k = 0; k < o.n; k++)
				hr[k] = k == o.node ? self_sent[r % D] : pcount[r % D][k];
			note_halt(3, r, hr, sound, t);
		}
		for (i = 0; i < n; i++)
			on_frame(bufs[i], t, cur, live);
		__atomic_store_n(&rx_round, opened, __ATOMIC_RELEASE);
		/* round r is decided at r+1's deadline */
		while (live && evaluated + 1 < stop_round && t >= (evaluated + 2) * o.round_ns + deadline && !stop_flag) {
			evaluate(++evaluated, t);
			live = __atomic_load_n(&halted_run, __ATOMIC_ACQUIRE) != rx_run;
		}
		if (t >= end)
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
		/* our own entries of the round: ring entries own_first.. (not a running
		 * count: entries sent in a round that was never committed are skipped) */
		for (uint32_t i = 0, own_seq = rec->own_first; i < rec->cnt[o.node]; i++, own_seq++) {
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

/* ---- recovery: the control plane (README "Recovery") ----
 *
 * synsusd's rule, cut to what an experiment needs. One coordinator process
 * (sw-synsus --coordinator, on the host that runs run.sh) instead of synsusd's
 * "lowest running node": it never fails, so its decisions live in its memory
 * and no node keeps a state file. Everything else is synsusd's:
 *
 *   - each node's CTL thread sends its status (running or halted, the run in
 *     force, the run it promised, its round, its last commit, its halt record)
 *     every STATUS_NS and at once after a halt or a switch;
 *   - some nodes running with a quorum, others halted: a live rejoin. Prepare
 *     (run' above every run seen; a node promises only a run above what it
 *     promised) to the running ones and the halted ones, then Start(run', E,
 *     members, decisions) once every member promised. E = the furthest round in
 *     the replies + the time since + the margin + 3 rounds. The running nodes
 *     keep committing until E-2, E-1 sends no payload, at E all are in run';
 *   - nobody running and a quorum halted: a restart, the same two phases, with
 *     the recovery rule (verify/README.md) for the rounds after the last one
 *     anybody committed;
 *   - the decisions tell a node, for each round it sent fragments in but did
 *     not commit, how many of them were committed (by a peer, or by the rule).
 *     The benchmark counts them (own_decided); nothing else in it has state.
 *
 * Left out (README): coordinator failure (synsusd's promises and decisions on
 * disk, the Paxos layer over run ids), FetchRounds of committed pages, the
 * watchdog (a host that dies with its NIC running cannot happen here: the NIC
 * is driven by the process), PTP readiness checks. A node a Start missed stays
 * in its old run, finds no witnesses and halts: the next attempt brings it
 * back, as in Synsus. */
#include <netdb.h>
#define CTL_MAGIC 0x53575243u   /* "SWRC" */
enum { M_STATUS = 1, M_PREPARE, M_PROMISE, M_START, M_STARTED, M_DONE };
#define NOPEN 8
#define NQ 16
#define STATUS_NS 1000000ULL
struct own_round { uint64_t round; uint32_t first; uint16_t sent, cnt; };
struct status {
	uint32_t node, run, promised, halted;
	uint64_t cur, last_commit, halts, switches;
	uint64_t h_round, h_last_commit;            /* the halt record */
	cnt_t h_row[MAXN]; uint8_t h_used, h_reason, sound, pad;
	uint32_t nopen; struct own_round open[NOPEN];   /* own fragments in rounds after our last commit */
};
struct hist_ent { uint64_t round; uint32_t have, used; cnt_t cnt[MAXN]; };
struct msg {
	uint32_t magic, type, run, ok;
	uint64_t E; uint32_t members, n;
	struct status st;
	uint64_t q[NQ];                 /* PREPARE: rounds whose committed vector is asked for */
	struct hist_ent h[NQ];          /* PROMISE: the answers */
	struct own_round dec[NOPEN];    /* START: this node's decisions (round, committed count) */
};
static int csock = -1;
static struct sockaddr_in coord_sa;
static uint32_t promised;

static uint64_t mono_ns(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000000000ULL + t.tv_nsec; }

static int udp_sock(int port, int timeout_us)
{
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_ANY), .sin_port = htons(port) };
	struct timeval tv = { 0, timeout_us };
	int s = socket(AF_INET, SOCK_DGRAM, 0);
	if (s < 0 || bind(s, (void *)&a, sizeof a)) die("control socket");
	setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
	return s;
}

static void fill_status(struct status *s)
{
	uint64_t lc = __atomic_load_n(&last_commit, __ATOMIC_ACQUIRE), cur = __atomic_load_n(&rx_round, __ATOMIC_ACQUIRE);
	memset(s, 0, sizeof *s);
	s->node = o.node; s->run = rx_run; s->promised = promised;
	s->halted = __atomic_load_n(&halted_run, __ATOMIC_ACQUIRE) == rx_run;
	s->cur = cur; s->last_commit = lc; s->halts = srec.halts; s->switches = srec.switches;
	s->h_round = hrec.round; s->h_last_commit = hrec.last_commit; s->h_used = hrec.used; s->h_reason = hrec.reason;
	memcpy(s->h_row, hrec.row, sizeof s->h_row);
	s->sound = sound;
	if (s->halted)      /* what we sent and never committed: the decisions are about these */
		for (uint64_t r = lc + 1; r <= cur && r < lc + CH && s->nopen < NOPEN; r++)
			if (ohist[r % CH].round == r && ohist[r % CH].sent && !ohist[r % CH].decided)
				s->open[s->nopen++] = (struct own_round){ r, ohist[r % CH].first, ohist[r % CH].sent, 0 };
}

static void *ctl_thread(void *arg)
{
	struct msg m, r;
	struct sockaddr_in from;
	uint64_t last_send = 0, seen = 0;
	(void)arg;
	promised = o.run_id;
	while (!stop_flag) {
		socklen_t fl = sizeof from;
		/* non-blocking, then a 100-us sleep: SO_RCVTIMEO rounds to the tick
		 * (4 ms), which sent a status every ~8 ms instead of every 1 ms, and
		 * the coordinator, which needs a quorum of fresh statuses at once,
		 * missed halts for seconds (2026-11-28) */
		ssize_t n = recvfrom(csock, &m, sizeof m, MSG_DONTWAIT, (void *)&from, &fl);
		if (n < 0) {
			struct timespec ts = { 0, 100000 };
			clock_nanosleep(CLOCK_MONOTONIC, 0, &ts, NULL);
		}
		if (n == sizeof m && m.magic == CTL_MAGIC && m.type == M_PREPARE) {
			memset(&r, 0, sizeof r);
			r.magic = CTL_MAGIC; r.type = M_PROMISE; r.run = m.run;
			r.ok = m.run > promised && m.run > rx_run;
			if (r.ok)
				promised = m.run;      /* in memory only: see the comment above */
			fill_status(&r.st);
			for (uint32_t i = 0; i < m.n && i < NQ; i++) {
				uint64_t q = m.q[i];
				r.h[i].round = q;
				r.h[i].have = q && chist[q % CH].round == q && q <= r.st.last_commit;
				if (r.h[i].have) { r.h[i].used = chist[q % CH].used; memcpy(r.h[i].cnt, chist[q % CH].cnt, sizeof r.h[i].cnt); }
			}
			r.n = m.n;
			sendto(csock, &r, sizeof r, 0, (void *)&from, sizeof from);
		} else if (n == sizeof m && m.magic == CTL_MAGIC && m.type == M_START) {
			uint64_t ps = __atomic_load_n(&pend_seq, __ATOMIC_ACQUIRE);
			memset(&r, 0, sizeof r);
			r.magic = CTL_MAGIC; r.type = M_STARTED; r.run = m.run;
			/* only the run we promised last, only while the D rounds before E
			 * are still ahead, only once the last Start is in force */
			r.ok = m.run == promised && m.E >= __atomic_load_n(&rx_round, __ATOMIC_ACQUIRE) + 3 &&
			       __atomic_load_n(&tx_seq_seen, __ATOMIC_ACQUIRE) == ps && __atomic_load_n(&rx_seq_seen, __ATOMIC_ACQUIRE) == ps;
			if (r.ok) {
				for (uint32_t i = 0; i < m.n && i < NOPEN; i++) {
					uint64_t q = m.dec[i].round;
					if (ohist[q % CH].round == q && !ohist[q % CH].decided) {
						ohist[q % CH].decided = 1;
						srec.own_decided += m.dec[i].cnt < ohist[q % CH].sent ? m.dec[i].cnt : ohist[q % CH].sent;
					}
				}
				pend.run = m.run; pend.E = m.E; pend.members = (uint8_t)m.members;
				__atomic_store_n(&pend_seq, ps + 1, __ATOMIC_RELEASE);
			}
			fill_status(&r.st);
			sendto(csock, &r, sizeof r, 0, (void *)&from, sizeof from);
		}
		uint64_t now = mono_ns(), ev = __atomic_load_n(&ev_count, __ATOMIC_ACQUIRE);
		if (ev != seen || now - last_send > STATUS_NS) {
			memset(&r, 0, sizeof r);
			r.magic = CTL_MAGIC; r.type = M_STATUS;
			fill_status(&r.st);
			sendto(csock, &r, sizeof r, 0, (void *)&coord_sa, sizeof coord_sa);
			seen = ev; last_send = now;
		}
	}
	memset(&r, 0, sizeof r);
	r.magic = CTL_MAGIC; r.type = M_DONE;
	fill_status(&r.st);
	for (int i = 0; i < 3; i++)
		sendto(csock, &r, sizeof r, 0, (void *)&coord_sa, sizeof coord_sa);
	return NULL;
}

static void ctl_open(void)
{
	char host[256];
	const char *c = strrchr(o.coord, ':');
	struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_DGRAM }, *ai;
	if (!c) { fprintf(stderr, "--coord HOST:PORT\n"); exit(1); }
	snprintf(host, sizeof host, "%.*s", (int)(c - o.coord), o.coord);
	if (getaddrinfo(host, c + 1, &hints, &ai)) { fprintf(stderr, "coordinator %s: cannot resolve\n", o.coord); exit(1); }
	coord_sa = *(struct sockaddr_in *)ai->ai_addr;
	freeaddrinfo(ai);
	csock = udp_sock(0, 100);
}

/* ---- the coordinator ---- */
static struct status cst[MAXN];
static uint64_t cst_t[MAXN];
static struct sockaddr_in caddr[MAXN];
static int cknown[MAXN], cdone[MAXN];
static uint64_t cnstat[MAXN], cgap[MAXN];      /* statuses heard, the longest silence (ns) */
static uint32_t chighest;
static int cs;
static uint64_t c_t0;

static void c_note(const struct msg *m, const struct sockaddr_in *from)
{
	uint32_t k = m->st.node;
	if (k >= (uint32_t)o.n)
		return;
	uint64_t now = mono_ns();
	if (cknown[k] && now - cst_t[k] > cgap[k]) cgap[k] = now - cst_t[k];
	if (cknown[k] && m->st.halted && !cst[k].halted)
		printf("%10.3f ms  node %u halted (round %" PRIu64 ", last commit %" PRIu64 ")\n", (now - c_t0) / 1e6, k, m->st.h_round, m->st.last_commit);
	cst[k] = m->st; cst_t[k] = now; caddr[k] = *from; cknown[k] = 1; cnstat[k]++;
	if (m->type == M_DONE) cdone[k] = 1;
	if (m->st.run > chighest) chighest = m->st.run;
	if (m->st.promised > chighest) chighest = m->st.promised;
}

/* send m to every member, collect their replies of type `want` (status updates
 * meanwhile), at most `wait_ns`; returns the members that answered with ok */
static uint32_t c_round(struct msg *m, uint32_t members, int want, struct msg *rep, uint64_t wait_ns, struct msg *per)
{
	uint32_t got = 0, ok = 0;
	uint64_t until = mono_ns() + wait_ns;
	for (int k = 0; k < o.n; k++)
		if (members >> k & 1) {
			struct msg *x = per ? &per[k] : m;
			sendto(cs, x, sizeof *x, 0, (void *)&caddr[k], sizeof caddr[k]);
		}
	while (got != members && mono_ns() < until) {
		struct msg r; struct sockaddr_in from; socklen_t fl = sizeof from;
		if (recvfrom(cs, &r, sizeof r, 0, (void *)&from, &fl) != sizeof r || r.magic != CTL_MAGIC)
			continue;
		c_note(&r, &from);
		if ((int)r.type == want && r.run == m->run && r.st.node < (uint32_t)o.n && (members >> r.st.node & 1)) {
			got |= 1u << r.st.node;
			if (r.ok) ok |= 1u << r.st.node;
			rep[r.st.node] = r;
		}
	}
	return ok;
}

static double c_ms(void) { return (mono_ns() - c_t0) / 1e6; }

static int coord_main(void)
{
	uint64_t busy_until = 0, end = mono_ns() + (uint64_t)((o.seconds + 6) * 1e9);
	int attempts = 0, rejoins = 0, restarts = 0, aborts = 0, failed = 0;
	struct msg rep[MAXN], per[MAXN];

	cs = udp_sock(o.coord_port, 50);
	c_t0 = mono_ns();
	chighest = o.run_id;
	printf("coordinator: %d nodes, round %" PRIu64 " ns, margin %" PRIu64 " ns, port %d, first run 0x%08x\n",
	       o.n, o.round_ns, o.margin_ns, o.coord_port, o.run_id);
	fflush(stdout);
	while (mono_ns() < end) {
		struct msg r; struct sockaddr_in from; socklen_t fl = sizeof from;
		int ndone = 0;
		if (recvfrom(cs, &r, sizeof r, 0, (void *)&from, &fl) == sizeof r && r.magic == CTL_MAGIC)
			c_note(&r, &from);
		for (int k = 0; k < o.n; k++) ndone += cdone[k];
		if (ndone == o.n)
			break;
		uint64_t now = mono_ns();
		if (now < busy_until || failed)
			continue;
		uint32_t live = 0, down = 0, unsure = 0;
		uint64_t cur = 0;
		for (int k = 0; k < o.n; k++) {
			if (!cknown[k] || cdone[k] || now - cst_t[k] > 20 * STATUS_NS)
				continue;       /* unreachable */
			if (now - cst_t[k] > 5 * STATUS_NS) { unsure |= 1u << k; continue; }   /* late, not yet gone */
			if (cst[k].halted) down |= 1u << k; else live |= 1u << k;
			if (cst[k].cur > cur) cur = cst[k].cur;
		}
		if (!down || cur + 20 >= stop_round)
			continue;
		int restart;
		uint32_t members;
		if (__builtin_popcount(live) >= o.quorum) { restart = 0; members = live | down; }
		/* a restart reads every reachable node's halt record: it waits until
		 * each node is halted or has been silent long enough to be gone */
		else if (!live && !unsure && __builtin_popcount(down) >= o.quorum) { restart = 1; members = down; }
		else continue;          /* a minority still running halts by itself within a round */

		/* phase 1: Prepare */
		struct msg m;
		memset(&m, 0, sizeof m);
		m.magic = CTL_MAGIC; m.type = M_PREPARE; m.run = ++chighest; m.members = members;
		for (int k = 0; k < o.n; k++)
			if (down >> k & 1)
				for (uint32_t i = 0; i < cst[k].nopen && m.n < NQ; i++) {
					uint32_t j;
					for (j = 0; j < m.n && m.q[j] != cst[k].open[i].round; j++) ;
					if (j == m.n) m.q[m.n++] = cst[k].open[i].round;
				}
		attempts++;
		uint64_t t_prep = mono_ns();
		uint32_t ok = c_round(&m, members, M_PROMISE, rep, 3000000, NULL);
		if (ok != members) {
			printf("%10.3f ms  %s run 0x%08x members 0x%02x: Prepare promised 0x%02x, abort\n", c_ms(), restart ? "restart" : "rejoin ",
			       m.run, members, ok);
			aborts++; busy_until = mono_ns() + STATUS_NS; continue;
		}
		uint64_t t_rep = mono_ns(), furthest = 0;
		int still = 0;
		for (int k = 0; k < o.n; k++)
			if (members >> k & 1) {
				if (rep[k].st.cur > furthest) furthest = rep[k].st.cur;
				still += !rep[k].st.halted;
			}
		/* judged from the replies, not from the statuses before them: nodes
		 * that looked live may have halted meanwhile */
		if (!restart && still < o.quorum) {
			if (still) { printf("%10.3f ms  run 0x%08x: %d of the members still run, wait\n", c_ms(), m.run, still); aborts++; busy_until = mono_ns() + STATUS_NS; continue; }
			int alln = 1;
			for (int k = 0; k < o.n; k++) if (!(members >> k & 1) && cknown[k] && !cdone[k] && mono_ns() - cst_t[k] <= 20 * STATUS_NS) alln = 0;
			/* everybody is down: start over as a restart, whose Prepare asks
			 * about every member's open rounds (this one asked only about
			 * the nodes that were halted before it) */
			(void)alln;
			printf("%10.3f ms  run 0x%08x: every member is down, a restart instead\n", c_ms(), m.run);
			aborts++; busy_until = mono_ns() + STATUS_NS; continue;
		}

		/* the verdict per asked round, oldest first: 1. somebody reachable
		 * committed it: its vector; 2. (restart only) the rule over the halt
		 * rows about it: candidates are rows, masked by their set, for which
		 * some unreachable X in that set has the largest count of X among the
		 * rows; none: nobody committed it, nor anything after it; one: adopt;
		 * two or more: stay down. A live rejoin decides only what the running
		 * nodes committed (the rest stays unsettled in the bench). */
		int ambiguous = 0, ended = 0, have[NQ] = { 0 };
		cnt_t verdict[NQ][MAXN];
		memset(verdict, 0, sizeof verdict);
		for (uint32_t a = 0; a + 1 < m.n; a++)          /* m.q ascending */
			for (uint32_t b = a + 1; b < m.n; b++)
				if (m.q[b] < m.q[a]) { uint64_t x = m.q[a]; m.q[a] = m.q[b]; m.q[b] = x; }
		/* the replies' h[] follow the order the Prepare carried: re-ask is not
		 * needed, the sort only reorders m.q, so look the round up by value */
		for (uint32_t qi = 0; qi < m.n; qi++) {
			uint64_t q = m.q[qi];
			for (int i2 = 0; i2 < o.n && !have[qi]; i2++)
				if (members >> i2 & 1)
					for (uint32_t j2 = 0; j2 < NQ; j2++)
						if (rep[i2].h[j2].have && rep[i2].h[j2].round == q) {
							memcpy(verdict[qi], rep[i2].h[j2].cnt, sizeof verdict[qi]); have[qi] = 1; break;
						}
			if (have[qi] || !restart)
				continue;
			int ncand = 0;
			for (int i2 = 0; i2 < o.n && !ended; i2++) {
				const struct status *w = &rep[i2].st;
				int cand = 0;
				if (!(members >> i2 & 1) || w->h_round != q) continue;
				for (int X = 0; X < o.n; X++) {
					cnt_t mx = 0;
					if ((members >> X & 1) || !(w->h_used >> X & 1)) continue;
					for (int i3 = 0; i3 < o.n; i3++)
						if (members >> i3 & 1 && rep[i3].st.h_round == q && rep[i3].st.h_row[X] > mx) mx = rep[i3].st.h_row[X];
					if (w->h_row[X] == mx) cand = 1;
				}
				if (!cand) continue;
				cnt_t mv[MAXN] = { 0 };
				for (int X = 0; X < o.n; X++) mv[X] = w->h_used >> X & 1 ? w->h_row[X] : 0;
				if (ncand && memcmp(mv, verdict[qi], sizeof mv)) ambiguous = 1;
				memcpy(verdict[qi], mv, sizeof mv);
				ncand++;
			}
			if (ncand) have[qi] = 1;
			else ended = 1;         /* zero vector: nothing of q or later committed */
			if (ended) memset(verdict[qi], 0, sizeof verdict[qi]), have[qi] = 1;
		}
		for (int k = 0; k < o.n; k++) {
			memset(&per[k], 0, sizeof per[k]);
			if (!(members >> k & 1)) continue;
			const struct status *s = &rep[k].st;
			for (uint32_t i = 0; i < s->nopen; i++)
				for (uint32_t qi = 0; qi < m.n; qi++)
					if (m.q[qi] == s->open[i].round && have[qi])
						per[k].dec[per[k].n++] = (struct own_round){ m.q[qi], s->open[i].first, s->open[i].sent, verdict[qi][k] };
		}
		if (ambiguous) {
			printf("%10.3f ms  restart run 0x%08x: the rule finds two candidates, stay down\n", c_ms(), m.run);
			failed = 1; continue;
		}
		/* phase 2: Start(run', E, decisions) */
		uint64_t E = furthest + (mono_ns() - t_rep) / o.round_ns + 1 + (o.margin_ns + o.round_ns - 1) / o.round_ns + 3;
		for (int k = 0; k < o.n; k++) {
			per[k].magic = CTL_MAGIC; per[k].type = M_START; per[k].run = m.run; per[k].E = E; per[k].members = members;
		}
		m.type = M_START;
		ok = c_round(&m, members, M_STARTED, rep, 3000000, per);
		printf("%10.3f ms  %s run 0x%08x members 0x%02x E %" PRIu64 " (+%" PRIu64 " rounds): started 0x%02x, Prepare %.0f us",
		       c_ms(), restart ? "restart" : "rejoin ", m.run, members, E, E - furthest, ok, (t_rep - t_prep) / 1e3);
		for (int k = 0; k < o.n; k++)
			for (uint32_t i = 0; i < per[k].n; i++)
				printf(" d%d:%" PRIu64 "=%u/%u", k, per[k].dec[i].round, per[k].dec[i].cnt, per[k].dec[i].sent);
		printf("\n");
		fflush(stdout);
		if (ok == members) { if (restart) restarts++; else rejoins++; }
		else aborts++;
		/* wait for E and two rounds after it before judging again */
		busy_until = mono_ns() + (E + 2 - furthest) * o.round_ns;
	}
	for (int k = 0; k < o.n; k++)
		printf("node %d: %" PRIu64 " statuses, longest silence %.3f ms\n", k, cnstat[k], cgap[k] / 1e6);
	printf("COORD attempts=%d rejoins=%d restarts=%d aborts=%d failed=%d\n", attempts, rejoins, restarts, aborts, failed);
	if (failed) printf("FAILED\n");
	return failed ? 2 : 0;
}

/* ---- setup ---- */

/* All memory on the NIC's NUMA node and out of automatic NUMA balancing, as
 * synsus-bench does (bench/synsus_bench.c bind_memory_to_nic_node: the balancer's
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
	/* As synsusd's derive_round: the control frame at tx_start, its N-1 copies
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
		"          (--synsus-dev /dev/synsusN | --phc /dev/ptpN) --start-ns PHC_NS\n"
		"          [--round-ns T] [--tx-start-ns S] [--guard-ns G] [--prop-ns P] [--ctrl-prop-ns C] [--frags F]\n"
		"          [--run-id X] [--seconds S] [--load-pct L | --interval-ns I] [--cores tx,rx,prod,cons] [--ring-log2 L]\n"
		"       %s (--synsus-dev ... | --phc ...) --print-phc     the PHC's time now, ns (to pick --start-ns)\n", p, p);
	exit(1);
}

static void on_signal(int s) { (void)s; stop_flag = 1; }

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "node", 1, 0, 'n' }, { "macs", 1, 0, 'm' }, { "ibdev", 1, 0, 'd' }, { "ibport", 1, 0, 'p' },
		{ "udp", 1, 0, 'u' }, { "udp-base", 1, 0, 'U' }, { "synsus-dev", 1, 0, 's' }, { "phc", 1, 0, 'P' },
		{ "round-ns", 1, 0, 'T' }, { "tx-start-ns", 1, 0, 'S' }, { "guard-ns", 1, 0, 'g' }, { "prop-ns", 1, 0, 'r' },
		{ "ctrl-prop-ns", 1, 0, 'c' }, { "frags", 1, 0, 'f' }, { "run-id", 1, 0, 'R' }, { "start-ns", 1, 0, 'a' },
		{ "seconds", 1, 0, 't' }, { "interval-ns", 1, 0, 'i' }, { "cores", 1, 0, 'C' }, { "ring-log2", 1, 0, 'L' },
		{ "print-phc", 0, 0, 'Q' }, { "gbps", 1, 0, 'G' }, { "load-pct", 1, 0, 'l' }, { "unicast", 0, 0, 'Y' },
		{ "coord", 1, 0, 'K' }, { "coordinator", 1, 0, 'k' }, { "coord-port", 1, 0, 'O' }, { "margin-us", 1, 0, 'M' }, { 0 } };
	pthread_t th[4], clk, ctl;
	int c, i;

	while ((c = getopt_long(argc, argv, "", lo, NULL)) != -1) {
		switch (c) {
		case 'n': o.node = atoi(optarg); break;
		case 'm': o.n = parse_macs(optarg); break;
		case 'd': o.ibdev = optarg; break;
		case 'p': o.ibport = atoi(optarg); break;
		case 'u': o.udp = 1; o.unicast = 1; o.n = atoi(optarg); break;
		case 'U': o.udp_base = atoi(optarg); break;
		case 's': o.synsus_dev = optarg; break;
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
		case 'K': o.coord = optarg; break;
		case 'k': o.coordinator = 1; o.n = atoi(optarg); break;
		case 'O': o.coord_port = atoi(optarg); break;
		case 'M': o.margin_ns = (uint64_t)(atof(optarg) * 1000); break;
		default: usage(argv[0]);
		}
	}
	if (o.coordinator) {    /* --coordinator N: no NIC, no clock: rounds come from the nodes' replies */
		if (!o.start_ns || o.n < 2 || o.n > MAXN) usage(argv[0]);
		o.node = 0;
		derive();
		start_round = (o.start_ns + o.round_ns - 1) / o.round_ns;
		stop_round = start_round + (uint64_t)ceil((o.seconds * 1e9 + 100e6) / o.round_ns);
		return coord_main();
	}
	if (o.synsus_dev) synsus_clock_open_for_synsus(o.synsus_dev);
	else if (o.phc) synsus_clock_open(o.phc);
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

	printf("SW-Synsus node %d of %d, %s, round %" PRIu64 " ns: frame %" PRIu64 " ns, tx_start %" PRIu64 ", deadline %" PRIu64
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
	 * cores, as synsus-bench does: on all cores the clock thread could land on a
	 * spinner's core and be preempted there inside its seqlock write, and
	 * every thread reading the clock spun until it got the core back, all at
	 * once for 0.7-3 ms (found by selfint, 2026-10-09). */
	{
		cpu_set_t rest;
		sched_getaffinity(0, sizeof rest, &rest);
		for (i = 0; i < 4; i++) if (o.cpu[i] >= 0) CPU_CLR(o.cpu[i], &rest);
		sched_setaffinity(0, sizeof rest, &rest);
	}
	pthread_create(&clk, NULL, synsus_clock_thread, (void *)&stop_flag);
	pthread_create(&th[1], NULL, rx_thread, NULL);
	pthread_create(&th[3], NULL, cons_thread, NULL);
	pthread_create(&th[0], NULL, tx_thread, NULL);
	pthread_create(&th[2], NULL, prod_thread, NULL);
	if (o.coord) {
		ctl_open();
		pthread_create(&ctl, NULL, ctl_thread, NULL);   /* unpinned, off the four cores */
	}
	pthread_join(th[1], NULL);      /* RX ends the run: the last round decided, or a halt */
	stop_flag = 1;
	pthread_join(th[0], NULL);
	pthread_join(th[2], NULL);
	pthread_join(th[3], NULL);
	pthread_join(clk, NULL);
	if (o.coord)
		pthread_join(ctl, NULL);

	for (i = 0; i < nev; i++)
		printf("EVENT %s round +%" PRIu64 " at %+.3f ms reason %d set 0x%02x\n",
		       evlog[i].kind == 1 ? "halt  " : evlog[i].kind == 2 ? "back  " : "switch", evlog[i].round - start_round,
		       ((double)evlog[i].t - start_round * o.round_ns) / 1e6, evlog[i].reason, evlog[i].w);
	if (halted)
		printf("HALTED: %" PRIu64 " times, back %" PRIu64 " times, out %.3f ms; last: reason %d (%s) round %" PRIu64
		       " (%" PRIu64 " rounds after the start) witness 0x%02x%s\n", srec.halts, srec.rejoins, srec.outage_ns / 1e6,
		       halted, halted == 1 ? "no quorum" : halted == 2 ? "transport error" : "TX lost a round",
		       halt_round, halt_round - start_round, halt_witness, srec.rejoin_pending ? ", still down at the end" : "");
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
		printf("SUMMARY node=%d mode=swsynsus arrivals=poisson interval_ns=%.0f seconds=%.3f proposed=%" PRIu64 " rejected=%" PRIu64
		       " committed=%" PRIu64 " offered_rps=%.1f committed_rps=%.1f records=%" PRIu64 " lost=%" PRIu64
		       " own_unmatched=0 own_synced=1 torn=0 seen_late=%" PRIu64 " sched_late=%" PRIu64 " sched_stalls=0"
		       " sched_lag_max_us=%.1f sched_lag_max_at_s=0 peers=%" PRIu64
		       " lat_min=%.2f lat_p50=%.2f lat_p90=%.2f lat_p99=%.2f lat_p999=%.2f lat_max=%.2f lat_mean=%.2f"
		       " halted=%d halt_round_rel=%" PRIu64 " round_ns=%" PRIu64 " frags_cap=%d tx_late_max_us=%.2f rx_gap_max_us=%.2f"
		       " ctrl_late=%" PRIu64 " pay_late=%" PRIu64 " ack_disagree=%" PRIu64 " hop_max_us=%.2f ctrl_hop_max_us=%.2f tx_gap_max_us=%.2f"
		       " halts=%" PRIu64 " rejoins=%" PRIu64 " outage_ms=%.3f down_at_end=%" PRIu64 " switches=%" PRIu64 " own_decided=%" PRIu64 " own_uncommitted=%" PRId64 "\n",
		       o.node, o.interval_ns, sec, spr.proposed, spr.rejected, scs.committed, spr.proposed / sec, scs.committed / sec,
		       scs.records, srx.lost_records, scs.seen_late, spr.sched_late, spr.sched_lag_max / 1e3, scs.peer_reqs,
		       h->n ? h->min / 1e3 : 0, hpct(h, .5), hpct(h, .9), hpct(h, .99), hpct(h, .999), h->max / 1e3,
		       h->n ? h->sum / 1e3 / h->n : 0, halted, halted ? halt_round - start_round : 0, o.round_ns, frags_cap,
		       stx.tx_late_max / 1e3, srx.rx_gap_max / 1e3, srx.ctrl_late, srx.pay_late, srx.ack_disagree,
		       H[H_HOP]->max / 1e3, srx.ctrl_hop_max / 1e3, stx.tx_gap_max / 1e3,
		       srec.halts, srec.rejoins, (srec.outage_ns + (srec.rejoin_pending ? stop_round * o.round_ns - srec.t_halt : 0)) / 1e6,
		       srec.rejoin_pending, srec.switches, srec.own_decided,
		       (int64_t)(stx.frags_sent - scs.committed - srec.own_decided));
		/* the whole own-commit histogram, synsus-bench's --hist format, each line
		 * prefixed "HIST " (run.sh cuts them into <host>_<load>.hist): the
		 * process runs as root on hosts whose ~/Synsus is NFS (root squash), so
		 * it cannot write the file itself */
		printf("HIST # latency histogram, ns: bin_lo count (bins of %d ns)\n", HB_NS);
		for (i = 0; i < HB_N; i++)
			if (h->b[i])
				printf("HIST %d %u\n", i * HB_NS, h->b[i]);
		printf("HIST # over %" PRIu64 " max %" PRIu64 " n %" PRIu64 " below 0\n", h->over, h->max, h->n);
	}
	return halted ? 2 : 0;
}
