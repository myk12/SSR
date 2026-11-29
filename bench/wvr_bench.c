/* wvr-bench - configure, run and measure the Waverunner baseline (mqnic_app_wvr).
 *
 *   wvr-bench [--dev /dev/wvr0] status
 *   wvr-bench [--dev D] configure --node I --count N --leader L --op BYTES
 *             --src-mac M --peer-macs M0,M1,.. [--term T] [--last-index X --last-term Y]
 *             [--batch B --batch-timeout-ns NS]
 *   wvr-bench [--dev D] enable | disable
 *   wvr-bench [--dev D] follow --seconds S [--cores C]
 *   wvr-bench [--dev D] lead --seconds S --interval-ns I [--cores P,C] [--poisson 0|1] [--burst K] [--hist FILE] [--warmup S]
 *             [--full reject|wait] [--solo]
 *
 * lead is the measurement, synsus-bench's own commit latency, and runs on EVERY
 * replica (rev 4, 2026-10-14: the load is spread over the replicas as Synsus's
 * is): an open-loop schedule of requests (Poisson by default), each written
 * into the proposal ring as one entry (zero copy, doorbell by MMIO write,
 * batched when behind schedule). The leader's FPGA appends its own host's
 * requests; a follower's FPGA sends each to the leader in a REQUEST frame
 * (wvr_packet.vh). Every operation starts with {node << 56 | k, due}, so each
 * replica tells its own requests in the log apart (they appear in the order
 * made: one FIFO from the ring to the leader). A request's latency is from its
 * creation on the open-loop schedule (synsus-bench's t0) to the moment ITS OWN
 * replica's application knows it is committed (the same definition for every
 * system of E1): at the leader, the COMMIT message covering its index (paper,
 * 4.1); at a follower, the first later ENTRY whose commitIndex covers it (how
 * a Raft follower learns it; the leader's FPGA tells it nothing else). A
 * follower's request the leader dropped (its request buffer full) never
 * appears: counted as dropped (`own_dropped`, reported as rejected).
 * A full proposal ring REJECTS the request (--full reject, default) or makes the producer wait
 * (--full wait); see the producer.
 * Times are CLOCK_MONOTONIC_RAW; both ends are on this host.
 *
 * follow is a follower's application without proposals (rev 3's runs, where
 * only the leader proposed): read the log, check every ENTRY's index, ring
 * the consumer doorbells.
 *
 * Output: one SUMMARY key=value line, then the NIC's counters.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <getopt.h>
#include <inttypes.h>
#include <math.h>
#include <numaif.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "wvr_dev.h"
#include "synsus_clock.h"

static struct {
	const char *dev, *hist;
	int node, count, leader, op, poisson, batch;
	int burst;                      /* --burst K: K requests at each arrival instant, the gaps K x longer */
	uint32_t term, last_term;
	uint64_t last_index, src_mac, peer_mac[8];
	int peers;
	double seconds, interval_ns, batch_timeout_ns, warmup;
	int series;
	double db_min_ns;
	int split;
	double lead_in_ms;
	int wait_full, solo;
	int cpu[2];
} o = { .dev = "/dev/wvr0", .node = -1, .count = 3, .leader = 0, .op = 64, .poisson = 1, .batch = 1, .term = 1,
	.seconds = 10, .interval_ns = 10000, .cpu = { -1, -1 }, .warmup = 0, .lead_in_ms = 300 };

static struct wvr_dev dev;

static inline uint64_t now_ns(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC_RAW, &t);
	return (uint64_t)t.tv_sec * 1000000000ull + t.tv_nsec;
}

static void die(const char *m) { perror(m); exit(1); }

static void pin(int cpu)
{
	cpu_set_t s;
	if (cpu < 0) return;
	CPU_ZERO(&s); CPU_SET(cpu, &s);
	if (pthread_setaffinity_np(pthread_self(), sizeof s, &s)) fprintf(stderr, "cannot pin to cpu %d\n", cpu);
}

static uint64_t parse_mac(const char *s)
{
	unsigned b[6];
	if (sscanf(s, "%x:%x:%x:%x:%x:%x", &b[0], &b[1], &b[2], &b[3], &b[4], &b[5]) != 6) {
		fprintf(stderr, "bad MAC %s\n", s);
		exit(2);
	}
	return ((uint64_t)b[0] << 40) | ((uint64_t)b[1] << 32) | ((uint64_t)b[2] << 24) | (b[3] << 16) | (b[4] << 8) | b[5];
}

/* ---------------------------------------------------------------- histograms: 10 ns bins to 4 ms */
#define HB 10
#define HN 400000
struct hist { uint64_t n, over, max, sum, min; uint64_t b[HN]; };
static struct hist *hist_new(void)
{
	struct hist *h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
	if (h == MAP_FAILED) die("mmap");
	return h;
}
static void hadd(struct hist *h, uint64_t v)
{
	if (!h->n || v < h->min) h->min = v;
	h->n++; h->sum += v;
	if (v > h->max) h->max = v;
	if (v / HB < HN) h->b[v / HB]++; else h->over++;
}
static double hq(const struct hist *h, double q)
{
	uint64_t want = (uint64_t)ceil(q * h->n), seen = 0;
	if (!h->n) return 0;
	for (int i = 0; i < HN; i++) if ((seen += h->b[i]) >= want) return (i + 0.5) * HB / 1e3;
	return h->max / 1e3;
}

