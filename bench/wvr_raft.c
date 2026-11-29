/* wvr-raft - Waverunner's control plane (NSDI'23, section 5) and an application that measures it.
 *
 *   wvr-raft --node I --count N --macs M0,M1,.. --ips IP0,IP1,.. --netns NS [--dev /dev/wvr0]
 *            [--op BYTES] [--batch B --batch-timeout-ns T] [--interval-ns I] [--seconds S]
 *            [--start-in-ms D | --start-phc NS] [--election-ms E] [--heartbeat-ms H]
 *            [--halt-at S [--resume-at S] [--halt-if leader|follower]] [--leave-at S [--rejoin-at S]]
 *            [--solo] [--prefer-leader N] [--cores P,C,R[,X]] [--out PREFIX] [--state-dir DIR]
 *            [--retx-kb K]
 *
 * One process per replica. The hardware (fpga/rtl, rev 4) runs Raft's common case; this program is
 * the software the paper puts around it, a plain Raft (Ongaro and Ousterhout's, as the paper's
 * "vanilla Raft software implementation") with the paper's additions for the hardware, and nothing
 * else (no optimisation of ours, the author's rule for the baselines):
 *
 *   5.1 leader election in software. Every replica keeps a randomised election timer ([E, 2E]). A
 *       follower whose hardware is enabled restarts it whenever an ENTRY arrives in its host log;
 *       an idle hardware leader keeps them quiet by sending empty requests through the hardware
 *       every H ("a timed loop in the leader's software sends empty requests to the hardware").
 *       A candidate first disables its hardware and waits for it to drain, then increments its
 *       term and sends RequestVote; a replica that receives a higher term disables its hardware
 *       and grants the vote if the candidate's log is at least as up to date as its own.
 *   5.2 log synchronisation in software. A new leader appends a no-op entry in its term and
 *       replicates with AppendEntries; a follower that does not match replies false and the leader
 *       walks back (the follower's last index as the hint). A follower behind the leader's oldest
 *       retained entry gets an InstallSnapshot (the application keeps no state, so a snapshot is
 *       the index and term it covers).
 *   5.3 enabling the hardware. Once the no-op is committed and every reachable follower's log
 *       equals the leader's (reachable: replied within the last E), the leader stops appending,
 *       increments its term and sends RequestVoteFPGA (a RequestVote with the fpga flag) to them; a
 *       follower whose log equals the candidate's grants it, loads its registers (term, lastLogIndex,
 *       lastLogTerm, the leader's id) and enables its hardware; the leader enables its own after a
 *       majority (itself included). A replica that later sees a higher term, or a hardware leader
 *       that finds an AppendEntryReject or a HALT in its log, disables the hardware and starts over
 *       (the paper's "unified approach").
 *       A replica left out of a RequestVoteFPGA (its log was not equal, or it answered late) has its
 *       hardware off, so the leader's hardware APPENDs reach its kernel; the software watches for them
 *       (a raw socket on p1, UDP port 5555 only) and answers one with an APPEND_REJECT in the hardware's
 *       frame format, at most one a millisecond: "Whenever a replica sees a higher term in AppendEntry
 *       than its currentTerm, or if it cannot find an entry at prevLogIndex in its log, it will disable
 *       hardware acceleration (if it is enabled) and reply with AppendEntryReject" (5.3); the leader's
 *       software then starts over and brings it in. (Without this the replica heard nothing, timed out
 *       and disrupted the cluster with a higher term, seconds later with a 1-s election timeout.)
 *   View change (6.4, Figure 9): Raft's single-server membership change (Ongaro's thesis, 4.1) in the
 *       paper's way: the leader disables the hardware and starts an election into a new term, changes the
 *       configuration in software, and enables the hardware again. A configuration is a log entry (tag node
 *       NOOP_CONFIG, the member mask in its low byte) that every replica follows from the moment it is in
 *       its log; quorums, votes, commits, replication and the "reachable followers synchronised" test count
 *       members only. --leave-at S: the leader removes its lowest-id follower (appends the configuration
 *       without it once the term's no-op is committed, and keeps sending it entries until it holds that
 *       configuration; the removed replica then stops: no elections, its client off); --rejoin-at S: the
 *       leader takes it back as a learner, brings its log up to the term's no-op, then appends the
 *       configuration with it. The hardware numbers the members 0..M-1 (NODE id / count / leader / quorum,
 *       PEER_MAC[k]), rewritten on every enable.
 *   While the hardware is off the system is a software Raft: requests are appended and replicated by
 *   the leader's software, and a follower's software forwards its host's requests to the leader.
 *
 * Software Raft messages go over TCP, port 5556, between the replicas' p1 addresses (the card's data
 * port; the hardware passes everything that is not its own UDP port 5555 to the kernel, 4.1), as the
 * usual Raft implementations do (etcd, LogCabin, HashiCorp raft): each replica keeps one connection to
 * every other for what it sends, and reads whatever connects to it; a message is a 4-byte length and the
 * message. The sockets are made inside the p1 namespace (--netns). --ctl-netns NS2 --ctl-ips IP0,IP1,.. (2026-11-05,
 * the author: E14 against Synsus, whose synsusd talks over p2) moves these TCP connections to the control port; the raw
 * socket of the replicas left out of RequestVoteFPGA stays on p1, where the hardware's APPENDs arrive. With the
 * incast on p1 the software's catch-up and RequestVoteFPGA then no longer queue behind it. currentTerm and votedFor are written to a file
 * (--state-dir) and fsync'd before any message that depends on them; the log itself lives in memory
 * as in the paper (a replica is "halted" and "resumed" in the failure test, 6.4, not restarted).
 *
 * THE APPLICATION (the measurement): every replica's host makes requests on an open-loop Poisson
 * schedule (--interval-ns), as wvr-bench lead does with every replica proposing: with the hardware
 * on, into the proposal ring (a follower's FPGA forwards them to the leader); with it off, into this
 * program's software path. A full queue (the ring, 2^prop_depth_log2 entries, or the software queue of
 * the same size) rejects the request. Each request's operation starts with {node << 56 | k, due}; a
 * request is committed for its replica when that replica applies the entry (the hardware's COMMIT
 * message at a hardware leader, the commitIndex of a later ENTRY at a hardware follower, the
 * software's commitIndex otherwise). Requests lost in a failover (in a hardware buffer cleared on
 * enabling, or sent to a leader that died) are never committed; the run counts them as unseen.
 *
 * --solo (E1's setting, the paper's: requests at the leader only): the replica that leads when the schedule
 * starts makes all the requests, the others none (their producers stay idle).
 *
 * Times are the card's PHC (control/synsus_clock.h; ptp4l must synchronise the cards so that the
 * replicas' timelines line up). --halt-at / --resume-at (seconds after the schedule's start) inject
 * the paper's failure: a halted replica's hardware is disabled, its software and its host's client
 * stop; resumed, it carries on with the state it had, hardware re-enabled with its old settings if
 * it was on (a frozen machine that comes back). --halt-if leader: every replica gets the same times,
 * and the one that is the leader at --halt-at is halted (the paper's test; who leads is the
 * election's choice). --halt-if follower: the follower with the lowest id other than the leader's.
 *
 * --dev none (a test of the software alone, off the hardware): no device, the software Raft only (the
 * hardware is never enabled), CLOCK_MONOTONIC_RAW for the PHC, and --netns - for no namespace (three
 * processes on one host with --ips 127.0.0.1,127.0.0.2,127.0.0.3).
 *
 * Output: PREFIX.events (one line per control-plane event), PREFIX.tl (per --tl-us bin of the
 * schedule, default 100 us, its first line "# bin_ns N": requests offered / rejected / skipped while halted,
 * own requests committed, log entries applied, own latency max and mean; 1 ms until 2026-11-03, too coarse to
 * zoom into a failure; a bin costs 32 B of locked memory, so 10 us suits only short runs: 1.2 GB for 1 h at 100 us), PREFIX.hist (the own-request latency histogram, the format of
 * the other benches), and a SUMMARY line on stdout.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <linux/filter.h>
#include <linux/if_packet.h>
#include <net/if.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <inttypes.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <numaif.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "wvr_dev.h"
#include "synsus_clock.h"
#include "kv.h"

#define MAXN            8
#define RAFT_PORT       5556
#define NOOP_HB         0xFEull     /* tag node of the hardware leader's empty requests */
#define NOOP_LEADER     0xFDull     /* tag node of a new leader's no-op entry */
#define NOOP_CONFIG     0xFCull     /* tag node of a configuration entry; the member mask in the tag's low byte */
#ifndef LOG_CAP
#define LOG_CAP         (1ull << 22)    /* entries the software log holds; older ones become the snapshot */
#endif
/* An AppendEntries carries at most MSG_MAX bytes of entries (etcd's MaxSizePerMsg, 1 MiB). The transport
 * was UDP until 2026-10-15 evening: 60-KB datagrams were IP-fragmented and, with batches in flight, the
 * receiver's reassembly memory passed net.ipv4.ipfrag_high_thresh and every later fragment was dropped for
 * the 30 s the incomplete queues lived; datagrams of one 1500-byte frame (one entry each) held the software
 * leader to ~150k requests/s. The network is left as it is (the author: the baselines change only in their
 * programs), so the program moved to TCP, the transport Raft implementations use. */
#define MSG_MAX         (1u << 20)
#define OBUF_CAP        (64u << 20)     /* a peer's unsent bytes; a message that does not fit is dropped (as lost) */
#define OBUF_HIGH       (4u << 20)      /* above this the leader sends no more entries to that follower (backpressure) */
#define IBUF_CAP        (MSG_MAX + 4096)
#define RTO_NS          20000000ull /* no reply for this long: the leader goes back to the follower's match and probes */
#define INFLIGHT        256         /* AppendEntries in flight to a follower that is replicating (etcd's
				       default MaxInflightMsgs; one at a time while probing) */
#define PENDING_MAX     4096        /* the software path's requests waiting at a replica */
#define HB              10          /* histogram: 10 ns bins to 40 ms */
#define HN              4000000

static struct {
	const char *dev, *netns, *ctl_netns, *out, *state_dir;
	int node, count, op, batch;
	double batch_timeout_ns, interval_ns, seconds, start_in_ms, election_ms, heartbeat_ms, halt_at, resume_at, leave_at, rejoin_at;
	uint64_t start_phc;
	uint64_t mac[MAXN];
	uint32_t ip[MAXN];
	int nmac, nip, nctl_ip;
	uint32_t ctl_ip[MAXN];          /* --ctl-ips: the software's TCP addresses on p2 (0 entries: --ips) */
	int cpu[4];
	int halt_if;                    /* 0: always; 1: if the leader then; 2: if the lowest-id follower then */
	int solo;
	int prefer;                     /* --prefer-leader N: the others' first election 1 s later (-1: none) */
	double tl_us;                   /* --tl-us: the timeline's bin */
	int retx_kb;                    /* --retx-kb K (2026-11-07, E14's buffer study): use only K KiB of the card's
	                                   retransmission buffer (fewer slots in WVR_REG_RETX_SLOTS; 0: all of it, 256 KiB
	                                   = the paper's, 4 MiB in the RETX_KB=4096 build). An experiment knob, not part of
	                                   Waverunner. */
	/* --kv (2026-11-03, docs/kvstore.md): the replicated key-value store instead of the bench's synthetic requests */
	int kv;
	struct kv_opts kvo;
	double kv_piece_rate;
	const char *kv_hist, *kv_digest;
} o = { .dev = "/dev/wvr0", .node = -1, .count = 3, .op = 960, .batch = 16, .batch_timeout_ns = 2000,
	.interval_ns = 100000, .seconds = 20, .start_in_ms = 3000, .election_ms = 150, .heartbeat_ms = 15,
	.halt_at = -1, .resume_at = -1, .leave_at = -1, .rejoin_at = -1, .state_dir = "/var/tmp", .cpu = { -1, -1, -1, -1 }, .prefer = -1, .tl_us = 100,
	.kvo = { .parts = 8, .keys = 10000000, .zipf = 0.99, .read_pct = 50 } };

static struct wvr_dev dev;
static int nohw;                    /* --dev none */
static unsigned OPS;                /* a software log slot: the operation, rounded up to 64 B */
static int quorum;
static uint64_t t_start, t_end, t_stop;     /* PHC: the schedule, and when the program ends */

static void die(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fprintf(stderr, "\n");
	exit(1);
}

static void pin(int cpu)
{
	cpu_set_t s;
	if (cpu < 0) return;
	CPU_ZERO(&s); CPU_SET(cpu, &s);
	if (pthread_setaffinity_np(pthread_self(), sizeof s, &s)) fprintf(stderr, "cannot pin to cpu %d\n", cpu);
}

static inline uint64_t clk(void) { return synsus_clock_now(); }

/* ---------------------------------------------------------------- shared state between the threads
 *
 * Ownership of the software log and of the application (applied, the latency accounting) passes
 * between the consumer thread (hardware on: it appends every ENTRY of the host log) and the Raft
 * thread (hardware off), by `mode`: the Raft thread switches to software only after the hardware is
 * disabled, idle, the consumer has read every message it wrote (cons_msgs) and the copier has copied
 * every entry the consumer appended (log_copied == L.last), and both acknowledge (cons_active = 0,
 * copy_active = 0); it switches to hardware only with both idle.
 *
 * The copier (2026-10-16): with the hardware on, the consumer appends an entry's index, term and
 * 16-byte header (the request's tag and due time, all the application and the latency accounting
 * read) and leaves the operation's bytes in the host log; a fourth thread copies them into the
 * software log behind it (log_copied), and the host log's slots are released to the NIC only once both
 * are past them. The consumer copying every 960-B operation itself was the leader's bottleneck: it
 * committed 3.6 M requests/s against the hardware's 3.9 M (wvr-bench), the host log full and the
 * latency the consumer's backlog (~340 us) from 80 % of that up. The paper has no copy at all (the
 * MCDMA writes into the software log itself); our driver's host log holds 2^11 messages, too few to
 * catch a follower up from, hence a copy, off the consumer's path.
 */
enum { M_SW = 0, M_HW = 1 };
static volatile int mode = M_SW;
static volatile int cons_active;
static volatile uint64_t cons_msgs;          /* host log messages the consumer has handled */
static volatile int copy_active;
static volatile uint64_t last_heard;         /* PHC of the last ENTRY (a hardware follower's timer) */
static volatile uint64_t ev_reject, ev_halt; /* REJECT / HALT messages seen (a hardware leader) */
static volatile uint32_t ev_fault;
static volatile int run_over;

/* the producer: what it posts into, and the Raft thread's hold on it */
static volatile int prod_target = M_SW;
static volatile int pause_req, paused, halted, hb_req, out;  /* out: removed from the configuration */
static volatile int solo_decided, proposer = 1;  /* --solo: decided by the Raft thread at the schedule's start */
static uint64_t lag_max, sched_late;          /* the producer's: how late it was on its schedule */
static uint32_t ring_prod;                   /* PROP_PRODUCER's value (the producer's, the Raft thread's while paused) */
static volatile uint64_t last_post;          /* PHC of the last entry posted into the ring */

/* the software path's request queue, producer -> Raft thread (single producer, single consumer):
 * one 16-byte header a request; the rest of the operation is zero */
struct req { uint64_t tag, due; };
static struct req *sq;
static uint32_t SQN;                         /* = the proposal ring's depth: the same admission bound */
static volatile uint64_t sq_head, sq_tail;

/* ---------------------------------------------------------------- the software log */
static struct {
	uint64_t first, last;                    /* entries first..last; first - 1 is the snapshot's index */
	uint32_t snap_term;
	uint32_t *term;
	uint8_t *op;
	uint64_t (*hdr)[3];                      /* each entry's tag, due and post time (the operation's first 24 B) */
	uint32_t *src;                           /* hardware on: the host log message holding the operation */
} L = { .first = 1, .last = 0 };
/* Each on a line of its own (in L, next to `last` which the consumer writes for every entry, they cost
 * the consumer a line transfer an entry: 2.5 M requests/s instead of 3.6): the operations in place up to
 * log_copied (the copier's with the hardware on, = L.last with it off), and L.last as the consumer
 * publishes it to the copier, once a batch of messages */
static uint64_t log_copied __attribute__((aligned(64)));
static uint64_t log_last_pub __attribute__((aligned(64)));

static inline uint32_t log_term(uint64_t i)
{
	if (i == 0) return 0;
	if (i == L.first - 1) return L.snap_term;
	return L.term[i & (LOG_CAP - 1)];
}
static inline uint8_t *log_op(uint64_t i) { return L.op + (size_t)(i & (LOG_CAP - 1)) * OPS; }
static inline uint32_t last_term(void) { return log_term(L.last); }

static uint64_t applied;                     /* the application's (owner: see `mode`) */

/* the configurations in the log (a few), newest last; base_members holds below the oldest kept one */
static struct { uint64_t index; uint32_t mask; } cfg[64];
static int ncfg;
static uint32_t base_members;
static inline uint32_t members(void) { return ncfg ? cfg[ncfg - 1].mask : base_members; }
static inline int in_cfg(int n) { return (int)(members() >> n & 1); }
static inline int quorum_of(uint32_t m) { return __builtin_popcount(m) / 2 + 1; }
static inline int rank_of(int n) { return __builtin_popcount(members() & ((1u << n) - 1)); }   /* the hardware's id */
static int node_of_rank(int r)
{
	for (int i = 0; i < o.count; i++) if (in_cfg(i) && rank_of(i) == r) return i;
	return -1;
}
static uint32_t cfg_at(uint64_t i)          /* the configuration in effect at log index i */
{
	uint32_t m = base_members;
	for (int k = 0; k < ncfg && cfg[k].index <= i; k++) m = cfg[k].mask;
	return m;
}
static void cfg_changed(void);
static uint64_t log_anomaly;

/* make room: the oldest entries become the snapshot, never beyond what is applied */
static void log_compact(void)
{
	uint64_t to = L.first + LOG_CAP / 4;
	if (to > applied + 1) to = applied + 1;
	if (to <= L.first) die("software log full: %" PRIu64 " entries not applied", L.last - applied);
	L.snap_term = log_term(to - 1);
	L.first = to;
}

/* src < 0: the operation is copied here (the Raft thread's appends); else it stays in host log message
 * src for the copier (the consumer's) */
static void log_append(uint64_t idx, uint32_t term, const volatile uint8_t *op, unsigned bytes, int64_t src)
{
	if (idx != L.last + 1) { log_anomaly++; return; }
	if (L.last + 1 - L.first >= LOG_CAP) log_compact();
	L.term[idx & (LOG_CAP - 1)] = term;
	uint64_t *h3 = L.hdr[idx & (LOG_CAP - 1)];
	h3[2] = 0;
	memcpy(h3, (const void *)op, bytes < 24 ? bytes : 24);
	uint64_t tag = L.hdr[idx & (LOG_CAP - 1)][0];
	if (src < 0) {
		uint8_t *d = log_op(idx);
		memcpy(d, (const void *)op, bytes);
		if (bytes < OPS) memset(d + bytes, 0, OPS - bytes);
		L.last = log_last_pub = idx;
		__atomic_store_n(&log_copied, idx, __ATOMIC_RELEASE);
	} else {
		L.src[idx & (LOG_CAP - 1)] = (uint32_t)src;
		L.last = idx;                            /* published to the copier after the batch (consumer) */
	}
	if ((tag >> 56) == NOOP_CONFIG) {            /* a configuration: in effect from now on (Raft, single-server change) */
		if (ncfg == 64) { base_members = cfg[0].mask; memmove(cfg, cfg + 1, sizeof cfg[0] * 63); ncfg--; }
		cfg[ncfg].index = idx;
		cfg[ncfg++].mask = (uint32_t)(tag & 0xff);
		cfg_changed();
	}
}

/* ---------------------------------------------------------------- measurement */
struct hist { uint64_t n, over, max, sum; uint64_t b[HN]; };   /* 64-bit bins (2026-11-01): 32 bits wrapped in a 24-h run */
static struct hist *h_lat;
static uint32_t TLN;                         /* timeline bins (TL_NS each) */
static uint64_t TL_NS;
static uint32_t *tl_off, *tl_rej, *tl_skip;  /* the producer's */
static uint32_t *tl_own, *tl_log, *tl_latmax; /* the application's */
static uint64_t *tl_latsum;
static uint64_t own_committed, log_applied_n;
static uint64_t offered, rejected, skipped, posted_hw, posted_sw, hb_posted, sw_dropped;

static inline uint32_t tbin(uint64_t t) { return t < t_start ? 0 : (t - t_start) / TL_NS < TLN ? (uint32_t)((t - t_start) / TL_NS) : TLN - 1; }

static void hadd(struct hist *h, uint64_t v)
{
	h->n++; h->sum += v;
	if (v > h->max) h->max = v;
	if (v / HB < HN) h->b[v / HB]++; else h->over++;
}

/* Where the slowest requests' time went (2026-10-17: E1's max): an own request's latency from its due time is
 * split at its post time (the producer's lateness: post - due), and at the PHC time the NIC wrote the completion
 * descriptor of the COMMIT that covered it (hardware: post -> descriptor, the doorbell, the DMA read, the
 * replication round trip, the commit's DMA write; consumer: descriptor -> applied here). cur_desc_ts is the
 * consumer's (0: applied by the Raft thread, no descriptor). The NWORST slowest are printed as WORST lines. */
static uint64_t cur_desc_ts;
#define NWORST 16
static struct worst { uint64_t l, late, hw, cons, at, idx; } worst[NWORST];
static int nworst;
static uint64_t part_max[3];
static void worst_add(struct worst w)
{
	int m = 0;
	if (nworst < NWORST) { worst[nworst++] = w; return; }
	for (int i = 1; i < NWORST; i++) if (worst[i].l < worst[m].l) m = i;
	if (w.l > worst[m].l) worst[m] = w;
}

static uint64_t kv_last_flush;               /* --kv: the store's last mark (apply_to) */

/* --kv: entry i's operation. With the hardware on the consumer appends an entry with its operation still in the
 * host log (L.src) and applies commits in the same batch, before the copier has copied it into the software log:
 * log_op(i) then held a stale or empty piece (2026-11-04: digests differed, bad pieces and unknown keys on every
 * replica). An entry the copier has not passed is read in the host log instead: its slot is released only by this
 * thread's LOG_CONSUMER write after the batch. */
static const uint8_t *kv_op(uint64_t i)
{
	if (i <= __atomic_load_n(&log_copied, __ATOMIC_ACQUIRE))
		return log_op(i);
	const uint32_t mask = (1u << dev.info.log_depth_log2) - 1;
	return (const uint8_t *)dev.log + (size_t)(L.src[i & (LOG_CAP - 1)] & mask) * dev.msg_bytes + WVR_HDR_BYTES;
}

/* the application applies entries up to c (the caller owns it) */
static void apply_to(uint64_t c, uint64_t now)
{
	if (c > L.last) c = L.last;
	if (c <= applied) return;
	uint32_t b = tbin(now);
	for (uint64_t i = applied + 1; i <= c; i++) {
		if (i < L.first) continue;
		const uint64_t *hdr = L.hdr[i & (LOG_CAP - 1)];
		tl_log[b]++;
		log_applied_n++;
		if (o.kv) {
			if ((hdr[0] >> 56) < MAXN) {                  /* a request: the store's piece (NOOPs are not) */
				kv_apply_entry(kv_op(i), KV_PIECE_BYTES);
				if ((int)(hdr[0] >> 56) == o.node) { own_committed++; tl_own[b]++; }
			}
			continue;
		}
		if ((int)(hdr[0] >> 56) == o.node && hdr[1] && now > hdr[1]) {
			uint64_t l = now - hdr[1];
			hadd(h_lat, l);
			own_committed++;
			tl_own[b]++;
			tl_latsum[b] += l;
			if (l > tl_latmax[b]) tl_latmax[b] = (uint32_t)(l > 0xffffffffull ? 0xffffffffull : l);
			uint64_t post = hdr[2], d = cur_desc_ts;
			struct worst w = { l, post > hdr[1] ? post - hdr[1] : 0, d && post && d > post ? d - post : 0,
					   d && now > d ? now - d : 0, now - t_start, i };
			for (int k = 0; k < 3; k++) {
				uint64_t v = k == 0 ? w.late : k == 1 ? w.hw : w.cons;
				if (v > part_max[k]) part_max[k] = v;
			}
			if (hdr[1] >= t_start) worst_add(w);
		}
	}
	applied = c;
	if (o.kv && now - kv_last_flush > 2000) {             /* the marks: every 16 entries, and what came since 2 us */
		kv_entry_flush();
		kv_last_flush = now;
	}
}

/* ---------------------------------------------------------------- events */
static FILE *evf;
static void event(const char *fmt, ...)
{
	va_list ap;
	uint64_t t = clk();
	fprintf(evf, "EV %" PRIu64 " %.6f ", t, ((double)t - (double)t_start) / 1e9);
	va_start(ap, fmt);
	vfprintf(evf, fmt, ap);
	va_end(ap);
	fprintf(evf, "\n");
	fflush(evf);
}

/* ---------------------------------------------------------------- the producer (the client) */
static void post_ring(uint64_t tag, uint64_t due, uint64_t post)
{
	uint8_t *e = wvr_prop_entry(&dev, ring_prod);
	uint64_t hdr[3] = { tag, due, post };
	memcpy(e + 64, hdr, sizeof hdr);
	ring_prod++;
}

/* ---------------------------------------------------------------- the key-value store (--kv)
 * A request is one piece of the store (kv.h): 960 B, the whole operation. Waverunner reads an operation's first
 * 8 bytes as its tag (the top byte the proposer, or a NOOP_* marker; 24 bytes as its header): the piece's first
 * command carries it in its rsv field (bytes 4..7: the request number's low 24 bits, then the proposer), so
 * tag >> 56 is the proposer as for the bench's requests and the piece keeps all 960 bytes (15 commands, every
 * system's request). Bytes 8..23 are the piece's number and first key, not a due / post time: the bench's own
 * latency is not kept in --kv (the store's is). The software path re-proposes a request from its tag alone
 * (pend / sq hold tag and due): kvp keeps every piece by its request number for it. */
#define KVP_N (1u << 16)
static uint8_t (*kvp)[KV_PIECE_BYTES];
static uint64_t kv_k, kv_sw_appended;
static uint32_t kv_hw_cons, kv_last_db;
static uint64_t kv_last_cons_rd;

static const uint8_t *kv_piece_of(uint64_t tag) { return kvp[((tag >> 32) & 0xffffff) & (KVP_N - 1)]; }

static int kv_post(void *ctx, const void *piece, uint32_t len)
{
	(void)ctx;
	const uint32_t depth = 1u << dev.info.prop_depth_log2;
	uint64_t now = clk();
	if (halted || out) { skipped += ((const struct kv_cmd *)piece)->n; return -1; }
	if (prod_target == M_HW) {
		if ((uint32_t)(ring_prod - kv_hw_cons) >= depth && now - kv_last_cons_rd >= 1000) {
			kv_hw_cons = wvr_rd(&dev, WVR_REG_PROP_CONSUMER);
			kv_last_cons_rd = now;
		}
		if ((uint32_t)(ring_prod - kv_hw_cons) >= depth) { rejected++; return -1; }
	} else if (sq_head - __atomic_load_n(&sq_tail, __ATOMIC_ACQUIRE) >= SQN) {
		rejected++;
		return -1;
	}
	uint64_t k = kv_k++;
	uint8_t *d = kvp[k & (KVP_N - 1)];
	uint32_t rsv = (uint32_t)(k & 0xffffff) | (uint32_t)o.node << 24;
	memcpy(d, piece, len);
	if (len < KV_PIECE_BYTES) memset(d + len, 0, KV_PIECE_BYTES - len);
	memcpy(d + 4, &rsv, 4);
	uint64_t tag;
	memcpy(&tag, d, 8);
	offered++;
	if (prod_target == M_HW) {
		memcpy(wvr_prop_entry(&dev, ring_prod) + 64, d, KV_PIECE_BYTES);
		ring_prod++;
		posted_hw++;
		last_post = now;
	} else {
		uint64_t h = sq_head;
		sq[h % SQN] = (struct req){ tag, now };
		__atomic_store_n(&sq_head, h + 1, __ATOMIC_RELEASE);
		posted_sw++;
	}
	return 0;
}