/* --hist FILE: the whole latency histogram (E1's CDF): "lo_ns count" a non-empty
 * 10 ns bin, then the overflow (>= 4 ms) and the maximum */
static void hdump(const struct hist *h, const char *path)
{
	FILE *f = fopen(path, "w");
	if (!f) { perror(path); return; }
	fprintf(f, "# latency histogram, ns: bin_lo count (bins of %d ns)\n", HB);
	for (int i = 0; i < HN; i++) if (h->b[i]) fprintf(f, "%d %" PRIu64 "\n", i * HB, h->b[i]);
	fprintf(f, "# over %" PRIu64 " max %" PRIu64 " n %" PRIu64 "\n", h->over, h->max, h->n);
	fclose(f);
}

/* ---------------------------------------------------------------- status */
static void print_counters(void)
{
	static const char *names[] = WVR_CNT_NAMES;
	printf("COUNTERS");
	for (int k = 0; k < WVR_CNT_COUNT; k++) printf(" %s=%u", names[k], wvr_rd(&dev, WVR_REG_CNT(k)));
	printf("\n");
}

static void cmd_status(void)
{
	uint32_t st = wvr_rd(&dev, WVR_REG_STATUS), nd = wvr_rd(&dev, WVR_REG_NODE), ctl = wvr_rd(&dev, WVR_REG_CONTROL);
	printf("%s: control 0x%x status 0x%x (running %d halted %d fault %u) id %u of %u quorum %u op %u term %u "
	       "batch %u / %u cycles\n", dev.path, ctl, st, !!(st & WVR_ST_RUNNING), !!(st & WVR_ST_HALTED),
	       WVR_ST_FAULT(st), nd & 0xff, (nd >> 8) & 0xff, nd >> 24, wvr_rd(&dev, WVR_REG_OP_BYTES),
	       wvr_rd(&dev, WVR_REG_TERM), wvr_rd(&dev, WVR_REG_BATCH), wvr_rd(&dev, WVR_REG_BATCH_TIMEOUT));
	printf("lastLogIndex %" PRIu64 " lastLogTerm %u commitIndex %" PRIu64 " | proposals produced %u consumed %u | "
	       "log written %u (host at %u), descriptors %u (host at %u)\n",
	       wvr_rd64(&dev, WVR_REG_LAST_INDEX), wvr_rd(&dev, WVR_REG_LAST_TERM), wvr_rd64(&dev, WVR_REG_COMMIT),
	       wvr_rd(&dev, WVR_REG_PROP_PRODUCER), wvr_rd(&dev, WVR_REG_PROP_CONSUMER),
	       wvr_rd(&dev, WVR_REG_LOG_PRODUCER), wvr_rd(&dev, WVR_REG_LOG_CONSUMER),
	       wvr_rd(&dev, WVR_REG_CPL_PRODUCER), wvr_rd(&dev, WVR_REG_CPL_CONSUMER));
	for (int k = 0; k < (int)((nd >> 8) & 0xff); k++)
		printf("  matchIndex[%d] %" PRIu64 "\n", k, wvr_rd64(&dev, WVR_REG_MATCH(k)));
	print_counters();
}

static void cmd_configure(void)
{
	if (wvr_rd(&dev, WVR_REG_CONTROL) & WVR_CTL_ENABLE) { fprintf(stderr, "disable first\n"); exit(1); }
	if (o.node < 0 || o.node >= o.count || o.peers != o.count || o.op < 1 || o.op > WVR_MAX_OP || o.batch < 1 ||
	    o.batch * 64 * (int)wvr_msg_beats(o.op) > 65535) {
		fprintf(stderr, "configure needs --node < --count, --peer-macs with --count MACs, 1 <= --op <= %d, "
			"1 <= --batch with batch x message bytes < 64 KiB\n", WVR_MAX_OP);
		exit(2);
	}
	if (dev.info.log_depth_log2 == 11 && 64 * wvr_msg_beats(o.op) > 2048) {   /* the driver's 4-MiB log (wvr_main.c) */
		fprintf(stderr, "a log of 2^11 slots holds messages of at most 2048 B: --op %d needs %u (load the module "
			"with log_depth_log2 <= 10)\n", o.op, 64 * wvr_msg_beats(o.op));
		exit(2);
	}
	wvr_wr(&dev, WVR_REG_NODE, o.node | (o.count << 8) | (o.leader << 16) | ((o.count / 2 + 1) << 24));
	wvr_wr(&dev, WVR_REG_OP_BYTES, o.op);
	wvr_wr(&dev, WVR_REG_TERM, o.term);
	wvr_wr(&dev, WVR_REG_LAST_TERM, o.last_term);
	wvr_wr64(&dev, WVR_REG_LAST_INDEX, o.last_index);
	wvr_wr64(&dev, WVR_REG_COMMIT, o.last_index);
	wvr_wr(&dev, WVR_REG_SRC_MAC_HI, (uint32_t)(o.src_mac >> 32));
	wvr_wr(&dev, WVR_REG_SRC_MAC_LO, (uint32_t)o.src_mac);
	for (int k = 0; k < o.count; k++) {
		wvr_wr(&dev, WVR_REG_PEER_MAC(k), (uint32_t)o.peer_mac[k]);
		wvr_wr(&dev, WVR_REG_PEER_MAC(k) + 4, (uint32_t)(o.peer_mac[k] >> 32));
	}
	wvr_wr(&dev, WVR_REG_STAGE_SLOTS, WVR_STAGE_BEATS / wvr_msg_beats(o.op));
	wvr_wr(&dev, WVR_REG_RETX_SLOTS, wvr_retx_beats(&dev) / wvr_frame_beats(o.op));
	wvr_wr(&dev, WVR_REG_BATCH, o.batch);
	wvr_wr(&dev, WVR_REG_BATCH_TIMEOUT, (uint32_t)(o.batch_timeout_ns / 4));
	/* a fresh start: proposals flushed, both log rings read from the beginning.
	 * The rings in host memory are zeroed too: the last run's completion
	 * descriptors carry the same sequence numbers a new run starts with, so a
	 * consumer would take them for new ones (found in scar-bench, 2026-10-10). */
	memset((void *)dev.cpl, 0, dev.info.cpl_ring_bytes);
	memset((void *)dev.log, 0, dev.info.log_ring_bytes);
	wvr_wr(&dev, WVR_REG_CONTROL, WVR_CTL_PROP_FLUSH);
	wvr_wr(&dev, WVR_REG_LOG_CONSUMER, 0);
	wvr_wr(&dev, WVR_REG_CPL_CONSUMER, 0);
	wvr_wr(&dev, WVR_REG_CONTROL, o.node == o.leader ? WVR_CTL_LEADER : 0);
	cmd_status();
}

/* ---------------------------------------------------------------- the leader's measurement */
#define TQ (1u << 22)
static uint64_t *t_post;
/* each written by one thread and read by the other: a cache line each (they shared one until 2026-10-14) */
static volatile uint64_t posted __attribute__((aligned(64)));   /* requests that entered the ring */
static volatile uint64_t fetched __attribute__((aligned(64)));  /* ENTRY messages seen (no longer the ring's gate) */
/* Everything the producer writes on its own cache lines, away from what the consumer reads and writes
 * (2026-10-14). sched_late and max_lag shared a line with base_index and messages, measured one with
 * t_meas: a producer that fell 20 us behind wrote sched_late on every request, that line went back and
 * forth between the two cores, the consumer slowed (~630 cycles a message, IPC 0.4, the hot loads all
 * on those globals), fell a whole host log behind, the NIC waited for room and the producer fell
 * further behind - the self-sustaining "slow mode" of 55-70 % load. */
#define OWN_LINE __attribute__((aligned(64)))
static uint64_t full_waits OWN_LINE, full_wait_max OWN_LINE;
static uint64_t max_lag_at OWN_LINE;      /* when the producer was furthest behind, ns into the schedule */
/* --warmup S (default 0): the schedule runs S seconds before what is measured; requests created before
 * t_meas are proposed and committed like every other, but neither their latency nor the producer's lag is
 * recorded. Default 0 since 2026-10-14 (the author): Synsus's bench excludes nothing, and the 2-4 ms queue
 * Waverunner builds in the first ~20 ms at 60-80 % is part of what it does (with 0.5 s it was hidden). */
static uint64_t polls_hit, poll_max;
static uint64_t ser_sec, ser_n, ser_sum, ser_max;
/* The NIC's own split of a commit (2026-10-14, the 55-70 % bump): every completion descriptor carries the
 * PHC ns at which the MCDMA finished its transfer. ent_ts[i] = that time for the transfer that held entry i's
 * ENTRY message; a COMMIT's transfer minus it is the replication round as the leader's NIC saw it
 * (APPENDs out, the acknowledgements back, the COMMIT message staged and transferred), on one clock. */
static uint32_t *ent_ts;
static uint64_t *ent_host;                /* the consumer's time when entry i's ENTRY message was read */
static struct hist *h_intake, *h_gap;
/* PHC now - a descriptor's PHC stamp, when the consumer read it: how long a finished transfer waited for
 * the consumer (control/synsus_clock.h maps CLOCK_MONOTONIC_RAW onto the card's PHC) */
static struct hist *h_cons;
static uint32_t *ent_cdel;
static volatile sig_atomic_t clock_stop;     /* due -> ENTRY read; ENTRY read -> COMMIT read (both host clock) */
static struct hist *h_rtt;      /* consumer: polls that found messages, the most messages one poll found */
static double stuck_s OWN_LINE;           /* when the producer gave up on a ring that stayed full (0: never) */
static uint64_t t_meas OWN_LINE, t_last_commit; /* t_last_commit: the consumer's time of the last COMMIT that covered a request */
static uint64_t measured OWN_LINE;        /* requests created from t_meas on (their latencies are h_lat) */
static volatile int run_done, cons_ready;
static volatile uint64_t drain_deadline = UINT64_MAX;
static uint64_t t_last_msg;               /* the consumer's: when it last found a message */
static uint64_t committed, messages, halts, rejects;        /* the consumer's */
static uint64_t base_index OWN_LINE;       /* lastLogIndex when the run starts (--solo) */
/* own requests in the log: own_idx[k] = the log index of this replica's request k, OWN_LOST if the
 * leader never appended it (a later request of ours appeared first: the leader's buffer dropped it) */
#define OWN_LOST UINT64_MAX
static uint64_t *own_idx;
static uint64_t own_seen, own_dropped, own_order, peers_seen, late_start_msgs;
static int self_node, is_leader;
static uint64_t rejected OWN_LINE, sched_late OWN_LINE, max_lag OWN_LINE;     /* the producer's */
static struct hist *h_lat;