static void kv_doorbell(void *ctx)
{
	(void)ctx;
	if (prod_target == M_HW && kv_last_db != ring_prod) {
		__atomic_thread_fence(__ATOMIC_RELEASE);
		wvr_wr(&dev, WVR_REG_PROP_PRODUCER, ring_prod);
		kv_last_db = ring_prod;
	}
}

/* --kv's producer: the bench producer's duties (the Raft thread's holds, the hardware leader's heartbeats) with
 * kv_client_poll as the request source */
static void *producer_kv(void)
{
	while (!solo_decided && !run_over) {
		if (pause_req) {
			__atomic_store_n(&paused, 1, __ATOMIC_RELEASE);
			while (pause_req) ;
			__atomic_store_n(&paused, 0, __ATOMIC_RELEASE);
		}
		if (hb_req && prod_target == M_HW && !halted) {
			post_ring(NOOP_HB << 56, 0, 0);
			wvr_wr(&dev, WVR_REG_PROP_PRODUCER, ring_prod);
			hb_posted++;
			last_post = clk();
			hb_req = 0;
		}
	}
	kv_last_db = ring_prod;
	/* the schedule on the store's clock (CLOCK_MONOTONIC_RAW) at the same instant as the PHC's t_start */
	struct kv_sys sys = { NULL, kv_post, kv_doorbell };
	struct kv_client_opts cl = { .rate = 1e9 / o.interval_ns, .piece_rate = o.kv_piece_rate, .piece_burst = 16,
				     .db_batch = 8 };
	uint64_t mono = kv_now(), phc = clk();
	cl.t_start = mono + (t_start > phc ? t_start - phc : 0);
	cl.t_end = cl.t_start + (t_end - (t_start > phc ? t_start : phc));
	kv_client_start(&cl, &sys);
	while (proposer && clk() < t_end) {
		if (pause_req) {
			kv_doorbell(NULL);
			__atomic_store_n(&paused, 1, __ATOMIC_RELEASE);
			while (pause_req) ;
			__atomic_store_n(&paused, 0, __ATOMIC_RELEASE);
			kv_last_db = ring_prod;
			if (!nohw) kv_hw_cons = wvr_rd(&dev, WVR_REG_PROP_CONSUMER);
		}
		if (hb_req && prod_target == M_HW && !halted) {
			const uint32_t depth = 1u << dev.info.prop_depth_log2;
			if ((uint32_t)(ring_prod - kv_hw_cons) >= depth) kv_hw_cons = wvr_rd(&dev, WVR_REG_PROP_CONSUMER);
			if ((uint32_t)(ring_prod - kv_hw_cons) < depth) {
				post_ring(NOOP_HB << 56, 0, 0);
				hb_posted++;
				last_post = clk();
			}
			hb_req = 0;
		}
		kv_client_poll(kv_now());
	}
	kv_doorbell(NULL);
	while (!run_over) {
		if (pause_req) {
			__atomic_store_n(&paused, 1, __ATOMIC_RELEASE);
			while (pause_req) ;
			__atomic_store_n(&paused, 0, __ATOMIC_RELEASE);
		}
		if (hb_req && prod_target == M_HW && !halted) {
			post_ring(NOOP_HB << 56, 0, 0);
			wvr_wr(&dev, WVR_REG_PROP_PRODUCER, ring_prod);
			hb_posted++;
			last_post = clk();
			hb_req = 0;
		}
	}
	return NULL;
}

static void *producer(void *arg)
{
	(void)arg;
	pin(o.cpu[0]);
	if (o.kv)
		return producer_kv();
	const uint32_t depth = 1u << dev.info.prop_depth_log2;
	uint64_t rng = 0x9e3779b97f4a7c15ull ^ ((uint64_t)o.node << 32), k = 0;
	uint32_t hw_cons = 0, last_db = ring_prod;
	uint64_t last_cons_rd = 0;
	/* the schedule relative to t_start (2026-10-26; wvr_bench.c's fix): an absolute PHC time in a double has a 256-ns
	 * ulp, which rounded every exponential gap to a multiple of 256 ns (+3.0 % requests at --interval-ns 300) */
	double next = 0;
	if (o.solo) {
		/* the hardware may be enabled meanwhile: answer its holds, and a hardware leader's heartbeats (with
		 * none, the followers' timers ran out and the replicas went round in elections until the start) */
		while (!solo_decided && !run_over) {
			if (pause_req) {
				__atomic_store_n(&paused, 1, __ATOMIC_RELEASE);
				while (pause_req) ;
				__atomic_store_n(&paused, 0, __ATOMIC_RELEASE);
			}
			if (hb_req && prod_target == M_HW && !halted) {
				post_ring(NOOP_HB << 56, 0, 0);
				wvr_wr(&dev, WVR_REG_PROP_PRODUCER, ring_prod);
				hb_posted++;
				last_post = clk();
				hb_req = 0;
			}
		}
		last_db = ring_prod;
		if (!proposer) next = (double)(t_end - t_start);      /* not the leader at the start: no requests here */
	}
	while ((t_start + (uint64_t)next) < t_end) {
		uint64_t now;
		for (;;) {
			if (pause_req) {
				if (last_db != ring_prod) { __atomic_thread_fence(__ATOMIC_RELEASE); wvr_wr(&dev, WVR_REG_PROP_PRODUCER, ring_prod); last_db = ring_prod; }
				__atomic_store_n(&paused, 1, __ATOMIC_RELEASE);
				while (pause_req) ;
				__atomic_store_n(&paused, 0, __ATOMIC_RELEASE);
				last_db = ring_prod;
				if (!nohw) hw_cons = wvr_rd(&dev, WVR_REG_PROP_CONSUMER);
			}
			now = clk();
			if (now >= (t_start + (uint64_t)next)) break;
			if (prod_target == M_HW && last_db != ring_prod) {        /* posts not yet rung: ring while idle */
				__atomic_thread_fence(__ATOMIC_RELEASE);
				wvr_wr(&dev, WVR_REG_PROP_PRODUCER, ring_prod);
				last_db = ring_prod;
			}
			if (hb_req && prod_target == M_HW && !halted) {            /* the leader's empty request */
				if ((uint32_t)(ring_prod - hw_cons) >= depth) hw_cons = wvr_rd(&dev, WVR_REG_PROP_CONSUMER);
				if ((uint32_t)(ring_prod - hw_cons) < depth) {
					post_ring(NOOP_HB << 56, 0, 0);
					hb_posted++;
					last_post = now;
				}
				hb_req = 0;
			}
		}
		uint32_t b = tbin((t_start + (uint64_t)next));
		uint64_t due = (t_start + (uint64_t)next);
		if (now - due > lag_max) lag_max = now - due;
		if (now - due > 20000) sched_late++;
		rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
		next += -log(((rng >> 11) + 1) * (1.0 / 9007199254740993.0)) * o.interval_ns;
		if (halted || out) { skipped++; tl_skip[b]++; continue; }
		offered++;
		tl_off[b]++;
		uint64_t tag = (uint64_t)o.node << 56 | k++;
		if (prod_target == M_HW) {
			if ((uint32_t)(ring_prod - hw_cons) >= depth && now - last_cons_rd >= 1000) {
				hw_cons = wvr_rd(&dev, WVR_REG_PROP_CONSUMER);
				last_cons_rd = now;
			}
			if ((uint32_t)(ring_prod - hw_cons) >= depth) { rejected++; tl_rej[b]++; continue; }
			post_ring(tag, due, now);
			posted_hw++;
			last_post = now;
			if (now - due < 1000 || ring_prod - last_db >= 8) {
				__atomic_thread_fence(__ATOMIC_RELEASE);
				wvr_wr(&dev, WVR_REG_PROP_PRODUCER, ring_prod);
				last_db = ring_prod;
			}
		} else {
			uint64_t h = sq_head;
			if (h - __atomic_load_n(&sq_tail, __ATOMIC_ACQUIRE) >= SQN) { rejected++; tl_rej[b]++; continue; }
			sq[h % SQN] = (struct req){ tag, due };
			__atomic_store_n(&sq_head, h + 1, __ATOMIC_RELEASE);
			posted_sw++;
		}
	}
	if (prod_target == M_HW) wvr_wr(&dev, WVR_REG_PROP_PRODUCER, ring_prod);
	/* the schedule is over: keep answering the Raft thread's holds until the program ends */
	while (!run_over) {
		if (pause_req) {
			__atomic_store_n(&paused, 1, __ATOMIC_RELEASE);
			while (pause_req) ;
			__atomic_store_n(&paused, 0, __ATOMIC_RELEASE);
		}
		if (hb_req && prod_target == M_HW && !halted) {
			post_ring(NOOP_HB << 56, 0, 0);
			wvr_wr(&dev, WVR_REG_PROP_PRODUCER, ring_prod);
			hb_posted++;
			last_post = clk();
			hb_req = 0;
		}
	}
	return NULL;
}

static void producer_hold(void)
{
	__atomic_store_n(&pause_req, 1, __ATOMIC_RELEASE);
	while (!__atomic_load_n(&paused, __ATOMIC_ACQUIRE)) ;
}
static void producer_release(void)
{
	__atomic_store_n(&pause_req, 0, __ATOMIC_RELEASE);
	while (__atomic_load_n(&paused, __ATOMIC_ACQUIRE)) ;
}

/* ---------------------------------------------------------------- the consumer (the hardware's host log) */
static int is_leader_hw;                      /* the role the hardware was enabled with */

/* the host log messages the NIC may reuse: all the consumer handled, short of the first one whose
 * operation the copier has not taken yet */
static uint32_t log_free_seq(void)
{
	uint64_t c = __atomic_load_n(&log_copied, __ATOMIC_ACQUIRE);
	return c >= L.last ? (uint32_t)dev.msg_seq : L.src[(c + 1) & (LOG_CAP - 1)];
}

static void *consumer(void *arg)
{
	(void)arg;
	pin(o.cpu[1]);
	struct wvr_msg m;
	uint64_t k = 0;
	unsigned dirty = 0;
	while (!run_over) {
		/* announce, then look (both sequentially consistent): if this pass saw M_HW, hw_off's later
		 * look at cons_active sees 1 and waits for the pass to end */
		__atomic_store_n(&cons_active, 1, __ATOMIC_SEQ_CST);
		if (__atomic_load_n(&mode, __ATOMIC_SEQ_CST) != M_HW) {
			if (dirty) {
				wvr_wr(&dev, WVR_REG_LOG_CONSUMER, log_free_seq());
				wvr_wr(&dev, WVR_REG_CPL_CONSUMER, (uint32_t)dev.cpl_seq);
				dirty = 0;
			}
			__atomic_store_n(&cons_active, 0, __ATOMIC_SEQ_CST);
			k = 0;                       /* the next enable restarts the host log (wvr_mcdma clears on enable) */
			continue;
		}
		if (!wvr_cpl_poll(&dev)) {
			if (dirty) {
				wvr_wr(&dev, WVR_REG_LOG_CONSUMER, log_free_seq());
				wvr_wr(&dev, WVR_REG_CPL_CONSUMER, (uint32_t)dev.cpl_seq);
				dirty = 0;
			}
			continue;
		}
		uint64_t now = clk();
		{       /* the descriptor just taken: its PHC ns field, completed to a full time (the worst-request split) */
			const volatile uint8_t *desc = dev.cpl + ((size_t)((dev.cpl_seq - 1) & ((1u << dev.info.cpl_depth_log2) - 1)) << 6);
			uint64_t dns = *(const volatile uint32_t *)(desc + 16);
			cur_desc_ts = now - (now % 1000000000ull + 1000000000ull - dns) % 1000000000ull;
		}
		/* every new message's header and its operation's first line (the tag and due time log_append
		 * keeps) asked for at once: one at a time, the two misses an entry held this thread to ~3.6 M
		 * entries/s (wvr-bench does the same) */
		for (uint64_t j = k; j < dev.msg_seq; j++) {
			const uint8_t *p = (const uint8_t *)dev.log + (size_t)(j & ((1u << dev.info.log_depth_log2) - 1)) * dev.msg_bytes;
			__builtin_prefetch(p);
			__builtin_prefetch(p + WVR_HDR_BYTES);
		}
		for (; k < dev.msg_seq; k++) {
			wvr_msg_get(&dev, k, &m);
			if (m.type == WVR_T_APPEND) {
				log_append(m.index + 1, m.term, m.op, (unsigned)o.op, (int64_t)k);
				last_heard = now;
				/* a follower learns the commitIndex from the leader's APPEND; the leader from its COMMITs */
				if (!is_leader_hw) apply_to(m.commit, now);
			} else if (m.type == WVR_T_COMMIT) {
				apply_to(m.commit, now);
			} else if (m.type == WVR_T_REJECT) {
				__atomic_add_fetch(&ev_reject, 1, __ATOMIC_RELEASE);
			} else if (m.type == WVR_T_HALT) {
				ev_fault = m.fault;
				__atomic_add_fetch(&ev_halt, 1, __ATOMIC_RELEASE);
			}
		}
		__atomic_store_n(&log_last_pub, L.last, __ATOMIC_RELEASE);
		__atomic_store_n(&cons_msgs, dev.msg_seq, __ATOMIC_RELEASE);
		if (++dirty >= 16) {
			wvr_wr(&dev, WVR_REG_LOG_CONSUMER, log_free_seq());
			wvr_wr(&dev, WVR_REG_CPL_CONSUMER, (uint32_t)dev.cpl_seq);
			dirty = 0;
		}
	}
	return NULL;
}

/* the copier: the operations of the entries the consumer appended, from the host log into the software log */
static void *copier(void *arg)
{
	(void)arg;
	pin(o.cpu[3]);
	const uint32_t mask = (1u << dev.info.log_depth_log2) - 1;
	const volatile uint8_t *ring = dev.log;
	const size_t mb = dev.msg_bytes, op = (size_t)o.op;
	uint8_t *const lop = L.op;
	const uint32_t *const src = L.src;
	while (!run_over) {
		__atomic_store_n(&copy_active, 1, __ATOMIC_SEQ_CST);
		if (__atomic_load_n(&mode, __ATOMIC_SEQ_CST) != M_HW) {
			__atomic_store_n(&copy_active, 0, __ATOMIC_SEQ_CST);
			continue;
		}
		uint64_t c = log_copied, last = __atomic_load_n(&log_last_pub, __ATOMIC_ACQUIRE);
		while (c < last) {
			c++;
			uint8_t *d = lop + (size_t)(c & (LOG_CAP - 1)) * OPS;
			memcpy(d, (const void *)(ring + (size_t)(src[c & (LOG_CAP - 1)] & mask) * mb + WVR_HDR_BYTES), op);
			if (op < OPS) memset(d + op, 0, OPS - op);
			if (!(c & 15) || c == last) __atomic_store_n(&log_copied, c, __ATOMIC_RELEASE);
		}
	}
	return NULL;
}

/* ---------------------------------------------------------------- Raft */
enum { FOLLOWER, CANDIDATE, LEADER };
static const char *role_name[] = { "follower", "candidate", "leader" };
static uint32_t cur_term;
static int voted_for = -1, role = FOLLOWER, leader_id = -1;
static uint64_t commit;                       /* the software's commitIndex (hardware off) */
static uint64_t election_deadline;
static uint32_t votes;
static int rvf;                               /* this candidacy is a RequestVoteFPGA */
/* A RequestVoteFPGA's leader enables its hardware when every member it asked has answered, or RVF_WAIT_NS
 * after a majority has. The paper enables on a majority (5.3); a follower that enables after the leader
 * has appended in the new term gets APPENDs whose prevLogTerm is the new term while its lastLogTerm is the
 * previous one, and Figure 4 checks the terms first: an APPEND_REJECT, an election, the same race again
 * (44 rounds in one run, 2026-10-15). Not waiting at all for a member that does not answer keeps the
 * paper's liveness. */
#define RVF_WAIT_NS     10000000ull
static uint32_t rvf_asked;
static uint64_t rvf_quorum_t;
static uint64_t next_idx[MAXN], match_idx[MAXN], last_reply[MAXN], last_sent[MAXN], last_progress[MAXN];
static uint32_t nflight[MAXN];                /* AppendEntries (or a snapshot) sent and not yet answered */
static int replicating[MAXN];                 /* 0: probing, one at a time; 1: pipelined, up to INFLIGHT */
static uint64_t noop_index;
static int prep_hw;                           /* the leader has stopped appending to enable the hardware */
static int pend_remove = -1, removing = -1, removed_node = -1, learner = -1;   /* view change (the leader's) */
static uint64_t removing_idx, removing_t;

static uint64_t rand_election(void);

/* this replica's place in the configuration changed (the log's newest configuration entry) */
static void cfg_changed(void)
{
	int was = out;
	out = !in_cfg(o.node);
	if (evf) event("config members=0x%x last=%" PRIu64 "%s", members(), L.last,
		       out && !was ? " (removed: no elections, client off)" : !out && was ? " (back in)" : "");
	if (was && !out) election_deadline = clk() + rand_election();
}
static int lsock;                             /* listening */
static int osock[MAXN] = { -1, -1, -1, -1, -1, -1, -1, -1 };    /* our stream to each peer */
static uint8_t *obuf[MAXN];
static size_t olen[MAXN], ooff[MAXN];
static uint64_t oretry[MAXN], out_dropped, n_rto, ae_bytes, ae_msgs;
static int rsock = -1, rifindex;               /* raw socket on p1: the leader's hardware APPENDs while ours is off */
static uint64_t last_hw_reject, n_hw_rejects_sent;
#define NIN 32
static struct { int fd; uint8_t *buf; size_t len; } in[NIN];    /* streams from the peers */
static uint64_t sw_pending_n;
static struct req *pend;                      /* the software path's requests at this replica (FIFO) */
static uint64_t pend_head, pend_tail;
static uint64_t E_NS, H_NS;
static uint64_t n_elections, n_hw_on, n_hw_off, n_snapshots_sent, n_snapshots_in, n_truncated;
/* the NIC's counters (wvr_dataplane, WVR_CNT_NAMES): read when the hardware is enabled, the difference logged
 * when it is disabled again (one hw_counters event a hardware period), the sum in the SUMMARY */
static const char *cnt_name[] = WVR_CNT_NAMES;
static uint32_t cnt_base[WVR_CNT_COUNT];
static uint64_t cnt_tot[WVR_CNT_COUNT];

static void counters_period_end(void)
{
	char line[1024];
	int n = 0;
	for (int k = 0; k < WVR_CNT_COUNT; k++) {
		if (!strcmp(cnt_name[k], "log_staged")) continue;   /* a level the enable clears, not a count */
		uint32_t d = wvr_rd(&dev, WVR_REG_CNT(k)) - cnt_base[k];
		cnt_tot[k] += d;
		if (d && n < (int)sizeof line - 64) n += snprintf(line + n, sizeof line - n, " %s=%u", cnt_name[k], d);
	}
	event("hw_counters%s", n ? line : " (none)");
}

enum { RV = 1, RVR, AE, AER, IS, ISR, CR };
struct __attribute__((packed)) rmsg {
	uint8_t type, src, flag, pad;
	uint32_t term;
	uint64_t a, b;                        /* RV: lastLogIndex; AE: prevLogIndex, leaderCommit; AER: index;
					         IS/ISR: the snapshot's index */
	uint32_t d, n;                        /* RV: lastLogTerm; AE: prevLogTerm, entries; IS: its term; CR: requests */
};
static uint8_t txbuf[MSG_MAX + 64];

static uint64_t rand_election(void)
{
	return E_NS + (uint64_t)((double)E_NS * (rand() / (RAND_MAX + 1.0)));
}

static void persist(void)
{
	char p[256], tmp[300];
	snprintf(p, sizeof p, "%s/wvr_raft.node%d.state", o.state_dir, o.node);
	snprintf(tmp, sizeof tmp, "%s.tmp", p);
	int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) die("%s: %s", tmp, strerror(errno));
	char s[64];
	int n = snprintf(s, sizeof s, "term %u voted_for %d\n", cur_term, voted_for);
	if (write(fd, s, n) != n || fsync(fd)) die("%s: %s", tmp, strerror(errno));
	close(fd);
	if (rename(tmp, p)) die("rename %s: %s", p, strerror(errno));
}

static void out_close(int f)
{
	if (osock[f] >= 0) close(osock[f]);
	osock[f] = -1;
	olen[f] = ooff[f] = 0;                       /* what was not sent is lost, as on a dead connection */
	oretry[f] = clk() + 10000000ull;
}

static void out_flush(int f)
{
	while (osock[f] >= 0 && ooff[f] < olen[f]) {
		ssize_t n = send(osock[f], obuf[f] + ooff[f], olen[f] - ooff[f], MSG_NOSIGNAL | MSG_DONTWAIT);
		if (n > 0) { ooff[f] += (size_t)n; continue; }
		if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOTCONN)) break;
		out_close(f);                            /* refused, reset: connect again later */
	}
	if (ooff[f] == olen[f]) olen[f] = ooff[f] = 0;
	else if (ooff[f] > OBUF_CAP / 2) {
		memmove(obuf[f], obuf[f] + ooff[f], olen[f] - ooff[f]);
		olen[f] -= ooff[f];
		ooff[f] = 0;
	}
}

static void send_to(int dst, const void *buf, size_t len)
{
	if (osock[dst] < 0) {
		if (clk() < oretry[dst]) { out_dropped++; return; }
		int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
		int one = 1, big = 16 << 20;
		setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
		setsockopt(fd, SOL_SOCKET, SO_SNDBUFFORCE, &big, sizeof big);
		struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(RAFT_PORT), .sin_addr.s_addr = o.ip[dst] };
		if (connect(fd, (struct sockaddr *)&a, sizeof a) && errno != EINPROGRESS) {
			close(fd);
			oretry[dst] = clk() + 10000000ull;
			out_dropped++;
			return;
		}
		osock[dst] = fd;
	}
	if (olen[dst] + 4 + len > OBUF_CAP) { out_dropped++; return; }
	uint32_t l = (uint32_t)len;
	memcpy(obuf[dst] + olen[dst], &l, 4);
	memcpy(obuf[dst] + olen[dst] + 4, buf, len);
	olen[dst] += 4 + len;
	out_flush(dst);
}

static void on_message(const struct rmsg *m, const uint8_t *pl, size_t plen);
static void step_down(uint32_t term, const char *why);

/* An APPEND_REJECT in the hardware's frame format (fpga/rtl/wvr_hdr.vh: Ethernet, IPv4 10.0.0.(id+1), UDP
 * 5555, the Raft fields little endian from byte 42, 128 bytes) to replica dst. */
static void send_hw_reject(int dst)
{
	uint8_t f[128] = { 0 };
	uint16_t iplen = 128 - 14, udplen = 128 - 34;
	for (int i = 0; i < 6; i++) {
		f[i] = (uint8_t)(o.mac[dst] >> (8 * (5 - i)));
		f[6 + i] = (uint8_t)(o.mac[o.node] >> (8 * (5 - i)));
	}
	f[12] = 0x08; f[14] = 0x45; f[16] = iplen >> 8; f[17] = iplen & 0xff; f[20] = 0x40; f[22] = 64; f[23] = 17;
	int me = rank_of(o.node), him = rank_of(dst);              /* the hardware's numbering of the members */
	uint32_t sum = 0x4500 + iplen + 0x4000 + 0x4011 + 0x0A00 + (uint32_t)(me + 1) + 0x0A00 + (uint32_t)(him + 1);
	sum = (sum & 0xffff) + (sum >> 16);
	sum = (sum & 0xffff) + (sum >> 16);
	f[24] = (uint8_t)(~sum >> 8); f[25] = (uint8_t)~sum;
	f[26] = 10; f[29] = (uint8_t)(me + 1); f[30] = 10; f[33] = (uint8_t)(him + 1);
	f[34] = 5555 >> 8; f[35] = 5555 & 0xff; f[36] = 5555 >> 8; f[37] = 5555 & 0xff; f[38] = udplen >> 8; f[39] = udplen & 0xff;
	f[42] = 0x57; f[43] = WVR_T_REJECT; f[44] = (uint8_t)me; f[45] = (uint8_t)him;
	memcpy(f + 48, &cur_term, 4);
	uint64_t last = L.last;
	memcpy(f + 52, &last, 6);
	if (send(rsock, f, sizeof f, MSG_DONTWAIT) < 0 && errno != EAGAIN) fprintf(stderr, "raw send: %s\n", strerror(errno));
}

/* the leader's hardware APPENDs that reach our kernel while our hardware is off (5.3) */
static void watch_hw_appends(void)
{
	uint8_t f[256];
	ssize_t n;
	while ((n = recv(rsock, f, sizeof f, MSG_DONTWAIT)) >= 64) {
		if (mode == M_HW || out || f[42] != 0x57 || f[43] != WVR_T_APPEND || f[45] != rank_of(o.node)) continue;
		int src = node_of_rank(f[44]);
		uint32_t t;
		memcpy(&t, f + 48, 4);
		if (src < 0 || src == o.node || t < cur_term) continue;
		if (t > cur_term) step_down(t, "hardware append");
		if (role == LEADER) continue;
		leader_id = src;
		uint64_t now = clk();
		if (now - last_hw_reject < 1000000ull) continue;
		if (!n_hw_rejects_sent || now - last_hw_reject > 100000000ull)
			event("hw_append_rejected from=%d term=%u our_last=%" PRIu64, src, t, L.last);
		last_hw_reject = now;
		n_hw_rejects_sent++;
		send_hw_reject(src);
	}
}


/* every message that has arrived whole on the peers' streams, and new streams */
static void receive_all(void)
{
	int fd;
	if (rsock >= 0) watch_hw_appends();
	while ((fd = accept4(lsock, NULL, NULL, SOCK_NONBLOCK)) >= 0) {
		int big = 16 << 20;
		setsockopt(fd, SOL_SOCKET, SO_RCVBUFFORCE, &big, sizeof big);
		int k = 0;
		while (k < NIN && in[k].fd >= 0) k++;
		if (k == NIN) { close(fd); continue; }
		in[k].fd = fd;
		in[k].len = 0;
	}
	for (int k = 0; k < NIN; k++) {
		if (in[k].fd < 0) continue;
		ssize_t n = recv(in[k].fd, in[k].buf + in[k].len, IBUF_CAP - in[k].len, MSG_DONTWAIT);
		if (n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK)) {
			close(in[k].fd);
			in[k].fd = -1;
			continue;
		}
		if (n > 0) in[k].len += (size_t)n;
		size_t off = 0;
		for (;;) {
			uint32_t l;
			if (in[k].len - off < 4) break;
			memcpy(&l, in[k].buf + off, 4);
			if (l > IBUF_CAP - 4 || l < sizeof(struct rmsg)) { close(in[k].fd); in[k].fd = -1; break; }
			if (in[k].len - off < 4 + l) break;
			on_message((const struct rmsg *)(in[k].buf + off + 4), in[k].buf + off + 4 + sizeof(struct rmsg), l - sizeof(struct rmsg));
			off += 4 + l;
		}
		if (in[k].fd >= 0 && off) {
			memmove(in[k].buf, in[k].buf + off, in[k].len - off);
			in[k].len -= off;
		}
	}
	for (int f = 0; f < o.count; f++)
		if (f != o.node && olen[f]) out_flush(f);
}