static void *consumer(void *arg)
{
	(void)arg;
	pin(o.cpu[1]);
	struct wvr_msg m;
	uint64_t k = 0, done = 0, entries = 0;
	cons_ready = 1;
	/* The consumer doorbells (two uncached writes) once the descriptors that have landed are read, or every
	 * 16 descriptors while they keep coming: written after every descriptor (until 2026-10-14) they cost
	 * ~1.3 us a descriptor - the stores behind an uncached write wait for it - which at 55-70 % of the
	 * leader's capacity (~340k descriptors/s of 11-14 messages) was about half this thread's time; it fell
	 * behind by the whole host log ring, the NIC waited for room, and the latency rose 10-40x */
	unsigned dirty = 0;
	for (;;) {
		unsigned n = wvr_cpl_poll(&dev);
		if (!n) {
			if (dirty) {
				wvr_wr(&dev, WVR_REG_LOG_CONSUMER, (uint32_t)dev.msg_seq);
				wvr_wr(&dev, WVR_REG_CPL_CONSUMER, (uint32_t)dev.cpl_seq);
				dirty = 0;
			}
			/* every replica proposes, and the benches start a few ms apart: a consumer that stopped
			 * once its own requests were known committed left its log to fill while the others
			 * still sent, its NIC dropped APPENDs, and the leader halted on a retransmission
			 * request beyond its buffer (2026-10-14 smoke test). So it reads on until the log
			 * has been quiet for 500 ms, at most 3 s past its own schedule, as `follow` does. */
			if (run_done) {
				uint64_t now = now_ns();
				if ((done >= posted && now - t_last_msg > 500000000ull) || now > drain_deadline) break;
			}
			continue;
		}
		/* the n messages this descriptor made readable: ask for every header line before reading any.
		 * Read one after another they were one miss each once the consumer had fallen behind (the
		 * DMA-written lines no longer in the LLC), and that made it fall further behind: the 55-70 %
		 * "slow mode" of 2026-10-14 was this thread, not the NIC (entry_cpl_to_consumer 10-209 us
		 * against 0.5) */
		for (uint64_t j = k; j < dev.msg_seq; j++) {
			const uint8_t *p = (const uint8_t *)dev.log + (size_t)(j & ((1u << dev.info.log_depth_log2) - 1)) * dev.msg_bytes;
			__builtin_prefetch(p);
			if (!o.solo) __builtin_prefetch(p + WVR_HDR_BYTES);      /* the operation's tag */
		}
		uint64_t t = now_ns();
		t_last_msg = t;
		const volatile uint8_t *desc = dev.cpl + ((size_t)((dev.cpl_seq - 1) & ((1u << dev.info.cpl_depth_log2) - 1)) << 6);
		uint32_t dns = 0, cdel = 0;
		if (o.split) {
			dns = *(const volatile uint32_t *)(desc + 16);
			cdel = (uint32_t)((synsus_clock_now() % 1000000000ull + 1000000000ull - dns) % 1000000000ull);
		}
		polls_hit++;
		if (dev.msg_seq - k > poll_max) poll_max = dev.msg_seq - k;
		for (; k < dev.msg_seq; k++) {
			/* an ENTRY (most messages) is read in place, three fields: its index, the tag of its
			 * operation, and at a follower the commitIndex it carries; only the others are decoded whole
			 * (at ~7 M messages/s, overload, this thread is the limit) */
			const volatile uint8_t *slot = dev.log + (size_t)(k & ((1u << dev.info.log_depth_log2) - 1)) * dev.msg_bytes;
			uint64_t c = 0;
			messages++;
			/* --solo (only this leader proposes): request k is log index base + 1 + k, so an ENTRY
			 * needs nothing but its type byte. Reading each one's index and tag (the spread setting)
			 * costs an extra line a message; at 99 % (7.5 M messages/s) that put this thread behind,
			 * the host log filled, the NIC waited, and the producer fell 0.3-1.5 s behind its
			 * schedule (2026-10-14 night; the afternoon's fix of the same limit was not decoding
			 * ENTRY messages at all) */
			if (o.solo && slot[WVR_OFF_TYPE] == WVR_T_APPEND) {
				entries++;
				continue;
			}
			if (slot[WVR_OFF_TYPE] == WVR_T_APPEND) {
				uint64_t idx = (*(const volatile uint64_t *)(slot + WVR_OFF_INDEX) & 0xffffffffffffull) + 1;
				uint64_t tag = *(const volatile uint64_t *)(slot + WVR_HDR_BYTES);
				entries++;
				if ((int)(tag >> 56) == self_node) {
					uint64_t kk = tag & ((1ull << 56) - 1);
					if (kk < own_seen) own_order++;
					else {
						while (own_seen < kk) own_idx[own_seen++ % TQ] = OWN_LOST, own_dropped++;
						own_idx[own_seen++ % TQ] = idx;
					}
				} else
					peers_seen++;
				if (o.split) {
					ent_ts[idx % TQ] = dns;
					ent_host[idx % TQ] = t;
					ent_cdel[idx % TQ] = cdel;
				}
				if (is_leader) continue;
				/* a follower: the commitIndex the leader had when it sent this APPEND */
				c = *(const volatile uint64_t *)(slot + WVR_OFF_COMMIT) & 0xffffffffffffull;
			} else {
				wvr_msg_get(&dev, k, &m);
				if (m.type == WVR_T_HALT) halts++;
				else if (m.type == WVR_T_REJECT) rejects++;
				if (m.type != WVR_T_COMMIT) continue;
				c = m.commit;
			}
			/* our requests up to commitIndex c are known committed here, now */
			for (;;) {
				uint64_t idx;
				if (o.solo) {
					if (done >= posted) break;
					idx = base_index + 1 + done;
				} else {
					if (done >= own_seen) break;
					idx = own_idx[done % TQ];
					if (idx == OWN_LOST) { done++; continue; }
				}
				if (idx > c) break;
				if (t_post[done % TQ] >= t_meas) {
						uint64_t l = t - t_post[done % TQ];
						hadd(h_lat, l);
						if (o.split) {      /* --split: where a commit's time goes (diagnostics, off by default) */
							hadd(h_rtt, (dns + 1000000000u - ent_ts[idx % TQ]) % 1000000000u);
							hadd(h_intake, ent_host[idx % TQ] - t_post[done % TQ]);
							hadd(h_gap, t - ent_host[idx % TQ]);
							hadd(h_cons, ent_cdel[idx % TQ]);
						}
						/* --series: one line a second of the measured schedule (when a run is slow, is it
						 * slow throughout or in episodes) */
						if (o.series) {
							uint64_t sec = (t_post[done % TQ] - t_meas) / 1000000000ull;
							if (sec != ser_sec) {
								if (ser_n) printf("SEC %" PRIu64 " n=%" PRIu64 " mean_us=%.2f max_us=%.1f\n", ser_sec, ser_n,
									  ser_sum / 1e3 / ser_n, ser_max / 1e3);
								ser_sec = sec, ser_n = ser_sum = ser_max = 0;
							}
							ser_n++, ser_sum += l;
							if (l > ser_max) ser_max = l;
						}
					}
				done++;
				committed++;
				t_last_commit = t;
			}
		}
		fetched = entries;
		if (++dirty >= 16) {
			wvr_wr(&dev, WVR_REG_LOG_CONSUMER, (uint32_t)dev.msg_seq);
			wvr_wr(&dev, WVR_REG_CPL_CONSUMER, (uint32_t)dev.cpl_seq);
			dirty = 0;
		}
	}
	return NULL;
}