static void send_msg(int dst, uint8_t type, uint8_t flag, uint64_t a, uint64_t b, uint32_t d, uint32_t n,
		     const void *payload, size_t plen)
{
	struct rmsg *m = (struct rmsg *)txbuf;
	*m = (struct rmsg){ .type = type, .src = (uint8_t)o.node, .flag = flag, .term = cur_term, .a = a, .b = b, .d = d, .n = n };
	if (plen) memcpy(txbuf + sizeof *m, payload, plen);
	send_to(dst, txbuf, sizeof *m + plen);
}

/* ---- the hardware, off and on */
static void hw_regs_wait(uint32_t mask, uint32_t want, const char *what)
{
	uint64_t t0 = clk();
	while ((wvr_rd(&dev, WVR_REG_STATUS) & mask) != want)
		if (clk() - t0 > 1000000000ull) die("timeout waiting for %s (status 0x%x)", what, wvr_rd(&dev, WVR_REG_STATUS));
}

static void pend_push(struct req r)
{
	if (pend_head - pend_tail >= PENDING_MAX) { sw_dropped++; return; }
	pend[pend_head++ % PENDING_MAX] = r;
}

/* Disable the hardware and take everything over in software: the host log read to its end (every
 * entry it appended is in the software log), the proposal ring's requests the FPGA had not taken
 * into the software path, the ring flushed; the producer posts into the software path from now on. */
static void hw_off(const char *why)
{
	if (mode != M_HW) return;
	producer_hold();
	uint32_t ctl = wvr_rd(&dev, WVR_REG_CONTROL);
	/* the hardware's live state as it was (lastLogIndex / lastLogTerm read live while enabled) */
	uint32_t live_node = wvr_rd(&dev, WVR_REG_NODE), live_term = wvr_rd(&dev, WVR_REG_TERM), live_lt = wvr_rd(&dev, WVR_REG_LAST_TERM);
	uint64_t live_li = wvr_rd64(&dev, WVR_REG_LAST_INDEX);
	wvr_wr(&dev, WVR_REG_CONTROL, ctl & ~WVR_CTL_ENABLE);
	hw_regs_wait(WVR_ST_IDLE, WVR_ST_IDLE, "the host log to go idle");
	uint64_t written = wvr_rd(&dev, WVR_REG_LOG_PRODUCER);
	uint64_t t0 = clk();
	while ((uint32_t)__atomic_load_n(&cons_msgs, __ATOMIC_ACQUIRE) != (uint32_t)written)
		if (clk() - t0 > 1000000000ull) die("the consumer did not reach the host log's end (%" PRIu64 " / %" PRIu64 ")", cons_msgs, written);
	while (__atomic_load_n(&log_copied, __ATOMIC_ACQUIRE) != L.last)
		if (clk() - t0 > 1000000000ull) die("the copier did not reach the log's end (%" PRIu64 " / %" PRIu64 ")", log_copied, L.last);
	__atomic_store_n(&mode, M_SW, __ATOMIC_SEQ_CST);
	while (__atomic_load_n(&cons_active, __ATOMIC_SEQ_CST) || __atomic_load_n(&copy_active, __ATOMIC_SEQ_CST)) ;
	/* the requests the FPGA had not consumed: those it had fetched but not appended (or forwarded)
	 * are in its request buffer, which the next enable clears, so they are taken from the ring too */
	uint32_t c = wvr_rd(&dev, WVR_REG_PROP_CONSUMER), moved = 0;
	for (uint32_t i = c; i != ring_prod; i++) {
		uint64_t hdr[2];
		memcpy(hdr, wvr_prop_entry(&dev, i) + 64, sizeof hdr);
		if ((hdr[0] >> 56) != NOOP_HB) pend_push((struct req){ hdr[0], hdr[1] }), moved++;
	}
	wvr_wr(&dev, WVR_REG_CONTROL, (ctl & ~WVR_CTL_ENABLE) | WVR_CTL_PROP_FLUSH);
	hw_regs_wait(WVR_ST_PROP_PENDING, 0, "the proposal flush");
	if (wvr_rd(&dev, WVR_REG_PROP_CONSUMER) != ring_prod)
		die("proposal ring after the flush: consumer %u producer %u", wvr_rd(&dev, WVR_REG_PROP_CONSUMER), ring_prod);
	prod_target = M_SW;
	commit = applied;
	cur_desc_ts = 0;                             /* the Raft thread applies from here on: no descriptor */
	producer_release();
	memset((void *)dev.cpl, 0, dev.info.cpl_ring_bytes);   /* ready for the next enable (hw_on) */
	memset((void *)dev.log, 0, dev.info.log_ring_bytes);
	n_hw_off++;
	counters_period_end();
	event("hw_off why=%s term=%u role=%s last=%" PRIu64 " last_term=%u applied=%" PRIu64 " moved=%u hw: node=0x%08x term=%u last=%" PRIu64 " last_term=%u ctl=0x%x",
	      why, cur_term, role_name[role], L.last, last_term(), applied, moved, live_node, live_term, live_li, live_lt, ctl);
}

/* Load the registers from the software state and enable the hardware (5.3). The software path's
 * requests not yet appended (leader) or forwarded (follower) go into the proposal ring first. */
static void hw_on(int as_leader, int leader)
{
	producer_hold();
	uint64_t h = __atomic_load_n(&sq_head, __ATOMIC_ACQUIRE);
	while (sq_tail != h) pend_push(sq[sq_tail % SQN]), __atomic_store_n(&sq_tail, sq_tail + 1, __ATOMIC_RELEASE);
	wvr_wr(&dev, WVR_REG_CONTROL, as_leader ? WVR_CTL_LEADER : 0);
	/* the members numbered 0..M-1 (the hardware sends to "all but itself" by these ids) */
	uint32_t mem = members();
	wvr_wr(&dev, WVR_REG_NODE, rank_of(o.node) | (__builtin_popcount(mem) << 8) | (rank_of(leader) << 16) | (quorum_of(mem) << 24));
	for (int i = 0; i < o.count; i++)
		if (mem >> i & 1) {
			wvr_wr(&dev, WVR_REG_PEER_MAC(rank_of(i)), (uint32_t)o.mac[i]);
			wvr_wr(&dev, WVR_REG_PEER_MAC(rank_of(i)) + 4, (uint32_t)(o.mac[i] >> 32));
		}
	wvr_wr(&dev, WVR_REG_TERM, cur_term);
	wvr_wr(&dev, WVR_REG_LAST_TERM, last_term());
	wvr_wr64(&dev, WVR_REG_LAST_INDEX, L.last);
	wvr_wr64(&dev, WVR_REG_COMMIT, as_leader ? commit : 0);
	/* enabling restarts the host log at slot 0 and sequence 0 (wvr_mcdma): old descriptors carry the
	 * sequence numbers the new ones will, so both rings were zeroed when the hardware last went off
	 * (hw_off, configure_hw), and the cursors are reset here. Zeroing them here (until 2026-10-15) took a
	 * follower ~1 ms after a RequestVoteFPGA; the leader, enabled after the first follower's reply, sent
	 * the slower one APPENDs it dropped, its retransmission request brought back the term's first entry
	 * and Figure 4's term check rejected it: an election, the same race again, dozens of times */
	wvr_wr(&dev, WVR_REG_LOG_CONSUMER, 0);
	wvr_wr(&dev, WVR_REG_CPL_CONSUMER, 0);
	dev.cpl_seq = dev.msg_seq = 0;
	cons_msgs = 0;
	const uint32_t depth = 1u << dev.info.prop_depth_log2;
	uint32_t c = wvr_rd(&dev, WVR_REG_PROP_CONSUMER), moved = 0;
	while (pend_tail != pend_head) {
		struct req r = pend[pend_tail++ % PENDING_MAX];
		if ((uint32_t)(ring_prod - c) >= depth) { sw_dropped++; continue; }
		post_ring(r.tag, r.due, 0);
		moved++;
	}
	is_leader_hw = as_leader;
	last_heard = clk();
	last_post = clk();
	__atomic_store_n(&mode, M_HW, __ATOMIC_RELEASE);
	prod_target = M_HW;
	for (int k = 0; k < WVR_CNT_COUNT; k++) cnt_base[k] = wvr_rd(&dev, WVR_REG_CNT(k));
	wvr_wr(&dev, WVR_REG_CONTROL, (as_leader ? WVR_CTL_LEADER : 0) | WVR_CTL_ENABLE);
	__atomic_thread_fence(__ATOMIC_RELEASE);
	wvr_wr(&dev, WVR_REG_PROP_PRODUCER, ring_prod);
	producer_release();
	n_hw_on++;
	event("hw_on as=%s leader=%d term=%u last=%" PRIu64 " last_term=%u commit=%" PRIu64 " moved=%u members=0x%x",
	      as_leader ? "leader" : "follower", leader, cur_term, L.last, last_term(), as_leader ? commit : applied, moved, mem);
}

static void step_down(uint32_t term, const char *why)
{
	if (mode == M_HW) hw_off(why);
	if (term > cur_term) {
		cur_term = term;
		voted_for = -1;
		persist();
	}
	if (role != FOLLOWER) event("step_down why=%s term=%u was=%s", why, cur_term, role_name[role]);
	/* the election timer restarts only on an AppendEntries from the leader or a granted vote (Raft,
	 * 5.2); a leader had none running */
	if (role == LEADER) election_deadline = clk() + rand_election();
	role = FOLLOWER;
	rvf = 0;
	prep_hw = 0;
}

static void start_election(int fpga, const char *why)
{
	if (!in_cfg(o.node)) return;                 /* a removed replica never campaigns */
	if (mode == M_HW) hw_off(why);
	role = CANDIDATE;
	cur_term++;
	voted_for = o.node;
	persist();
	votes = 1u << o.node;
	rvf = fpga;
	leader_id = -1;
	n_elections++;
	election_deadline = clk() + rand_election();
	event("election why=%s term=%u fpga=%d last=%" PRIu64 " last_term=%u", why, cur_term, fpga, L.last, last_term());
	rvf_asked = 0;
	rvf_quorum_t = 0;
	for (int i = 0; i < o.count; i++)
		if (i != o.node && in_cfg(i)) {
			send_msg(i, RV, (uint8_t)fpga, L.last, 0, last_term(), 0, NULL, 0);
			rvf_asked |= 1u << i;
		}
}

static void become_leader(void)
{
	uint64_t now = clk();
	role = LEADER;
	leader_id = o.node;
	event("leader term=%u fpga=%d last=%" PRIu64 " votes=0x%x", cur_term, rvf, L.last, votes);
	if (rvf) {                         /* RequestVoteFPGA won: the hardware takes over (5.3) */
		rvf = 0;
		prep_hw = 0;
		hw_on(1, o.node);
		return;
	}
	for (int i = 0; i < o.count; i++) {
		next_idx[i] = L.last + 1;
		match_idx[i] = 0;
		nflight[i] = 0;
		replicating[i] = 0;
		last_sent[i] = 0;
		last_progress[i] = now;
		last_reply[i] = (votes >> i & 1) ? now : 0;
	}
	prep_hw = 0;
	/* the no-op entry of the new term (5.2) */
	uint64_t hdr[2] = { NOOP_LEADER << 56, 0 };
	log_append(L.last + 1, cur_term, (const uint8_t *)hdr, sizeof hdr, -1);
	noop_index = L.last;
}

static int up_to_date(uint64_t idx, uint32_t term)
{
	return term > last_term() || (term == last_term() && idx >= L.last);
}

static void advance_commit(void)
{
	/* the largest index a majority holds (the leader holds L.last), committed if of this term */
	uint64_t m[MAXN];
	int n = 0;
	for (int i = 0; i < o.count; i++)
		if (in_cfg(i)) m[n++] = i == o.node ? L.last : match_idx[i];
	for (int i = 0; i < n; i++)
		for (int j = i + 1; j < n; j++)
			if (m[j] > m[i]) { uint64_t t = m[i]; m[i] = m[j]; m[j] = t; }
	uint64_t c = m[quorum_of(members()) - 1];
	if (c > commit && log_term(c) == cur_term) {
		commit = c;
		apply_to(commit, clk());
	}
}

/* Replication to one follower, as etcd's raft does it: a follower is probed with one AppendEntries at a
 * time until one succeeds, then entries are sent ahead of the replies, up to INFLIGHT batches (next_idx is
 * where the next batch starts, optimistically past what is in flight). A rejection or RTO_NS without any
 * reply sends the leader back to probing from the follower's match. */
static void send_ae(int f, uint64_t now)
{
	uint64_t end = __atomic_load_n(&log_copied, __ATOMIC_ACQUIRE);    /* operations in place (the copier's, hardware on) */
	uint64_t n = end >= next_idx[f] ? end + 1 - next_idx[f] : 0;
	uint64_t maxe = MSG_MAX / (4 + o.op);
	if (n > maxe) n = maxe;
	uint8_t *p = txbuf + sizeof(struct rmsg);
	for (uint64_t i = 0; i < n; i++) {
		uint64_t idx = next_idx[f] + i;
		uint32_t t = log_term(idx);
		memcpy(p, &t, 4);
		memcpy(p + 4, log_op(idx), o.op);
		p += 4 + o.op;
	}
	uint64_t prev = next_idx[f] - 1;
	struct rmsg *m = (struct rmsg *)txbuf;
	*m = (struct rmsg){ .type = AE, .src = (uint8_t)o.node, .term = cur_term, .a = prev, .b = commit, .d = log_term(prev), .n = (uint32_t)n };
	send_to(f, txbuf, (size_t)(p - txbuf));
	ae_bytes += (size_t)(p - txbuf);
	ae_msgs++;
	next_idx[f] += n;
	nflight[f]++;
	last_sent[f] = now;
}

static void replicate(int f, uint64_t now)
{
	if (nflight[f] && now - last_progress[f] >= RTO_NS) {     /* lost, or the follower is gone: probe again */
		next_idx[f] = match_idx[f] + 1;
		nflight[f] = 0;
		replicating[f] = 0;
		last_progress[f] = now;
		n_rto++;
	}
	if (next_idx[f] < L.first) {                 /* behind what the log holds: the snapshot */
		if (nflight[f]) return;
		send_msg(f, IS, 0, L.first - 1, cfg_at(L.first - 1), L.snap_term, 0, NULL, 0);
		n_snapshots_sent++;
		nflight[f] = 1;
		last_sent[f] = now;
		return;
	}
	uint32_t window = replicating[f] ? INFLIGHT : 1;
	while (nflight[f] < window && next_idx[f] <= __atomic_load_n(&log_copied, __ATOMIC_ACQUIRE) && olen[f] - ooff[f] < OBUF_HIGH)
		send_ae(f, now);
	if (!nflight[f] && now - last_sent[f] >= H_NS)             /* nothing to send: the heartbeat */
		send_ae(f, now);
}

static void on_message(const struct rmsg *m, const uint8_t *pl, size_t plen)
{
	uint64_t now = clk();
	int s = m->src;
	if (s >= o.count || s == o.node) return;
	if (m->term > cur_term && m->type != CR) step_down(m->term, "higher term");

	switch (m->type) {
	case RV: {
		int grant = m->term == cur_term && (voted_for < 0 || voted_for == s) && up_to_date(m->a, m->d);
		/* RequestVoteFPGA: only a follower whose log equals the candidate's takes it (5.3) */
		if (m->flag) grant = grant && m->a == L.last && m->d == last_term();
		if (grant) {
			voted_for = s;
			persist();
			election_deadline = now + rand_election();
			if (m->flag) {
				leader_id = s;
				hw_on(0, s);
			}
		}
		send_msg(s, RVR, (uint8_t)grant, 0, 0, 0, 0, NULL, 0);
		break;
	}
	case RVR:
		if (role == CANDIDATE && m->term == cur_term && m->flag) {
			votes |= 1u << s;
			last_reply[s] = now;
			if (__builtin_popcount(votes & members()) >= quorum_of(members())) {
				if (!rvf || (votes & rvf_asked) == rvf_asked) become_leader();
				else if (!rvf_quorum_t) rvf_quorum_t = now;    /* RVF: wait a little for the others */
			}
		}
		break;
	case AE: {
		if (m->term < cur_term) { send_msg(s, AER, 0, L.last, m->a, 0, 0, NULL, 0); break; }
		if (role != FOLLOWER || mode == M_HW) step_down(m->term, "append from a leader");
		leader_id = s;
		election_deadline = now + rand_election();
		uint64_t prev = m->a;
		uint32_t n = m->n;
		const uint8_t *e = pl;
		if (plen < (size_t)n * (4 + o.op)) break;
		/* entries the snapshot already covers */
		while (n && prev + 1 < L.first) { prev++; n--; e += 4 + o.op; }
		/* a rejection carries the follower's hint (a) and the prevLogIndex it rejected (b) */
		if (prev < L.first - 1) { send_msg(s, AER, 0, L.last, m->a, 0, 0, NULL, 0); break; }
		if (prev > L.last || log_term(prev) != (prev == m->a ? m->d : log_term(prev))) {
			send_msg(s, AER, 0, prev > L.last ? L.last : prev - 1, m->a, 0, 0, NULL, 0);
			break;
		}
		for (uint32_t i = 0; i < n; i++, e += 4 + o.op) {
			uint64_t idx = prev + 1 + i;
			uint32_t t;
			memcpy(&t, e, 4);
			if (idx <= L.last) {
				if (log_term(idx) == t) continue;
				if (idx <= applied) die("asked to overwrite applied entry %" PRIu64, idx);
				n_truncated += L.last - idx + 1;
				event("truncate from=%" PRIu64 " last=%" PRIu64 " their_term=%u our_term=%u", idx, L.last, t, log_term(idx));
				L.last = log_last_pub = log_copied = idx - 1;
				int before = ncfg;
				while (ncfg && cfg[ncfg - 1].index > L.last) ncfg--;   /* a configuration taken back */
				if (ncfg != before) cfg_changed();
			}
			log_append(idx, t, e + 4, (unsigned)o.op, -1);
		}
		uint64_t match = prev + n;
		if (m->b > commit) {
			commit = m->b < match ? m->b : match;
			apply_to(commit, now);
		}
		send_msg(s, AER, 1, match, 0, 0, 0, NULL, 0);
		break;
	}
	case AER:
		if (role != LEADER || m->term != cur_term) break;
		last_reply[s] = now;
		if (m->flag) {
			if (nflight[s]) nflight[s]--;
			last_progress[s] = now;
			if (m->a > match_idx[s]) match_idx[s] = m->a;
			if (next_idx[s] < match_idx[s] + 1) next_idx[s] = match_idx[s] + 1;
			if (!replicating[s]) {                   /* the probe matched: pipeline from here */
				replicating[s] = 1;
				next_idx[s] = match_idx[s] + 1;
				nflight[s] = 0;
			}
			advance_commit();
		} else {
			/* a rejection of an AppendEntries sent before the leader learnt more is stale */
			if (m->b < match_idx[s]) break;
			uint64_t nx = m->a + 1 < m->b ? m->a + 1 : m->b;   /* the hint, or one before the rejected entry */
			if (nx < match_idx[s] + 1) nx = match_idx[s] + 1;
			if (nx < 1) nx = 1;
			next_idx[s] = nx;
			nflight[s] = 0;
			replicating[s] = 0;
			last_progress[s] = now;
		}
		break;
	case IS:
		if (m->term < cur_term) { send_msg(s, ISR, 0, 0, 0, 0, 0, NULL, 0); break; }
		if (role != FOLLOWER || mode == M_HW) step_down(m->term, "snapshot from a leader");
		leader_id = s;
		election_deadline = now + rand_election();
		n_snapshots_in++;
		if (m->a > L.last || m->a + 1 < L.first || log_term(m->a) != m->d) {
			event("install_snapshot index=%" PRIu64 " term=%u our_last=%" PRIu64, m->a, m->d, L.last);
			L.first = m->a + 1;
			L.last = log_last_pub = log_copied = m->a;
			L.snap_term = m->d;
			base_members = (uint32_t)m->b;            /* the snapshot's configuration */
			ncfg = 0;
			cfg_changed();
			if (applied < m->a) applied = m->a;    /* the application's state is the snapshot's (empty) */
			if (commit < m->a) commit = m->a;
		}
		send_msg(s, ISR, 1, m->a, 0, 0, 0, NULL, 0);
		break;
	case ISR:
		if (role != LEADER || m->term != cur_term) break;
		last_reply[s] = now;
		nflight[s] = 0;
		last_progress[s] = now;
		if (m->flag && m->a > match_idx[s]) match_idx[s] = m->a;
		next_idx[s] = match_idx[s] + 1;
		break;
	case CR:                                     /* a follower's requests, while the hardware is off */
		if (role == LEADER && mode == M_SW) {
			const struct req *r = (const struct req *)pl;
			for (uint32_t i = 0; i < m->n && (i + 1) * sizeof *r <= plen; i++) pend_push(r[i]);
		} else
			sw_dropped += m->n;
		break;
	}
}

/* the leader's software, every pass of the loop while the hardware is off */
static void leader_sw(uint64_t now)
{
	/* new requests: appended in this term, unless the leader is preparing to enable the hardware */
	if (!prep_hw)
		while (pend_tail != pend_head) {
			struct req r = pend[pend_tail++ % PENDING_MAX];
			uint64_t hdr[2] = { r.tag, r.due };
			if (o.kv) {
				log_append(L.last + 1, cur_term, kv_piece_of(r.tag), KV_PIECE_BYTES, -1);
				kv_sw_appended++;
			} else {
				log_append(L.last + 1, cur_term, (const uint8_t *)hdr, sizeof hdr, -1);
			}
			sw_pending_n++;
		}
	for (int f = 0; f < o.count; f++)
		if (f != o.node && (in_cfg(f) || f == learner || (f == removing && match_idx[f] < removing_idx)))
			replicate(f, now);
	if (__builtin_popcount(members()) == 1) advance_commit();
	if (commit < noop_index) return;
	/* view change (6.4): one configuration entry at a time, once the term's no-op is committed */
	uint64_t last_cfg = ncfg ? cfg[ncfg - 1].index : 0;
	if (!prep_hw && commit >= last_cfg) {
		if (pend_remove >= 0 && in_cfg(pend_remove)) {
			uint64_t hdr[2] = { NOOP_CONFIG << 56 | (members() & ~(1u << pend_remove)), 0 };
			removing = pend_remove;
			log_append(L.last + 1, cur_term, (const uint8_t *)hdr, sizeof hdr, -1);
			removing_idx = L.last;
			removing_t = now;
			removed_node = pend_remove;
			pend_remove = -1;
			return;
		}
		if (learner >= 0 && match_idx[learner] >= noop_index) {
			uint64_t hdr[2] = { NOOP_CONFIG << 56 | (members() | 1u << learner), 0 };
			log_append(L.last + 1, cur_term, (const uint8_t *)hdr, sizeof hdr, -1);
			learner = -1;
			return;
		}
	}
	/* the removed replica must hold the configuration without it before the hardware takes over: with the
	 * hardware on, the leader's software sends it nothing more, and a replica that never learnt it was
	 * removed times out and campaigns with the old configuration (seen 2026-10-15). Not waited for once it
	 * has not answered for E. */
	if (removing >= 0 && match_idx[removing] >= removing_idx) {
		event("removed node=%d holds the configuration (index %" PRIu64 ")", removing, removing_idx);
		removing = -1;
	}
	/* "answers": a reply within E, or less than E since the configuration was appended (it may not have
	 * answered anything yet: its vote was not needed) */
	int wait_removed = removing >= 0 && (now - last_reply[removing] <= E_NS || now - removing_t < E_NS);
	if (nohw || pend_remove >= 0 || learner >= 0 || commit < last_cfg || wait_removed) return;
	/* 5.3: the logs of every reachable follower synchronised -> RequestVoteFPGA. Once every follower that
	 * has answered within E holds the new term's no-op, the leader stops appending and waits until each
	 * reachable follower's log equals its own (one that answers only now, e.g. a replica coming back, is
	 * waited for too: the paper synchronises the straggler in software, then enables the hardware).
	 * Tried and dropped (2026-10-15): stopping only when every reachable follower was within one window,
	 * serving requests in software meanwhile. At Synsus F1's load (3.4 M requests/s) the software leader
	 * never let a follower get that close and the hardware stayed off until the load ended. */
	int reachable = 1, synced = 1, all = 1, n = 1, q = quorum_of(members());
	for (int f = 0; f < o.count; f++) {
		if (f == o.node || !in_cfg(f) || now - last_reply[f] > E_NS) continue;
		reachable++;
		if (match_idx[f] >= noop_index) synced++;
		else all = 0;
	}
	if (!prep_hw) {
		if (all && synced >= q) {
			prep_hw = 1;
			event("prepare_hw term=%u last=%" PRIu64 " commit=%" PRIu64 " reachable=%d", cur_term, L.last, commit, reachable);
		}
		return;
	}
	all = 1;
	for (int f = 0; f < o.count; f++) {
		if (f == o.node || !in_cfg(f) || now - last_reply[f] > E_NS) continue;
		if (match_idx[f] != L.last) all = 0;
		else n++;
	}
	if (all && commit == L.last && n >= q) start_election(1, "enable_hw");
}

static void follower_sw(void)
{
	if (leader_id < 0 || pend_tail == pend_head) return;
	uint32_t maxr = MSG_MAX / sizeof(struct req), n = 0;
	struct req *r = (struct req *)(txbuf + sizeof(struct rmsg));
	while (pend_tail != pend_head && n < maxr) r[n++] = pend[pend_tail++ % PENDING_MAX];
	struct rmsg *m = (struct rmsg *)txbuf;
	*m = (struct rmsg){ .type = CR, .src = (uint8_t)o.node, .term = cur_term, .n = n };
	send_to(leader_id, txbuf, sizeof *m + n * sizeof *r);
}