static void cmd_lead(void)
{
	uint32_t st = wvr_rd(&dev, WVR_REG_STATUS);
	if (!(st & WVR_ST_RUNNING)) {
		fprintf(stderr, "not running (status 0x%x)\n", st);
		exit(1);
	}
	is_leader = !!(wvr_rd(&dev, WVR_REG_CONTROL) & WVR_CTL_LEADER);
	self_node = wvr_rd(&dev, WVR_REG_NODE) & 0xff;
	own_idx = calloc(TQ, sizeof(uint64_t));
	t_post = calloc(TQ, sizeof(uint64_t));
	ent_ts = calloc(TQ, sizeof(uint32_t));
	ent_host = calloc(TQ, sizeof(uint64_t));
	h_intake = hist_new();
	h_gap = hist_new();
	h_cons = hist_new();
	ent_cdel = calloc(TQ, sizeof(uint32_t));
	char phc[64];
	if (o.split && wvr_phc_path(o.dev, phc, sizeof phc) == 0) {
		synsus_clock_open(phc);
		pthread_t clk;
		pthread_create(&clk, NULL, synsus_clock_thread, (void *)&clock_stop);
	}
	h_lat = hist_new();
	h_rtt = hist_new();
	uint32_t prod0 = wvr_rd(&dev, WVR_REG_PROP_PRODUCER), cons0 = wvr_rd(&dev, WVR_REG_PROP_CONSUMER);
	if (prod0 != cons0) {
		fprintf(stderr, "not a fresh run: proposals %u / %u (configure, enable, then lead)\n", prod0, cons0);
		exit(1);
	}
	/* the replicas' benches start a few ms apart; messages already in the log are read as usual, but a
	 * bench that starts later than the log ring lasts (2^11 messages) would find the NIC waiting for room */
	late_start_msgs = wvr_rd(&dev, WVR_REG_LOG_PRODUCER);
	base_index = wvr_rd64(&dev, WVR_REG_LAST_INDEX);   /* --solo: nobody else appends, ours from the first */
	const uint32_t depth = 1u << dev.info.prop_depth_log2;
	pthread_t ct;
	pthread_create(&ct, NULL, consumer, NULL);
	pin(o.cpu[0]);
	while (!cons_ready) ;

	uint64_t rng = 0x9e3779b97f4a7c15ull, k = 0, last_db = 0, burst_i = 0;
	uint32_t hw_cons = cons0;
	uint64_t last_db_t = 0, last_cons_rd = 0;
	/* --lead-in-ms (default 300, 2026-10-14): the producer and the consumer spin this long before the first
	 * request (no request is made, nothing is excluded from the measurement). With 2 ms the run started on
	 * cores still at the powersave governor's 800 MHz: the consumer fell behind, the host log filled, the
	 * NIC waited for room, and at 70-80 % the backlog took 2-120 ms to drain (the "start-up transient");
	 * with 300 ms it is gone (p99.9 12-14 us, lag <= 25 us). */
	const uint64_t t0 = now_ns() + (uint64_t)(o.lead_in_ms * 1e6), t_end = t0 + (uint64_t)((o.warmup + o.seconds) * 1e9);
	t_meas = t0 + (uint64_t)(o.warmup * 1e9);
	/* the schedule relative to t0 (2026-10-26): as an absolute PHC time in a double (~1.8e18 ns, a 256-ns ulp) every
	 * exponential gap was rounded to a multiple of 256 ns, which made the mean gap 291 ns for --interval-ns 300
	 * (+3.0 % requests; +3.7 % at 270) and put the arrivals on a 256-ns grid */
	double next = 0;
	while ((t0 + (uint64_t)next) < t_end) {
		uint64_t now;
		while ((now = now_ns()) < (t0 + (uint64_t)next))
			if (o.db_min_ns && k != last_db && now - last_db_t >= o.db_min_ns) {   /* pending posts: ring while idle */
				__atomic_thread_fence(__ATOMIC_RELEASE);
				wvr_wr(&dev, WVR_REG_PROP_PRODUCER, prod0 + (uint32_t)k);
				last_db = k, last_db_t = now;
			}
		uint64_t lag = now - (t0 + (uint64_t)next);
		if ((t0 + (uint64_t)next) >= t_meas) {
			if (lag > max_lag) max_lag = lag, max_lag_at = now - t_meas;
			if (lag > 20000) sched_late++;
			measured++;
		}
		/* A full ring REJECTS the request (--full reject, the default since 2026-10-14 evening, the
		 * author: one admission policy for every system of the comparison - Synsus's proposal ring, Mu's
		 * FIFO, this ring, 256 entries each, a request that finds it full rejected and counted, the
		 * schedule going on; no system needs to know its capacity for it). With --full wait (the
		 * afternoon's runs) the producer waits and the request keeps its due time, so the wait is
		 * latency and a producer that cannot catch up shows as schedule lag. Room is judged by the
		 * NIC's PROP_CONSUMER (advanced when the leader has taken an entry into its log), read only
		 * when the cached value says the ring is full, and then at most once a microsecond (a PCIe
		 * read is ~1 us; one per rejected request put synsus-bench's producer seconds behind at 110 %).
		 * The ENTRY messages the consumer thread sees (the gate until 2026-10-14) come later and
		 * stall with that thread: every stall rejected requests below saturation. */
		/* the ring's fill in 32 bits on both sides (2026-10-24): with the 64-bit k against the 32-bit
		 * consumer difference every request after the 2^32nd looked like a full ring and was rejected
		 * (the 2-h runs of e13_long5 stopped committing after 58 / 31 min) */
		if (!o.wait_full && (uint32_t)k - (uint32_t)(hw_cons - prod0) >= depth) {
			if (now - last_cons_rd >= 1000) {
				hw_cons = wvr_rd(&dev, WVR_REG_PROP_CONSUMER);
				last_cons_rd = now;
			}
			if ((uint32_t)k - (uint32_t)(hw_cons - prod0) >= depth) {
				rejected++;
				goto next_req;
			}
		}
		if ((uint32_t)k - (uint32_t)(hw_cons - prod0) >= depth) {
			uint64_t w0 = now_ns(), w;
			/* a leader that stopped taking entries (halted: no quorum, a follower down) would hold the
			 * producer here for good: give up after 2 s and say so (stuck_s in SUMMARY) */
			while ((uint32_t)k - (uint32_t)((hw_cons = wvr_rd(&dev, WVR_REG_PROP_CONSUMER)) - prod0) >= depth &&
			       now_ns() - w0 < 2000000000ull) ;
			w = now_ns() - w0;
			if (w >= 2000000000ull) {
				stuck_s = (now_ns() - t0) / 1e9;
				fprintf(stderr, "the leader took no entry for 2 s at %.3f s (status 0x%x): run ended\n", stuck_s,
					wvr_rd(&dev, WVR_REG_STATUS));
				break;
			}
			full_waits++;
			if (w > full_wait_max) full_wait_max = w;
		}
		{
			uint8_t *e = wvr_prop_entry(&dev, prod0 + (uint32_t)k);
			/* latency from the request's creation on the open-loop schedule
			 * (synsus-bench's t0 = due), not from when the producer got to it */
			uint64_t due = (t0 + (uint64_t)next);
			uint64_t hdr[2] = { (uint64_t)self_node << 56 | k, due };
			memcpy(e + 64, hdr, sizeof hdr < (size_t)o.op ? sizeof hdr : (size_t)o.op);
			t_post[k % TQ] = due;
			k++;
			__atomic_store_n(&posted, k, __ATOMIC_RELEASE);
			/* ring now if on schedule, else every 8 posts (synsus-bench's DB_BATCH) */
			/* --db-min-ns D (2026-10-14, the 55-70 % latency bump): at most one doorbell every D ns, the
			 * posts in between rung together (also while the producer idles); 0 = the old rule */
			if (o.db_min_ns ? (now - last_db_t >= o.db_min_ns || k - last_db >= 8) : (lag < 1000 || k - last_db >= 8)) {
				__atomic_thread_fence(__ATOMIC_RELEASE);
				wvr_wr(&dev, WVR_REG_PROP_PRODUCER, prod0 + (uint32_t)k);
				last_db = k, last_db_t = now;
			}
		}
next_req:
		/* --burst K (2026-10-17): a compound process, K requests due at each instant, the instants K intervals
		 * apart on average (synsus-bench's --burst): the same mean rate, burstier */
		if (o.burst > 1 && ++burst_i % (uint64_t)o.burst)
			continue;
		if (o.poisson) {
			rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
			next += -log(((rng >> 11) + 1) * (1.0 / 9007199254740993.0)) * o.interval_ns * (o.burst > 1 ? o.burst : 1);
		} else
			next += o.interval_ns * (o.burst > 1 ? o.burst : 1);
	}
	wvr_wr(&dev, WVR_REG_PROP_PRODUCER, prod0 + (uint32_t)k);
	drain_deadline = now_ns() + 3000000000ull;
	run_done = 1;
	pthread_join(ct, NULL);
	/* everything committed, warm-up included, over the time it took: the schedule, or longer when a
	 * saturated leader was still draining its backlog after it (the schedule alone overstated the rate) */
	double secs = fmax(o.warmup + o.seconds, (t_last_commit - (t_meas - (uint64_t)(o.warmup * 1e9))) / 1e9);
	printf("SUMMARY mode=lead node=%d leader=%d warmup_s=%.2f op=%d batch=%d offered_per_s=%.0f posted=%" PRIu64 " committed=%" PRIu64
	       " committed_per_s=%.0f rejected=%" PRIu64 " own_dropped=%" PRIu64 " unseen=%" PRIu64 " own_order=%" PRIu64
	       " peers=%" PRIu64 " late_start_msgs=%" PRIu64 " messages=%" PRIu64 " halts=%" PRIu64 " rejects=%" PRIu64
	       " mean_us=%.3f p50_us=%.3f p99_us=%.3f p999_us=%.3f max_us=%.3f min_us=%.3f sched_late=%" PRIu64 " sched_lag_max_us=%.1f"
	       " sched_lag_max_at_s=%.3f full_waits=%" PRIu64 " full_wait_max_us=%.1f stuck_s=%.3f msgs_per_poll=%.2f poll_max=%" PRIu64
	       " nic_entry_to_commit_mean_us=%.3f nic_entry_to_commit_p99_us=%.3f nic_entry_to_commit_max_us=%.3f"
	       " host_due_to_entry_mean_us=%.3f host_due_to_entry_p99_us=%.3f host_entry_to_commit_mean_us=%.3f host_entry_to_commit_p99_us=%.3f"
	       " entry_cpl_to_consumer_mean_us=%.3f entry_cpl_to_consumer_p99_us=%.3f\n",
	       /* the configured operation size (the register), not lead's own --op default: until
	        * 2026-10-14 this printed o.op, so every lead SUMMARY said op=64 whatever configure set */
	       self_node, is_leader, o.warmup, (int)wvr_rd(&dev, WVR_REG_OP_BYTES), (int)wvr_rd(&dev, WVR_REG_BATCH), 1e9 / o.interval_ns,
	       k + rejected,                       /* posted = offered: into the ring + rejected */
	       committed, committed / secs, rejected + own_dropped, own_dropped, k - committed - own_dropped, own_order,
	       peers_seen, late_start_msgs, messages, halts, rejects,
	       h_lat->n ? h_lat->sum / 1e3 / h_lat->n : 0, hq(h_lat, .5), hq(h_lat, .99), hq(h_lat, .999), h_lat->max / 1e3, h_lat->min / 1e3,
	       sched_late, max_lag / 1e3, max_lag_at / 1e9, full_waits, full_wait_max / 1e3, stuck_s, polls_hit ? (double)messages / polls_hit : 0, poll_max,
	       h_rtt->n ? h_rtt->sum / 1e3 / h_rtt->n : 0, hq(h_rtt, .99), h_rtt->max / 1e3,
	       h_intake->n ? h_intake->sum / 1e3 / h_intake->n : 0, hq(h_intake, .99),
	       h_gap->n ? h_gap->sum / 1e3 / h_gap->n : 0, hq(h_gap, .99),
	       h_cons->n ? h_cons->sum / 1e3 / h_cons->n : 0, hq(h_cons, .99));
	print_counters();
	if (o.hist) hdump(h_lat, o.hist);
}