static void open_sockets(void)
{
	char p[256];
	if (strcmp(o.netns, "-")) {
		snprintf(p, sizeof p, "/var/run/netns/%s", o.netns);
		int nfd = open(p, O_RDONLY);
		if (nfd < 0) die("%s: %s", p, strerror(errno));
		if (setns(nfd, CLONE_NEWNET)) die("setns %s: %s", o.netns, strerror(errno));   /* this thread's sockets */
		close(nfd);
	}
	if (!nohw) {
		struct if_nameindex *ifs = if_nameindex(), *i;
		for (i = ifs; i && i->if_index; i++)
			if (strcmp(i->if_name, "lo")) { rifindex = (int)i->if_index; break; }
		if (ifs) if_freenameindex(ifs);
		if (!rifindex) die("no interface in %s", o.netns);
		rsock = socket(AF_PACKET, SOCK_RAW | SOCK_NONBLOCK, htons(0x0800));
		if (rsock < 0) die("raw socket: %s", strerror(errno));
		/* IPv4 / UDP / destination port 5555 (the hardware's frames, no IP options), first 128 bytes */
		struct sock_filter code[] = {
			{ 0x28, 0, 0, 12 }, { 0x15, 0, 5, 0x0800 }, { 0x30, 0, 0, 23 }, { 0x15, 0, 3, 17 },
			{ 0x28, 0, 0, 36 }, { 0x15, 0, 1, 5555 }, { 0x06, 0, 0, 128 }, { 0x06, 0, 0, 0 } };
		struct sock_fprog prog = { .len = sizeof code / sizeof code[0], .filter = code };
		if (setsockopt(rsock, SOL_SOCKET, SO_ATTACH_FILTER, &prog, sizeof prog)) die("SO_ATTACH_FILTER: %s", strerror(errno));
		struct sockaddr_ll ll = { .sll_family = AF_PACKET, .sll_protocol = htons(0x0800), .sll_ifindex = rifindex };
		if (bind(rsock, (struct sockaddr *)&ll, sizeof ll)) die("bind raw: %s", strerror(errno));
	}
	if (o.ctl_netns) {      /* the TCP sockets from here on, this thread's later connects included, live on p2 */
		snprintf(p, sizeof p, "/var/run/netns/%s", o.ctl_netns);
		int nfd = open(p, O_RDONLY);
		if (nfd < 0) die("%s: %s", p, strerror(errno));
		if (setns(nfd, CLONE_NEWNET)) die("setns %s: %s", o.ctl_netns, strerror(errno));
		close(nfd);
		memcpy(o.ip, o.ctl_ip, sizeof o.ip);
	}
	lsock = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
	if (lsock < 0) die("socket: %s", strerror(errno));
	int one = 1;
	setsockopt(lsock, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(RAFT_PORT), .sin_addr.s_addr = o.ip[o.node] };
	if (bind(lsock, (struct sockaddr *)&a, sizeof a)) die("bind %s:%d: %s", inet_ntoa(a.sin_addr), RAFT_PORT, strerror(errno));
	if (listen(lsock, 16)) die("listen: %s", strerror(errno));
	for (int k = 0; k < NIN; k++) {
		in[k].fd = -1;
		in[k].buf = malloc(IBUF_CAP);
	}
	for (int f = 0; f < o.count; f++) obuf[f] = malloc(OBUF_CAP);
}

static void *raft(void *arg)
{
	(void)arg;
	pin(o.cpu[2]);
	open_sockets();
	int was_hw = 0;
	uint64_t halted_at = 0;
	uint64_t halt_t = o.halt_at >= 0 ? t_start + (uint64_t)(o.halt_at * 1e9) : 0;
	uint64_t resume_t = o.resume_at >= 0 ? t_start + (uint64_t)(o.resume_at * 1e9) : 0;
	uint64_t seen_reject = 0, seen_halt = 0, seen_heard = 0;
	uint64_t leave_t = o.leave_at >= 0 ? t_start + (uint64_t)(o.leave_at * 1e9) : 0;
	uint64_t rejoin_t = o.rejoin_at >= 0 ? t_start + (uint64_t)(o.rejoin_at * 1e9) : 0;
	/* --prefer-leader: which replica leads decides which host's consumer the measurement runs on (an
	 * EPYC leader, S6, held 3.6 M requests/s where a Xeon one holds 3.9 M); the first election
	 * only, every later one is Raft's own (the processes start within ~0.5 s of each other) */
	election_deadline = clk() + rand_election() + (o.prefer >= 0 && o.prefer != o.node ? 1000000000ull : 0);
	event("start term=%u node=%d count=%d election_ms=%.1f heartbeat_ms=%.1f", cur_term, o.node, o.count, o.election_ms, o.heartbeat_ms);
	for (;;) {
		uint64_t now = clk();
		if (now >= t_stop) break;
		/* the failure test (6.4): halted, the replica does nothing; resumed, it goes on as it was */
		if (halt_t && !halted && now >= halt_t && o.halt_if) {
			int victim = o.halt_if == 1 ? role == LEADER
				   : role == FOLLOWER && leader_id >= 0 && o.node == (leader_id == 0 ? 1 : 0);
			if (!victim) {
				event("halt_skipped role=%s term=%u leader=%d (--halt-if %s)", role_name[role], cur_term, leader_id,
				      o.halt_if == 1 ? "leader" : "follower");
				halt_t = resume_t = 0;
			}
		}
		if (halt_t && !halted && now >= halt_t) {
			halted_at = now;
			was_hw = mode == M_HW;
			if (was_hw) hw_off("halt");
			halted = 1;
			halt_t = 0;
			event("halted role=%s term=%u hw=%d", role_name[role], cur_term, was_hw);
		}
		if (halted) {
			/* frozen: nothing is read (the kernel buffers fill and the senders' streams back up) */
			if (resume_t && now >= resume_t) {
				halted = 0;
				resume_t = 0;
				/* a frozen machine's timers go on from where they stopped */
				election_deadline += now - halted_at;
				event("resumed role=%s term=%u hw=%d", role_name[role], cur_term, was_hw);
				if (was_hw) hw_on(role == LEADER, leader_id < 0 ? o.node : leader_id);
				seen_reject = ev_reject;
				seen_halt = ev_halt;
			}
			continue;
		}
		receive_all();
		now = clk();
		if (!solo_decided && now >= t_start) {       /* --solo: the leader now makes the requests */
			proposer = !o.solo || role == LEADER;
			__atomic_store_n(&solo_decided, 1, __ATOMIC_RELEASE);
			event("schedule_start role=%s proposer=%d", role_name[role], proposer);
		}
		/* view change (6.4): the leader acts, the others ignore the times */
		if (leave_t && now >= leave_t) {
			leave_t = 0;
			if (role == LEADER) {
				for (int f = 0; f < o.count && pend_remove < 0; f++)
					if (f != o.node && in_cfg(f)) pend_remove = f;
				event("leave node=%d term=%u (view change: remove it)", pend_remove, cur_term);
				if (mode == M_HW) start_election(0, "view_change");
			}
		}
		if (rejoin_t && now >= rejoin_t) {
			rejoin_t = 0;
			if (role == LEADER && removed_node >= 0 && !in_cfg(removed_node)) {
				learner = removed_node;
				event("rejoin node=%d term=%u (view change: add it back)", learner, cur_term);
				next_idx[learner] = L.last + 1;
				match_idx[learner] = 0;
				nflight[learner] = 0;
				replicating[learner] = 0;
				last_progress[learner] = now;
				if (mode == M_HW) start_election(0, "view_change");
			}
		}
		if (mode == M_HW) {
			if (role == LEADER) {
				uint64_t rj = __atomic_load_n(&ev_reject, __ATOMIC_ACQUIRE), hl = __atomic_load_n(&ev_halt, __ATOMIC_ACQUIRE);
				if (hl != seen_halt || rj != seen_reject) {
					const char *why = hl != seen_halt ? (ev_fault == 1 ? "hw_halt_term" : "hw_halt_retx") : "append_reject";
					seen_reject = rj;
					seen_halt = hl;
					start_election(0, why);
				} else if (now - last_post >= H_NS)
					hb_req = 1;
			} else {
				uint64_t lh = last_heard;
				if (lh != seen_heard) {             /* an ENTRY arrived: the timer starts again */
					seen_heard = lh;
					election_deadline = lh + rand_election();
				}
				if (now >= election_deadline) start_election(0, "leader_silent");
			}
			continue;
		}
		/* the hardware is off: requests made since go through the software. Taken from the producer's
		 * queue only while fewer than its size wait here, so a replica holds at most that many of its
		 * own (the admission bound of the ring); a leader also holds the followers' */
		uint64_t h = __atomic_load_n(&sq_head, __ATOMIC_ACQUIRE);
		while (sq_tail != h && pend_head - pend_tail < SQN)
			pend_push(sq[sq_tail % SQN]), __atomic_store_n(&sq_tail, sq_tail + 1, __ATOMIC_RELEASE);
		switch (role) {
		case FOLLOWER:
			if (now >= election_deadline) start_election(0, "timeout");
			else follower_sw();
			break;
		case CANDIDATE:
			if (rvf && rvf_quorum_t && now - rvf_quorum_t >= RVF_WAIT_NS) become_leader();
			else if (now >= election_deadline) start_election(0, rvf ? "enable_hw_failed" : "split_vote");
			break;
		case LEADER:
			leader_sw(now);
			break;
		}
	}
	if (mode == M_HW) hw_off("end");
	event("end term=%u role=%s last=%" PRIu64 " applied=%" PRIu64, cur_term, role_name[role], L.last, applied);
	return NULL;
}

/* ---------------------------------------------------------------- setup */
static uint64_t parse_mac(const char *s)
{
	unsigned b[6];
	if (sscanf(s, "%x:%x:%x:%x:%x:%x", &b[0], &b[1], &b[2], &b[3], &b[4], &b[5]) != 6) die("bad MAC %s", s);
	return ((uint64_t)b[0] << 40) | ((uint64_t)b[1] << 32) | ((uint64_t)b[2] << 24) | (b[3] << 16) | (b[4] << 8) | b[5];
}

static void configure_hw(void)
{
	if (o.op < 16 || o.op > WVR_MAX_OP || 64 * wvr_msg_beats(o.op) > 2048) die("--op %d: 16..%d, and a log slot of at most 2048 B", o.op, 1984);
	wvr_wr(&dev, WVR_REG_CONTROL, 0);
	hw_regs_wait(WVR_ST_IDLE, WVR_ST_IDLE, "idle before configuring");
	wvr_wr(&dev, WVR_REG_NODE, o.node | (o.count << 8) | (quorum << 24));
	wvr_wr(&dev, WVR_REG_OP_BYTES, o.op);
	wvr_wr(&dev, WVR_REG_SRC_MAC_HI, (uint32_t)(o.mac[o.node] >> 32));
	wvr_wr(&dev, WVR_REG_SRC_MAC_LO, (uint32_t)o.mac[o.node]);
	for (int k = 0; k < o.count; k++) {
		wvr_wr(&dev, WVR_REG_PEER_MAC(k), (uint32_t)o.mac[k]);
		wvr_wr(&dev, WVR_REG_PEER_MAC(k) + 4, (uint32_t)(o.mac[k] >> 32));
	}
	wvr_wr(&dev, WVR_REG_STAGE_SLOTS, WVR_STAGE_BEATS / wvr_msg_beats(o.op));
	unsigned retx_all = wvr_retx_beats(&dev);
	unsigned retx_beats = o.retx_kb > 0 && (unsigned)o.retx_kb * 16 < retx_all ? (unsigned)o.retx_kb * 16 : retx_all;
	printf("retransmission buffer: %u of %u KiB\n", retx_beats / 16, retx_all / 16);
	wvr_wr(&dev, WVR_REG_RETX_SLOTS, retx_beats / wvr_frame_beats(o.op));
	wvr_wr(&dev, WVR_REG_BATCH, o.batch);
	wvr_wr(&dev, WVR_REG_BATCH_TIMEOUT, (uint32_t)(o.batch_timeout_ns / 4));
	dev.msg_bytes = 64 * wvr_msg_beats(o.op);
	wvr_wr(&dev, WVR_REG_CONTROL, WVR_CTL_PROP_FLUSH);
	hw_regs_wait(WVR_ST_PROP_PENDING, 0, "the proposal flush");
	ring_prod = wvr_rd(&dev, WVR_REG_PROP_PRODUCER);
	if (wvr_rd(&dev, WVR_REG_PROP_CONSUMER) != ring_prod) die("proposal ring not empty after the flush");
	memset((void *)dev.cpl, 0, dev.info.cpl_ring_bytes);   /* the first enable's host log (hw_on) */
	memset((void *)dev.log, 0, dev.info.log_ring_bytes);
}

static void write_outputs(void)
{
	char p[512];
	snprintf(p, sizeof p, "%s.tl", o.out);
	FILE *f = fopen(p, "w");
	if (f) {
		fprintf(f, "# bin_ns %" PRIu64 "\n# bin offered rejected skipped own_committed log_applied own_lat_max_us own_lat_mean_us\n", TL_NS);
		uint32_t last = 0;
		for (uint32_t b = 0; b < TLN; b++)
			if (tl_off[b] || tl_own[b] || tl_log[b] || tl_skip[b]) last = b;
		for (uint32_t b = 0; b <= last; b++)
			fprintf(f, "%u %u %u %u %u %u %.2f %.2f\n", b, tl_off[b], tl_rej[b], tl_skip[b], tl_own[b], tl_log[b],
				tl_latmax[b] / 1e3, tl_own[b] ? tl_latsum[b] / 1e3 / tl_own[b] : 0.0);
		fclose(f);
	}
	snprintf(p, sizeof p, "%s.hist", o.out);
	f = fopen(p, "w");
	if (f) {
		fprintf(f, "# latency histogram, ns: bin_lo count (bins of %d ns)\n", HB);
		for (int i = 0; i < HN; i++) if (h_lat->b[i]) fprintf(f, "%d %" PRIu64 "\n", i * HB, h_lat->b[i]);
		fprintf(f, "# over %" PRIu64 " max %" PRIu64 " n %" PRIu64 "\n", h_lat->over, h_lat->max, h_lat->n);
		fclose(f);
	}
}