/* ---------------------------------------------------------------- a follower's application */
static void cmd_follow(void)
{
	struct wvr_msg m;
	uint64_t k = 0, entries = 0, bad = 0, last = wvr_rd64(&dev, WVR_REG_LAST_INDEX), commit = 0;
	/* --seconds is the longest a follower waits; it stops 2 s after the last message, once it has seen one
	 * (2026-10-14: with a fixed --seconds the followers stopped reading their logs while a leader that had
	 * fallen behind at 90-99 % was still sending, their logs filled, they dropped APPENDs, and the leader
	 * halted on a retransmission request for entries its buffer no longer held: three halts in nine runs) */
	const uint64_t t_end = now_ns() + (uint64_t)(o.seconds * 1e9);
	uint64_t t_last = 0;
	pin(o.cpu[0]);
	unsigned dirty = 0;
	for (;;) {
		uint64_t now = now_ns();
		if (now >= t_end || (t_last && now - t_last > 2000000000ull)) break;
		if (!wvr_cpl_poll(&dev)) {          /* the doorbells as the leader's consumer rings them */
			if (dirty) {
				wvr_wr(&dev, WVR_REG_LOG_CONSUMER, (uint32_t)dev.msg_seq);
				wvr_wr(&dev, WVR_REG_CPL_CONSUMER, (uint32_t)dev.cpl_seq);
				dirty = 0;
			}
			continue;
		}
		for (; k < dev.msg_seq; k++) {
			wvr_msg_get(&dev, k, &m);
			if (m.type != WVR_T_APPEND) continue;
			if (m.index != last) bad++;               /* an entry follows the one before it */
			last = m.index + 1;
			commit = m.commit;
			entries++;
		}
		t_last = now_ns();
		if (++dirty >= 16) {
			wvr_wr(&dev, WVR_REG_LOG_CONSUMER, (uint32_t)dev.msg_seq);
			wvr_wr(&dev, WVR_REG_CPL_CONSUMER, (uint32_t)dev.cpl_seq);
			dirty = 0;
		}
	}
	printf("SUMMARY mode=follow entries=%" PRIu64 " out_of_order=%" PRIu64 " lastLogIndex=%" PRIu64
	       " leader_commit=%" PRIu64 " descriptors=%" PRIu64 "\n", entries, bad, last, commit, dev.cpl_seq);
	print_counters();
}

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "dev", 1, 0, 'd' }, { "node", 1, 0, 'n' }, { "count", 1, 0, 'N' }, { "leader", 1, 0, 'L' },
		{ "op", 1, 0, 'p' }, { "src-mac", 1, 0, 'm' }, { "peer-macs", 1, 0, 'M' }, { "term", 1, 0, 't' },
		{ "last-index", 1, 0, 'x' }, { "last-term", 1, 0, 'y' }, { "batch", 1, 0, 'B' },
		{ "batch-timeout-ns", 1, 0, 'T' }, { "seconds", 1, 0, 's' }, { "warmup", 1, 0, 'W' }, { "series", 0, 0, 'Z' }, { "db-min-ns", 1, 0, 'D' }, { "split", 0, 0, 'X' }, { "lead-in-ms", 1, 0, 'J' }, { "full", 1, 0, 'F' }, { "solo", 0, 0, 'O' }, { "interval-ns", 1, 0, 'i' },
		{ "cores", 1, 0, 'c' }, { "poisson", 1, 0, 'P' }, { "hist", 1, 0, 'H' }, { "burst", 1, 0, 'K' }, { 0 } };
	int c;
	char *tok;
	while ((c = getopt_long(argc, argv, "", lo, NULL)) != -1) {
		switch (c) {
		case 'd': o.dev = optarg; break;
		case 'n': o.node = atoi(optarg); break;
		case 'N': o.count = atoi(optarg); break;
		case 'L': o.leader = atoi(optarg); break;
		case 'p': o.op = atoi(optarg); break;
		case 'm': o.src_mac = parse_mac(optarg); break;
		case 'M':
			for (tok = strtok(optarg, ","); tok && o.peers < 8; tok = strtok(NULL, ",")) o.peer_mac[o.peers++] = parse_mac(tok);
			break;
		case 't': o.term = strtoul(optarg, NULL, 0); break;
		case 'x': o.last_index = strtoull(optarg, NULL, 0); break;
		case 'y': o.last_term = strtoul(optarg, NULL, 0); break;
		case 'B': o.batch = atoi(optarg); break;
		case 'T': o.batch_timeout_ns = atof(optarg); break;
		case 's': o.seconds = atof(optarg); break;
		case 'W': o.warmup = atof(optarg); break;
		case 'Z': o.series = 1; break;
		case 'D': o.db_min_ns = atof(optarg); break;
		case 'X': o.split = 1; break;
		case 'J': o.lead_in_ms = atof(optarg); break;
		case 'F': o.wait_full = !strcmp(optarg, "wait"); break;
		case 'O': o.solo = 1; break;
		case 'i': o.interval_ns = atof(optarg); break;
		case 'c': sscanf(optarg, "%d,%d", &o.cpu[0], &o.cpu[1]); break;
		case 'P': o.poisson = atoi(optarg); break;
		case 'K': o.burst = atoi(optarg); break;
		case 'H': o.hist = optarg; break;
		default: fprintf(stderr, "see the header of wvr_bench.c\n"); return 2;
		}
	}
	if (optind >= argc) { fprintf(stderr, "a command: status configure enable disable follow lead\n"); return 2; }
	const char *cmd = argv[optind];
	int ret = wvr_open(&dev, o.dev);
	if (ret) { fprintf(stderr, "%s: %s\n", o.dev, strerror(-ret)); return 1; }

	/* memory on the NIC's node and resident, as synsus-bench (NUMA balancing stalls) */
	if (dev.info.numa_node >= 0) {
		unsigned long mask = 1ul << dev.info.numa_node;
		if (set_mempolicy(MPOL_BIND, &mask, 8 * sizeof mask + 1)) perror("set_mempolicy");
	}
	if (mlockall(MCL_CURRENT | MCL_FUTURE)) perror("mlockall");

	if (!strcmp(cmd, "status")) cmd_status();
	else if (!strcmp(cmd, "configure")) cmd_configure();
	else if (!strcmp(cmd, "enable")) wvr_wr(&dev, WVR_REG_CONTROL, wvr_rd(&dev, WVR_REG_CONTROL) | WVR_CTL_ENABLE);
	else if (!strcmp(cmd, "disable")) wvr_wr(&dev, WVR_REG_CONTROL, wvr_rd(&dev, WVR_REG_CONTROL) & ~WVR_CTL_ENABLE);
	else if (!strcmp(cmd, "follow")) cmd_follow();
	else if (!strcmp(cmd, "lead")) cmd_lead();
	else { fprintf(stderr, "unknown command %s\n", cmd); return 2; }
	wvr_close(&dev);
	return 0;
}