static double hq(const struct hist *h, double q)
{
	uint64_t want = (uint64_t)ceil(q * h->n), seen = 0;
	if (!h->n) return 0;
	for (int i = 0; i < HN; i++) if ((seen += h->b[i]) >= want) return (i + 0.5) * HB / 1e3;
	return h->max / 1e3;
}

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "dev", 1, 0, 'd' }, { "node", 1, 0, 'n' }, { "count", 1, 0, 'N' }, { "op", 1, 0, 'p' },
		{ "macs", 1, 0, 'm' }, { "ips", 1, 0, 'I' }, { "netns", 1, 0, 'S' }, { "ctl-netns", 1, 0, 1009 }, { "ctl-ips", 1, 0, 1010 }, { "batch", 1, 0, 'B' },
		{ "batch-timeout-ns", 1, 0, 'T' }, { "interval-ns", 1, 0, 'i' }, { "seconds", 1, 0, 's' },
		{ "start-in-ms", 1, 0, 'a' }, { "start-phc", 1, 0, 'A' }, { "election-ms", 1, 0, 'E' },
		{ "heartbeat-ms", 1, 0, 'H' }, { "halt-at", 1, 0, 'h' }, { "resume-at", 1, 0, 'r' },
		{ "cores", 1, 0, 'c' }, { "out", 1, 0, 'o' }, { "state-dir", 1, 0, 'D' }, { "halt-if", 1, 0, 'L' },
		{ "leave-at", 1, 0, 'v' }, { "rejoin-at", 1, 0, 'j' }, { "solo", 0, 0, 'O' }, { "prefer-leader", 1, 0, 'R' },
		{ "tl-us", 1, 0, 'U' }, { "kv", 0, 0, 1000 }, { "kv-parts", 1, 0, 1001 }, { "kv-keys", 1, 0, 1002 },
		{ "kv-zipf", 1, 0, 1003 }, { "kv-read-pct", 1, 0, 1004 }, { "kv-cores", 1, 0, 1005 },
		{ "kv-piece-rate", 1, 0, 1006 }, { "kv-hist", 1, 0, 1007 }, { "kv-digest", 1, 0, 1008 }, { "retx-kb", 1, 0, 1011 }, { 0 } };
	int c;
	char *tok;
	for (int i = 0; i < KV_MAX_PARTS; i++)
		o.kvo.cores[i] = -1;
	while ((c = getopt_long(argc, argv, "", lo, NULL)) != -1) {
		switch (c) {
		case 'd': o.dev = optarg; break;
		case 'n': o.node = atoi(optarg); break;
		case 'N': o.count = atoi(optarg); break;
		case 'p': o.op = atoi(optarg); break;
		case 'm': for (tok = strtok(optarg, ","); tok && o.nmac < MAXN; tok = strtok(NULL, ",")) o.mac[o.nmac++] = parse_mac(tok); break;
		case 'I': for (tok = strtok(optarg, ","); tok && o.nip < MAXN; tok = strtok(NULL, ",")) o.ip[o.nip++] = inet_addr(tok); break;
		case 'S': o.netns = optarg; break;
		case 1009: o.ctl_netns = optarg; break;
		case 1010: for (tok = strtok(optarg, ","); tok && o.nctl_ip < MAXN; tok = strtok(NULL, ",")) o.ctl_ip[o.nctl_ip++] = inet_addr(tok); break;
		case 'B': o.batch = atoi(optarg); break;
		case 'T': o.batch_timeout_ns = atof(optarg); break;
		case 'i': o.interval_ns = atof(optarg); break;
		case 's': o.seconds = atof(optarg); break;
		case 'a': o.start_in_ms = atof(optarg); break;
		case 'A': o.start_phc = strtoull(optarg, NULL, 0); break;
		case 'E': o.election_ms = atof(optarg); break;
		case 'H': o.heartbeat_ms = atof(optarg); break;
		case 'h': o.halt_at = atof(optarg); break;
		case 'r': o.resume_at = atof(optarg); break;
		case 'c': sscanf(optarg, "%d,%d,%d,%d", &o.cpu[0], &o.cpu[1], &o.cpu[2], &o.cpu[3]); break;
		case 'o': o.out = optarg; break;
		case 'D': o.state_dir = optarg; break;
		case 'v': o.leave_at = atof(optarg); break;
		case 'O': o.solo = 1; break;
		case 'R': o.prefer = atoi(optarg); break;
		case 'j': o.rejoin_at = atof(optarg); break;
		case 'U': o.tl_us = atof(optarg); break;
		case 1000: o.kv = 1; break;
		case 1001: o.kvo.parts = atoi(optarg); break;
		case 1002: o.kvo.keys = strtoull(optarg, NULL, 0); break;
		case 1003: o.kvo.zipf = atof(optarg); break;
		case 1004: o.kvo.read_pct = atoi(optarg); break;
		case 1005: { int i = 0; for (tok = strtok(optarg, ","); tok && i < KV_MAX_PARTS; tok = strtok(NULL, ",")) o.kvo.cores[i++] = atoi(tok); } break;
		case 1006: o.kv_piece_rate = atof(optarg); break;
		case 1007: o.kv_hist = optarg; break;
		case 1008: o.kv_digest = optarg; break;
		case 1011: o.retx_kb = atoi(optarg); break;
		case 'L': o.halt_if = !strcmp(optarg, "leader") ? 1 : !strcmp(optarg, "follower") ? 2 : 0;
			  if (!o.halt_if) die("--halt-if leader|follower");
			  break;
		default: die("see the header of wvr_raft.c");
		}
	}
	if (o.node < 0 || o.node >= o.count || o.count > MAXN || o.nmac != o.count || o.nip != o.count || !o.netns || !o.out
	    || (!o.ctl_netns != !o.nctl_ip) || (o.ctl_netns && o.nctl_ip != o.count))
		die("needs --node < --count, --macs and --ips with --count entries, --netns, --out");
	quorum = o.count / 2 + 1;
	base_members = (1u << o.count) - 1;          /* every replica, until a configuration entry says otherwise */
	E_NS = (uint64_t)(o.election_ms * 1e6);
	H_NS = (uint64_t)(o.heartbeat_ms * 1e6);
	nohw = !strcmp(o.dev, "none");
	char phc[64] = "CLOCK_MONOTONIC_RAW";
	static volatile sig_atomic_t clock_stop;
	pthread_t tclk, tp, tc, tr, tx;
	if (nohw) {
		synsus_clock_cur = (struct synsus_clock_model){ 0, 0, 1.0 };     /* clk() = CLOCK_MONOTONIC_RAW */
		dev.info.prop_depth_log2 = 8;
	} else {
		int ret = wvr_open(&dev, o.dev);
		if (ret) die("%s: %s", o.dev, strerror(-ret));
		if (dev.info.numa_node >= 0) {
			unsigned long mask = 1ul << dev.info.numa_node;
			if (set_mempolicy(MPOL_BIND, &mask, 8 * sizeof mask + 1)) perror("set_mempolicy");
		}
		if (wvr_phc_path(o.dev, phc, sizeof phc)) die("no PHC behind %s", o.dev);
		synsus_clock_open(phc);
		pthread_create(&tclk, NULL, synsus_clock_thread, (void *)&clock_stop);
	}

	OPS = (o.op + 63) & ~63u;
	/* populated and locked up front: with MAP_NORESERVE every new page of the log was a fault in the consumer
	 * (one per ~4 entries); at 3.4 M entries/s it fell behind, the host log filled (rx_no_room), the NIC
	 * dropped APPENDs and the retransmissions ran past the leader's buffer: a hardware halt, an election, the
	 * same again after every enable (2026-10-15) */
	L.term = mmap(NULL, LOG_CAP * 4, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | (nohw ? MAP_NORESERVE : MAP_POPULATE), -1, 0);
	L.op = mmap(NULL, LOG_CAP * OPS, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | (nohw ? MAP_NORESERVE : MAP_POPULATE), -1, 0);
	h_lat = mmap(NULL, sizeof *h_lat, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	L.hdr = mmap(NULL, LOG_CAP * 24, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | (nohw ? MAP_NORESERVE : MAP_POPULATE), -1, 0);
	L.src = mmap(NULL, LOG_CAP * 4, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | (nohw ? MAP_NORESERVE : MAP_POPULATE), -1, 0);
	if (L.term == MAP_FAILED || L.op == MAP_FAILED || L.hdr == MAP_FAILED || L.src == MAP_FAILED || h_lat == MAP_FAILED)
		die("mmap: %s", strerror(errno));
	SQN = 1u << dev.info.prop_depth_log2;
	sq = calloc(SQN, sizeof *sq);
	pend = calloc(PENDING_MAX, sizeof *pend);
	TL_NS = (uint64_t)(o.tl_us * 1e3);
	if (TL_NS < 1000) die("--tl-us >= 1");
	TLN = (uint32_t)((o.seconds + 30) * 1e9 / TL_NS);
	tl_off = calloc(TLN, 4); tl_rej = calloc(TLN, 4); tl_skip = calloc(TLN, 4);
	tl_own = calloc(TLN, 4); tl_log = calloc(TLN, 4); tl_latmax = calloc(TLN, 4); tl_latsum = calloc(TLN, 8);

	if (!nohw && mlockall(MCL_CURRENT | MCL_FUTURE)) perror("mlockall");
	char p[512];
	snprintf(p, sizeof p, "%s.events", o.out);
	evf = fopen(p, "w");
	if (!evf) die("%s: %s", p, strerror(errno));
	/* a fresh replica: term 0, no vote, an empty log (the state file is rewritten from here on) */
	srand((unsigned)(clk() ^ (uint64_t)o.node * 7919));
	if (!nohw) configure_hw();
	persist();
	t_start = o.start_phc ? o.start_phc : clk() + (uint64_t)(o.start_in_ms * 1e6);
	t_end = t_start + (uint64_t)(o.seconds * 1e9);
	t_stop = t_end + 2000000000ull;
	fprintf(evf, "# node %d of %d, PHC %s, schedule %" PRIu64 " .. %" PRIu64 ", interval %.0f ns, op %d, election %.1f ms, heartbeat %.1f ms\n",
		o.node, o.count, phc, t_start, t_end, o.interval_ns, o.op, o.election_ms, o.heartbeat_ms);
	if (o.kv) {
		if (o.op != KV_PIECE_BYTES) die("--kv needs --op %d", KV_PIECE_BYTES);
		kvp = kv_huge_alloc((size_t)KVP_N * sizeof *kvp);
		o.kvo.node = (uint32_t)o.node;
		o.kvo.seed = 0x5353524b56ull;
		if (o.kv_piece_rate <= 0)            /* the budget: 90 % of Waverunner's measured capacity, 3.897 M requests/s */
			o.kv_piece_rate = 0.9 * 3897000;
		if (!kvp || kv_start(&o.kvo)) die("kv: cannot start the store");
	}
	pthread_create(&tc, NULL, consumer, NULL);
	pthread_create(&tx, NULL, copier, NULL);
	pthread_create(&tp, NULL, producer, NULL);
	pthread_create(&tr, NULL, raft, NULL);
	pthread_join(tr, NULL);
	run_over = 1;
	pthread_join(tp, NULL);
	pthread_join(tc, NULL);
	pthread_join(tx, NULL);
	clock_stop = 1;
	write_outputs();
	printf("SUMMARY mode=wvr-raft node=%d count=%d proposer=%d offered_per_s=%.0f committed_per_s=%.0f sched_late=%" PRIu64
	       " sched_lag_max_us=%.1f op=%d interval_ns=%.0f seconds=%.3f offered=%" PRIu64 " rejected=%" PRIu64
	       " skipped=%" PRIu64 " posted_hw=%" PRIu64 " posted_sw=%" PRIu64 " committed=%" PRIu64 " unseen=%" PRIu64
	       " log_applied=%" PRIu64 " last=%" PRIu64 " term=%u elections=%" PRIu64 " hw_on=%" PRIu64 " hw_off=%" PRIu64
	       " snapshots_sent=%" PRIu64 " snapshots_in=%" PRIu64 " truncated=%" PRIu64 " sw_dropped=%" PRIu64 " out_dropped=%" PRIu64 " hw_rejects_sent=%" PRIu64 " rto=%" PRIu64 " ae_msgs=%" PRIu64 " ae_mb=%.1f hb_posted=%" PRIu64
	       " log_anomaly=%" PRIu64 " mean_us=%.3f p50_us=%.3f p99_us=%.3f p999_us=%.3f max_us=%.3f\n",
	       o.node, o.count, proposer, offered / o.seconds, own_committed / o.seconds, sched_late, lag_max / 1e3,
	       o.op, o.interval_ns, o.seconds, offered, rejected, skipped, posted_hw, posted_sw, own_committed,
	       posted_hw + posted_sw - own_committed, log_applied_n, L.last, cur_term, n_elections, n_hw_on, n_hw_off,
	       n_snapshots_sent, n_snapshots_in, n_truncated, sw_dropped, out_dropped, n_hw_rejects_sent, n_rto, ae_msgs, ae_bytes / 1e6, hb_posted, log_anomaly,
	       h_lat->n ? h_lat->sum / 1e3 / h_lat->n : 0, hq(h_lat, .5), hq(h_lat, .99), hq(h_lat, .999), h_lat->max / 1e3);
	if (nworst) {
		for (int i = 0; i < nworst; i++)
			for (int j = i + 1; j < nworst; j++)
				if (worst[j].l > worst[i].l) { struct worst t = worst[i]; worst[i] = worst[j]; worst[j] = t; }
		printf("PARTS_MAX late_us=%.3f hw_us=%.3f cons_us=%.3f\n", part_max[0] / 1e3, part_max[1] / 1e3, part_max[2] / 1e3);
		for (int i = 0; i < nworst; i++)
			printf("WORST rank=%d lat_us=%.3f late_us=%.3f hw_us=%.3f cons_us=%.3f at_s=%.6f index=%" PRIu64 "\n", i,
			       worst[i].l / 1e3, worst[i].late / 1e3, worst[i].hw / 1e3, worst[i].cons / 1e3, (double)(int64_t)worst[i].at / 1e9, worst[i].idx);
	}
	if (o.kv) {
		kv_entry_drain(100000000ull);
		kv_stop();
		printf("KVSUMMARY mode=wvr-kv node=%d proposer=%d sw_appended=%" PRIu64 " ", o.node, proposer, kv_sw_appended);
		kv_print_fields(stdout, o.seconds);
		printf("\n");
		FILE *f;
		if (o.kv_hist && (f = fopen(o.kv_hist, "w"))) { kv_write_hist(f); fclose(f); }
		if (o.kv_digest && (f = fopen(o.kv_digest, "w"))) { kv_write_digests(f); fclose(f); }
	}
	if (!nohw) {
		printf("COUNTERS");                      /* summed over the hardware periods */
		for (int k = 0; k < WVR_CNT_COUNT; k++) printf(" %s=%" PRIu64, cnt_name[k], cnt_tot[k]);
		printf("\n");
		wvr_wr(&dev, WVR_REG_CONTROL, 0);
		wvr_close(&dev);
	}
	return 0;
}
