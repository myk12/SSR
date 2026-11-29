// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * synsus_bench - propose, watch the verdicts, measure every request end to end.
 *
 * The same experiment on both paths of /dev/synsusN:
 *
 *   --mode copy      write() / read(): the kernel copies, a poller thread wakes
 *                    us; write() reads three registers a call (SYNSUS_TX_MODE_REG_READS,
 *                    the kernel path as first built)
 *   --mode copyfast  the same, but write() keeps its own producer and reads the
 *                    consumer only when the ring looks full (SYNSUS_TX_MODE_LAZY)
 *   --mode copybatch copybusy, and write() takes every request already due in
 *                    one call (up to TX_BATCH; the driver's batched write():
 *                    one syscall, one lock, one doorbell for them). It never
 *                    waits to fill a batch: on schedule a batch is one request.
 *                    read() returns every round already decided (up to
 *                    RX_BATCH, SYNSUS_IOC_SET_RX_BATCH), and the reader polls
 *                    it with O_NONBLOCK instead of being woken by the
 *                    driver's poller. What is left is the copy itself
 *                    (2026-10-13, 2 us rounds: copybusy saturated at ~35 %
 *                    by write(), copybatch at ~60-65 % by the reader's copy)
 *   --mode copybusy  copyfast, and read() is woken by a poller that spins
 *                    instead of sleeping 5-10 us between looks (the module's
 *                    poll_us = 0, set for the run and restored after it), the
 *                    poller pinned to a third core of the NIC's node so that
 *                    its spinning never shares the bench's two cores
 *   --mode zc     mmap(): we write the ring entry and the doorbell, poll the
 *                 verdict ring, read the peers' pages in place. Behind its
 *                 schedule the producer posts the due requests back to back
 *                 and rings once for up to DB_BATCH of them (main loop)
 *
 * A REQUEST IS ONE FRAGMENT. The bench proposes whole 960-byte pieces (1984 until
 * rev105's 2 KiB pages), each
 * standing for a batch of application requests, and every piece starts with
 * the probe header below: an id (node, seq) that names the request on every
 * node, and its timestamps. The application writes t0 and t1; when the
 * cluster runs with CFG_PROBE set (synsus.cfg [cluster] probe = 1) the dataplane
 * writes t2, t3 and t4 into the same beat on the way (synsus_packet.vh, THE
 * LATENCY PROBE; offsets in synsus_regs.h); the verdict record that commits the
 * piece carries t5; t6 is when this program sees that record. All seven are
 * on the PHC: the host's stamps (t0, t1, t6) are CLOCK_MONOTONIC_RAW mapped
 * onto this card's PHC by control/synsus_clock.c (a least-squares fit over the
 * last 100 ms of PHC/raw pairs); no system clock is involved.
 *
 *   t0  app        the request was created (the sender's clock_gettime)
 *   t1  handed     propose() was called: write() / the ring copy and the doorbell
 *   t2  nic        the sender's NIC finished the DMA read of the piece
 *   t3  wire       the sender's tx engine composed the frame (it waited for
 *                  its round and its place in the pacing)
 *   t4  rx         the receiver's rx engine took the header beat
 *   t5  decide     the receiver's core committed the round (the record)
 *   t6  seen       the receiver's application saw the record
 *
 * A node sees its own requests at t0, t1 and t6 (its own pages are never
 * written back to it) and every peer's request at all seven, so one node
 * records the whole journey of the other nodes' requests. With --out FILE
 * every request seen is one CSV line; the summary prints the segments'
 * distributions:
 *
 *   commit latency  t6 - t0 of our own requests: proposal in, verdict out,
 *                   through the NIC and the peers. The number the paper is about.
 *   propose         propose() returned - t1: the call's own cost, copy or zc
 *                   (seen only by the proposer; it is inside app->nic)
 *   app->nic        t2 - t1        nic->wire  t3 - t2        hop  t4 - t3
 *   rx->decide      t5 - t4        decide->app  t6 - t5      total  t6 - t0
 *
 * By default the bench runs until SIGINT and prints one line per second with
 * that second's rates and percentiles (start it on every node, watch any of
 * them); --count N stops after N requests and then prints the distributions
 * over the whole run. Either way --out FILE keeps every request.
 *
 * Usage:
 *   synsus_bench --dev /dev/synsus0 --mode zc [--interval-us 200] [--out req.csv]    until ^C
 *   synsus_bench --dev /dev/synsus0 --mode zc --count 10000 --interval-us 100        one run
 *   synsus_bench --dev /dev/synsus0 --mode zc --activate 0x77 --membership 7 ...     (without synsusd)
 *   synsus_bench --dev /dev/synsus0 [--enable] --monitor 10                          (just print records)
 */
#define _GNU_SOURCE
#include "synsus_clock.h"
#include "synsus_dev.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <getopt.h>
#include <inttypes.h>
#include <linux/ptp_clock.h>
#include <dirent.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <pthread.h>
#include <sched.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define PROBE_MAGIC 0x53594E5350524231ULL   /* "SYNSPRB1" */
#define REQ_BYTES   SYNSUS_PROPOSAL_PIECE_BYTES /* a request is a whole fragment */
#define DB_BATCH    8                        /* zero-copy: at most this many entries a doorbell (main loop) */

/*
 * The first 64 bytes of every piece = the first beat of the fragment's payload.
 * Bytes 0..31 are ours, host order (every host here is x86); 32..55 are the
 * dataplane's, six 4-byte stamps (bit 31 written, bits 29..0 the PHC's ns in
 * its second), zero until it writes them (SYNSUS_PROBE_OFF_* in synsus_regs.h pin
 * the offsets; docs/rev104.md 4).
 */
struct probe_hdr {
	uint64_t magic;
	uint32_t node;              /* the proposer */
	uint32_t seq;               /* its request number: (node, seq) is the id */
	uint64_t t0_ns;             /* created */
	uint64_t t1_ns;             /* handed to propose() */
	uint8_t  t_db[4];           /* the sender's NIC: the doorbell covering the entry arrived */
	uint8_t  t_issue[4];        /* the sender's NIC: the entry's DMA read was issued */
	uint8_t  t2_arrive[4];      /* the sender's NIC: the slot's DMA read finished */
	uint8_t  t3_tx[4];          /* the sender's NIC: the fragment was admitted */
	uint8_t  t_mac_rx[4];       /* the receiver's MAC took it */
	uint8_t  t4_rx[4];          /* the receiver's NIC: the header beat arrived */
	uint8_t  pad[8];
};
static_assert(offsetof(struct probe_hdr, t_db) == SYNSUS_PROBE_OFF_TS_DB, "synsus_regs.h");
static_assert(offsetof(struct probe_hdr, t_issue) == SYNSUS_PROBE_OFF_TS_ISSUE, "synsus_regs.h");
static_assert(offsetof(struct probe_hdr, t2_arrive) == SYNSUS_PROBE_OFF_TS_ARRIVE, "synsus_regs.h");
static_assert(offsetof(struct probe_hdr, t3_tx) == SYNSUS_PROBE_OFF_TS_TX, "synsus_regs.h");
static_assert(offsetof(struct probe_hdr, t_mac_rx) == SYNSUS_PROBE_OFF_TS_MAC_RX, "synsus_regs.h");
static_assert(offsetof(struct probe_hdr, t4_rx) == SYNSUS_PROBE_OFF_TS_RX, "synsus_regs.h");
static_assert(sizeof(struct probe_hdr) == 64, "one beat");

struct opts {
	const char *dev;
	const char *out;
	const char *series;         /* --series FILE: per-round commits, for the failure plots */
	const char *series_ms;      /* --series-ms FILE: the same per millisecond (long runs: E11's 30 minutes) */
	const char *hist;           /* --hist FILE: the whole commit-latency histogram (E1's CDF) */
	const char *loghash;        /* --loghash FILE: a CRC of the log, per 4096 rounds (local delivery's check) */
	int zc;
	const char *mode;           /* zc, copy or copyfast: SUMMARY and the startup line */
	int activate;
	uint32_t run_id;
	uint32_t membership;
	uint32_t rounds_ahead;
	uint64_t count;
	uint64_t interval_ns;       /* open loop: one request every so many ns; 0 = closed loop, as fast as the ring takes them */
	uint32_t seconds;           /* run this long, then the summary (0: until ^C or --count) */
	int poisson;                /* exponential inter-arrival times with the interval as the mean */
	int fail_fast;              /* --fail-fast: at our node's halt / leave, fail what has not gone out (see own_out) */
	int burst;                  /* --burst K: K requests at each arrival instant, the gaps K x longer (same mean rate) */
	int verbose;
	int monitor_s;
	int enable;                 /* timing on, no run: makes CUR_ROUND visible in --monitor */
	int pin_cpu;
	int workers;                /* threads for the peers' requests (zero-copy, no --out); -1: 2 then, else 0 */
	double lead_in_ms;          /* spinning before the first request (--lead-in-ms, default 300) */
	uint64_t out_min_ns;        /* --out-min-ns N: CSV lines only for requests of t6 - t0 >= N (the tail alone) */
	uint32_t out_every;         /* --out-every N: CSV lines only for requests whose seq is a multiple of N */
};

static struct opts o = {
	.dev = "/dev/synsus0", .mode = "copy", .membership = 0x7, .rounds_ahead = 2500, .count = 0,
	.interval_ns = 200000, .pin_cpu = -1, .workers = -1, .lead_in_ms = 300,
};

static struct synsus_dev dev;
static volatile sig_atomic_t stop_flag;
static int consumer_cpu = -1, producer_cpu = -1;   /* pick_cores(), below */
static void pin_this_thread(int cpu);
static FILE *out;

static void on_signal(int sig)
{
	(void)sig;
	stop_flag = 1;
}

/* ---- the clock: CLOCK_MONOTONIC_RAW mapped onto this NIC's PHC ----
 * (control/synsus_clock.h). A hardware stamp is {sec[15:0], ns[31:0]}: its
 * seconds are completed from the PHC's now. */
static inline uint64_t now_ns(void)
{
	return synsus_clock_now();
}

/* A 4-byte probe stamp (bit 31 written, bits 29..0 the PHC's ns within its
 * second) as PHC ns: the second is the one that puts the stamp nearest to
 * `now`, which is right while the stamp is within half a second of it (a
 * record is seen microseconds after its stamps). 0 if never written. */
static uint64_t ts32_ns(const uint8_t *p, uint64_t now)
{
	uint32_t v = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
	uint64_t t;

	if (!(v & SYNSUS_PROBE_TS_WRITTEN))
		return 0;
	t = now / 1000000000ULL * 1000000000ULL + (v & SYNSUS_PROBE_TS_NS_MASK);
	if (t > now + 500000000ULL)       t -= 1000000000ULL;
	else if (t + 500000000ULL < now)  t += 1000000000ULL;
	return t;
}

/* Whether the dataplane wrote a stamp (the cluster may run without CFG_PROBE). */
static int stamped(const uint8_t *p)
{
	return p[0] & 0x80;
}

/* ---- histograms ----
 * Every segment goes into a histogram of 10 ns bins up to 4 ms (3.2 MB):
 * O(1) per sample, exact percentiles to 10 ns, no allocation and no sort on
 * the consumer's path - sample arrays with a realloc under a lock stalled
 * the consumer for a page fault at a time, and sorting a second of samples
 * at 1.75M peer requests/s is a second of CPU. Two windows alternate: the
 * consumer fills win[active], the reporter swaps once a second (one lock,
 * nanoseconds), reads the other, folds it into cum (the whole run) and
 * clears it. app->nic and decide->app cross from a host clock to the PHC
 * and may read negative; a negative value counts in `below`. */
#define HIST_BIN_NS 10
#define HIST_BINS   400000
struct hist {
	uint64_t n, below, above, sum;
	int64_t min, max;
	uint64_t bins[HIST_BINS];   /* 64-bit (2026-11-01): a 24-h run puts ~2e11 hops into ~10 bins; 32 bits wrapped within hours */
};
enum { H_COMMIT, H_COMMIT_H, H_PROPOSE, H_APP_NIC, H_NIC_WIRE, H_HOP, H_RX_DECIDE, H_DECIDE_APP, H_TOTAL, H_GAP, H_N };
static const char *hist_name[H_N] = { "commit latency", "  from hand-over", "propose()", "  app->nic", "  nic->wire", "  hop",
                                      "  rx->decide", "  decide->app", "  total", "record gap" };
static struct hist *win[2], *cum;
static int active;
/* The producer's propose() histogram, double-buffered too, but with no lock:
 * the PRODUCER swaps it, when the reporter asks (prod_swap_req), between two
 * requests, and hands the filled one over in prod_filled. Until 2026-10-07 it
 * took a mutex per request, and that mutex sat in one cache line with
 * stats_lock, which the consumer takes once a record: every request paid a
 * cache miss, 38 % of the producer's time at 2 M requests/s, and the
 * producer could not hold 90 % of 8000/16. If the producer does not answer
 * within 2 ms (it is not sending: closed loop on a full ring, or done) its
 * window simply stays where it is and goes into a later second. */
static struct hist *prod_win[2];
static int prod_active;                 /* the producer's alone */
static int prod_swap_req __attribute__((aligned(64)));
static struct hist *prod_filled;
static pthread_mutex_t stats_lock __attribute__((aligned(64))) = PTHREAD_MUTEX_INITIALIZER;   /* once per record, once per second */

static void hist_clear(struct hist *h)
{
	memset(h->bins, 0, sizeof h->bins);
	h->n = h->below = h->above = h->sum = 0;
	h->min = INT64_MAX;
	h->max = INT64_MIN;
}

static inline void hist_add(struct hist *h, int64_t v)
{
	if (v < 0)
		h->below++;
	else if (v >= (int64_t)HIST_BINS * HIST_BIN_NS)
		h->above++;
	else
		h->bins[v / HIST_BIN_NS]++;
	h->n++;
	h->sum += v;
	if (v < h->min) h->min = v;
	if (v > h->max) h->max = v;
}

static void hist_merge(struct hist *to, const struct hist *from)
{
	size_t i;

	for (i = 0; i < HIST_BINS; i++)
		to->bins[i] += from->bins[i];
	to->n += from->n; to->below += from->below; to->above += from->above; to->sum += from->sum;
	if (from->min < to->min) to->min = from->min;
	if (from->max > to->max) to->max = from->max;
}

/* The q-th per-mille sample, in us. Below-range samples count as the
 * minimum, above-range as the maximum. */
static double hist_pct(const struct hist *h, unsigned q)
{
	uint64_t want = h->n ? (h->n * q) / 1000 : 0, seen = h->below;
	size_t i;

	if (!h->n)
		return 0.0;
	if (want < h->below)
		return h->min / 1e3;
	for (i = 0; i < HIST_BINS; i++) {
		seen += h->bins[i];
		if (seen > want)
			return (i * HIST_BIN_NS + HIST_BIN_NS / 2) / 1e3;
	}
	return h->max / 1e3;
}

static void hist_report(const char *name, const struct hist *h)
{
	if (!h->n) {
		printf("%-16s no samples\n", name);
		return;
	}
	printf("%-16s n=%" PRIu64 "  min %.2f  p50 %.2f  p90 %.2f  p99 %.2f  p99.9 %.2f  max %.2f  mean %.2f  (us)\n",
	       name, h->n, h->min / 1e3, hist_pct(h, 500), hist_pct(h, 900), hist_pct(h, 990), hist_pct(h, 999),
	       h->max / 1e3, (double)h->sum / h->n / 1e3);
}

static void hists_init(void)
{
	int k;

	win[0] = calloc(H_N, sizeof(struct hist));
	win[1] = calloc(H_N, sizeof(struct hist));
	cum = calloc(H_N, sizeof(struct hist));
	if (!win[0] || !win[1] || !cum) {
		perror("calloc");
		exit(1);
	}
	for (k = 0; k < H_N; k++) {                     /* touch every page now, not on the consumer's path */
		hist_clear(&win[0][k]); hist_clear(&win[1][k]); hist_clear(&cum[k]);
	}
	prod_win[0] = calloc(1, sizeof(struct hist));
	prod_win[1] = calloc(1, sizeof(struct hist));
	if (!prod_win[0] || !prod_win[1]) {
		perror("calloc");
		exit(1);
	}
	hist_clear(prod_win[0]); hist_clear(prod_win[1]);
}

/* The peer workers' state (see "the peers' requests" below): here, for the reporter. */
struct peer_stats {
	uint64_t reqs, unstamped, disordered;
	uint64_t stale;                 /* a worker so far behind that the payload ring may have lapped the page: skipped */
};
static struct peer_stats peer_inline;   /* the consumer's, without workers */

struct work {
	struct synsus_record r;
	uint64_t t5, t6, t_land, t_lfrag, t_lctrl;
	const uint8_t *(*page)(void *, uint64_t, uint32_t, uint32_t);
	void *ctx;
	volatile int *release;          /* the kernel paths' read buffer: cleared when done; NULL in place (zero-copy) */
};
#define WQ_N 16384                      /* records: 33 ms at 2 us rounds */
#define MAX_WORKERS 8
struct worker {
	uint64_t head __attribute__((aligned(64)));     /* written by the consumer */
	uint64_t dropped;                               /* the queue was full: the consumer's */
	uint64_t tail __attribute__((aligned(64)));     /* written by the worker */
	struct peer_stats st;
	pthread_mutex_t lock __attribute__((aligned(64)));      /* the worker's per record, the reporter's once a second */
	struct hist *win[2];
	int active;
	int cpu;
	pthread_t tid;
	struct work q[WQ_N];
};
static struct worker *workers;
static int nworkers;
static volatile int workers_stop;       /* set once the consumer has finished: drain, then return */

static struct peer_stats peer_sum(uint64_t *dropped)
{
	struct peer_stats s = peer_inline;
	int i;

	if (dropped)
		*dropped = 0;
	for (i = 0; i < nworkers; i++) {
		s.reqs += workers[i].st.reqs;
		s.unstamped += workers[i].st.unstamped;
		s.disordered += workers[i].st.disordered;
		s.stale += workers[i].st.stale;
		if (dropped)
			*dropped += workers[i].dropped;
	}
	return s;
}

/* The reporter's turn: swap the windows, return the one just filled. */
static struct hist *hists_swap(void)
{
	struct hist *filled;

	uint64_t give_up;

	pthread_mutex_lock(&stats_lock);
	filled = win[active];
	active ^= 1;
	pthread_mutex_unlock(&stats_lock);
	for (int i = 0; i < nworkers; i++) {
		struct worker *w = &workers[i];
		struct hist *wf;

		pthread_mutex_lock(&w->lock);
		wf = w->win[w->active];
		w->active ^= 1;
		pthread_mutex_unlock(&w->lock);
		for (int k = H_APP_NIC; k <= H_TOTAL; k++) {
			hist_merge(&filled[k], &wf[k]);
			hist_clear(&wf[k]);
		}
	}
	__atomic_store_n(&prod_swap_req, 1, __ATOMIC_RELEASE);
	give_up = now_ns() + 2000000;
	while (__atomic_load_n(&prod_swap_req, __ATOMIC_ACQUIRE) && now_ns() < give_up)
		usleep(20);
	{
		int one = 1;
		/* withdraw the request; if that fails the producer swapped after all */
		if (__atomic_compare_exchange_n(&prod_swap_req, &one, 0, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
			return filled;
	}
	/* fold the producer's window into the consumer's slot for H_PROPOSE (empty there) */
	hist_merge(&filled[H_PROPOSE], prod_filled);
	hist_clear(prod_filled);
	return filled;
}

/* ---- shared state between the producer and the consumer ---- */
#define OWN_N 65536                  /* far more than can be in flight */
static struct probe_hdr own[OWN_N];  /* our requests' headers, by seq: t0 and t1 */
static uint32_t ring_base;           /* the proposal ring's producer when we started: request i is entry ring_base + i */
/* --fail-fast (2026-10-18, E11, the author): our node knows exactly when it is out of the cluster (its own HALT or
 * LEAVE record) and exactly which of its requests went out before (TX_PAY_FRAMES). Without it the requests still
 * in the proposal ring wait until the node is brought back (~5 ms under the incast) and commit then, and the
 * application sees milliseconds; with it the consumer, at our halt / leave, sets own_out, waits for the producer
 * to ring what it posted and park, flushes the ring (PROP_FLUSH drops everything not yet on the wire) and fails
 * those requests at once (aborted_flush); while own_out the producer fails every new request at once (aborted,
 * like a rejection: no request number), until our JOIN. Failed requests have no latency; they are counted. */
static volatile int own_out, prod_parked;
static uint64_t aborted, aborted_flush;

/* Our frames on the wire since the start, from the 32-bit TX_PAY_FRAMES: the consumer adds each 32-bit difference
 * to a 64-bit count (it reads the register at every halt / leave and every 2^20 records, far fewer frames than
 * 2^32 apart; the bare difference from the start wrapped at 2^32 frames, 40 minutes at 1.8 M/s). */
static uint64_t tx_sent64;
static uint32_t tx_last;
static uint64_t tx_sent(void)
{
	uint32_t r = dev.regs[SYNSUS_REG_TX_PAY_FRAMES / 4];

	tx_sent64 += (uint32_t)(r - tx_last);
	tx_last = r;
	return tx_sent64;
}
/* How far the producer was behind its schedule when it handed a request:
 * an open-loop measurement is only that if this stays small (t0 is the
 * scheduled time, so a producer behind schedule shows up as latency). */
/* The producer's per-request state, on cache lines of its own, apart from what the consumer reads every
 * record (ring_base, nworkers sat in the line `proposed` is written in every request: a miss each way per
 * request, which held a producer that had fallen behind at ~3.3 M/s, below 90 % of 2 us; 2026-11-01). */
static struct __attribute__((aligned(128))) {   /* a whole number of lines: nothing else in them */
	uint64_t proposed;
	uint64_t rejected;               /* open loop: the ring was full, the request was not sent */
	uint64_t sched_late, sched_lag_max;      /* sends > 20 us behind; the worst lag, ns */
	uint64_t sched_stalls, sched_lag_max_at; /* episodes of lateness (one stall makes many late sends); when the worst was, ns after t0 */
} pst;
/* The producer waits for this: the consumer resets its cursor to the
 * hardware's next record when it starts, and a record written before that
 * is skipped - if it committed one of our first requests, the own-request
 * count stays behind for the whole run (S5, 2026-10-05: the consumer
 * reached its core ~150 us after the producer started; 12 requests, +133 us
 * on every own latency). */
static int consumer_ready;
/* LOCAL DELIVERY (docs/local_delivery.md, 2026-11-01): our own requests are named exactly. A commit
 * record's own_first .. + frag_count[self] - 1 are proposal-ring entries, request number = entry - ring_base,
 * and they are read back where we wrote them (zero-copy: synsus_zc_own; kernel paths: read() copies them like the
 * peers'), so each piece's probe header must carry the request number it should: own_bad counts those that do
 * not (a stale or overwritten entry - the 2026-10-04 MRRS bug would show here). Latency comes from the
 * delivered piece's own t0 / t1. A HALT or LEAVE leaves rounds open (own_open); each is settled by an OUTCOME
 * from the control plane: own_late committed late (latency to the outcome, own_late_*_us, not in the
 * histograms), own_failed not committed, own_unknown nobody could say. own_gap: entries no record named (lost
 * records, a flush: --fail-fast's are also in aborted_flush). Until 2026-11-01 the bench counted
 * frag_count[self] off in order and resynchronised heuristically after a loss or halt (own_synced). */
/* The consumer's per-record and per-request counts, on cache lines of their own: next to the producer's
 * globals (proposed, sched_late) they cost the producer a miss a request, and a producer behind its schedule
 * (writing sched_late every request) then stayed behind - at 90 % of 2 us, D = 2 it settled at 3.3 M/s for a
 * whole run, or lost a third of a second at the start (2026-11-01, perf: the hot loads and stores were these). */
static struct __attribute__((aligned(128))) {   /* a whole number of lines: nothing else in them */
	uint64_t committed;
	uint64_t next;                   /* the request after the last one a record named */
	uint64_t checked, bad, gap, open, late, failed, unknown, unseen;
	double late_sum_us, late_max_us;
	uint64_t records_seen, seen_late, last_record_ns;
} ost;

static uint64_t own_req(uint32_t entry)
{
	return ost.next + (uint64_t)(int64_t)(int32_t)(entry - (uint32_t)(ring_base + ost.next));
}
/* Records seen more than 50 us after their decision (normal: 0.5 us): the
 * consumer was off its core for that long. Counted, NOT excluded - they are
 * real latency. (Until 2026-10-05 this flag excluded samples, because then
 * the bench's clock was CLOCK_REALTIME and ntpd stepped it; with the clock
 * mapped from CLOCK_MONOTONIC_RAW nothing steps it, and excluding would only
 * hide the tail.) */
#define SEEN_LATE_NS 50000

/* ---- the CSV ----
 * The consumer must never block: the verdict ring laps in 2 ms and a write()
 * to a disk-backed /tmp can stall for longer than that on writeback. So the
 * consumer formats each line into a ring in memory and a writer thread
 * drains it to the file; if the ring is full the line is dropped and counted. */
#define CSV_RING (64u << 20)
static char *csv_ring;
static volatile size_t csv_head, csv_tail;     /* producer writes head, writer reads tail */
static uint64_t csv_dropped;

/* One CSV line: t0..t6, then the finer stamps (docs/rev104.md 4.4): the
 * request's t_db, t_issue, t_mac_rx (peers only), and its round's landed,
 * last_frag, last_ctrl. Empty where not known. */
#define CSV_T 13
static void csv_line(uint32_t node, uint32_t seq, uint64_t round, const uint64_t t[CSV_T])
{
	char line[400];
	int len, i;
	size_t head, tail, free_space;

	if (!out)
		return;
	/* --out-min-ns (2026-10-15, the tail floor): only the slow requests, so the bench keeps its normal
	 * shape (workers, no CSV load) and the lines are rare enough for a lock among the writers */
	if (o.out_min_ns && (!t[0] || t[6] - t[0] < o.out_min_ns))
		return;
	/* --out-every (2026-11-22, the breakdown at 90 % load): a sample by the sender's seq, which says nothing
	 * about the request's latency, so the sample is unbiased; the CSV writer keeps ~2 M lines/s, a node at 90 %
	 * of 2 us, D = 2 sees ~8 M peer requests/s. Same lock and workers as --out-min-ns. */
	if (o.out_every > 1 && seq % o.out_every)
		return;
	static pthread_mutex_t csv_lock = PTHREAD_MUTEX_INITIALIZER;
	if (o.out_min_ns || o.out_every > 1)
		pthread_mutex_lock(&csv_lock);
	len = snprintf(line, sizeof line, "%u,%u,%" PRIu64, node, seq, round);
	for (i = 0; i < CSV_T; i++)
		if (t[i]) len += snprintf(line + len, sizeof line - len, ",%" PRIu64, t[i]);
		else      line[len++] = ',';
	line[len++] = '\n';

	head = csv_head;
	tail = csv_tail;
	free_space = CSV_RING - (head - tail);
	if (free_space <= (size_t)len) {
		csv_dropped++;
	} else {
		for (i = 0; i < len; i++)
			csv_ring[(head + i) % CSV_RING] = line[i];
		__sync_synchronize();
		csv_head = head + len;
	}
	if (o.out_min_ns || o.out_every > 1)
		pthread_mutex_unlock(&csv_lock);
}

static void *csv_writer(void *arg)
{
	(void)arg;
	for (;;) {
		size_t head = csv_head, tail = csv_tail;
		if (head == tail) {
			if (stop_flag)
				return NULL;
			usleep(1000);
			continue;
		}
		__sync_synchronize();
		while (tail != head) {
			size_t off = tail % CSV_RING;
			size_t chunk = head - tail;
			if (chunk > CSV_RING - off) chunk = CSV_RING - off;
			fwrite(csv_ring + off, 1, chunk, out);
			tail += chunk;
		}
		csv_tail = tail;
	}
}

/* The core's other state changes, in the record stream (count_ack.md 12):
 * counted and logged, never taken for a commit - a halt's frag_count is its
 * row, not pages, and counting it as one would mismatch our own requests. */
static uint64_t ev_halt, ev_leave, ev_join;
static uint64_t join_round;       /* the last JOIN's effective round (gap_check: the quiet rounds before it) */

/* Rounds this node did not commit (the failure experiments, F1-F6): between
 * two commits the round ids should be consecutive - across a run change too,
 * where round E-1 is the one the activation costs. A gap is printed with the
 * time since the start, and summed; a record lost to a lap shows up as a gap
 * too (the "lost" count tells them apart). Round ids are PHC time, so the
 * gaps on different nodes line up without any host clock. */
static uint64_t report_t0;        /* the schedule's start: the per-second report and t= count from it */
static uint64_t gap_prev_round, gaps, gap_rounds, gap_max;
static uint32_t gap_prev_run;

static double since_start_s(void)
{
	return report_t0 ? ((int64_t)(now_ns() - report_t0)) / 1e9 : 0.0;
}

static void on_event(const struct synsus_record *r)
{
	static const char *kind[] = { "commit", "HALT", "LEAVE", "JOIN", "OUTCOME" };

	if (r->kind == SYNSUS_VERDICT_KIND_HALT) ev_halt++;
	else if (r->kind == SYNSUS_VERDICT_KIND_LEAVE) ev_leave++;
	else if (r->kind == SYNSUS_VERDICT_KIND_JOIN) {
		ev_join++, join_round = r->round_id;
		__atomic_store_n(&own_out, 0, __ATOMIC_RELEASE);   /* our core runs again (--fail-fast) */
	}
	if (r->kind == SYNSUS_VERDICT_KIND_HALT || r->kind == SYNSUS_VERDICT_KIND_LEAVE) {
		/* The rounds it left open: their requests wait for an OUTCOME (local delivery). */
		uint32_t end = r->own_first, i;
		uint64_t first = own_req(r->own_first), last;

		for (i = 0; i < 4; i++)
			end += r->own_sent[i];
		last = own_req(end);
		if (o.fail_fast && o.zc) {
			uint64_t t = now_ns();
			__atomic_store_n(&own_out, 1, __ATOMIC_SEQ_CST);
			while (!__atomic_load_n(&prod_parked, __ATOMIC_ACQUIRE) && now_ns() - t < 50000000ULL && !stop_flag)
				;
			synsus_dev_prop_flush(&dev);
		}
		pthread_mutex_lock(&stats_lock);
		if ((int64_t)(first - ost.next) > 0)
			ost.gap += first - ost.next;
		if ((int64_t)(last - ost.next) > 0) {
			ost.open += last - ((int64_t)(first - ost.next) > 0 ? first : ost.next);
			ost.next = last;
		}
		/* --fail-fast flushed what was posted and not yet sent: failed now, and
		 * the next commit's own_first starts after it (not a gap) */
		if (o.fail_fast && o.zc && pst.proposed > ost.next) {
			aborted_flush += pst.proposed - ost.next;
			ost.next = pst.proposed;
		}
		pthread_mutex_unlock(&stats_lock);
	}
	if (r->kind == SYNSUS_VERDICT_KIND_OUTCOME) {
		/* an open round settled: frag_count[self] of own_sent[0] committed */
		uint32_t n = r->own_sent[0], c = r->frag_count[r->self_index], i;
		uint64_t t = now_ns();

		pthread_mutex_lock(&stats_lock);
		ost.open -= n;
		if (r->reason == SYNSUS_OUTCOME_COMMITTED) {
			ost.late += c;
			ost.committed += c;
			ost.failed += n - c;
			for (i = 0; i < c && o.zc; i++) {
				const struct probe_hdr *h = (const struct probe_hdr *)synsus_zc_own(&dev, r, i);
				double us;

				if (!h || h->magic != PROBE_MAGIC)
					continue;
				us = (int64_t)(t - h->t0_ns) / 1e3;
				ost.late_sum_us += us;
				if (us > ost.late_max_us)
					ost.late_max_us = us;
			}
		} else if (r->reason == SYNSUS_OUTCOME_CUT) {
			ost.failed += n;
		} else {
			ost.unknown += n;
		}
		pthread_mutex_unlock(&stats_lock);
	}
	fprintf(stderr, "EVENT t=%.6f %s reason %u round %" PRIu64 " run 0x%x set 0x%02x used 0x%02x seq %" PRIu64
		" own %u+%u/%u/%u/%u\n",
		since_start_s(), r->kind < 5 ? kind[r->kind] : "?", r->reason, r->round_id, r->run_id, r->commit_set,
		r->used_set, r->seq, r->own_first, r->own_sent[0], r->own_sent[1], r->own_sent[2], r->own_sent[3]);
}

/* --series: what this node's application saw committed, round by round, for
 * the failure experiments' throughput plots (scripts/fo_cmp_plot.py): per round
 * one byte of commit set, then each node's committed request count; 0xff in
 * the first byte = this node committed nothing for that round (it was out, or
 * the round was the activation's quiet one). Indexed by round - the first
 * record's round; written raw at the end, the layout printed on the SERIES
 * line. Kept in memory: 1 + N bytes a round, 7.5 MB for 15 s at 8 us. */
static uint8_t *series;
static uint64_t series_first, series_rounds;
static uint32_t series_stride;

/* --series-ms (2026-10-18, the burst experiment's 30-minute runs, where --series at 2-us rounds would hold
 * 3.6 GB a node): per millisecond of round time (the round id is PHC time), the number of rounds that had a
 * commit record here, then each node's committed requests, uint32 each. Bins from the first record's round,
 * written raw at the end, the layout on the SERIESMS line. */
static uint32_t *sms;
static uint64_t sms_first, sms_bins;
static uint32_t sms_stride;

static void sms_add(const struct synsus_record *r)
{
	uint64_t i;
	uint32_t *p, k;

	if (!sms_first)
		sms_first = r->round_id;
	if (r->round_id < sms_first)
		return;
	i = (r->round_id - sms_first) * dev.info.round_ns / 1000000ULL;
	if (i >= sms_bins)
		return;
	p = sms + i * sms_stride;
	p[0]++;
	for (k = 0; k < r->node_count && k + 1 < sms_stride; k++)
		p[1 + k] += r->frag_count[k];
}

static void series_add(const struct synsus_record *r)
{
	uint64_t i;
	uint8_t *p;
	uint32_t k;

	if (!series_first)
		series_first = r->round_id;
	i = r->round_id - series_first;
	if (r->round_id < series_first || i >= series_rounds)
		return;
	p = series + i * series_stride;
	p[0] = r->commit_set;
	for (k = 0; k < r->node_count && k + 1 < series_stride; k++)
		p[1 + k] = r->frag_count[k] < 0xff ? (uint8_t)r->frag_count[k] : 0xfe;
}

static void gap_check(const struct synsus_record *r)
{
	if (gap_prev_round && r->round_id > gap_prev_round + 1) {
		uint64_t n = r->round_id - gap_prev_round - 1;

		gaps++;
		gap_rounds += n;
		/* The rounds right before a JOIN's effective round, up to the pipeline's depth, carry no payload by
		 * design (an activation's quiet rounds, count_ack.md 12): none of our requests went out in them and
		 * the own count is still exact. Resyncing there (until 2026-10-17) suspended own-request matching
		 * after every rejoin of a peer: in E9 at a rejoin every 100 ms, 1 % of the requests went unmeasured. */
		if (n > gap_max)
			gap_max = n;
		fprintf(stderr, "GAP t=%.6f %" PRIu64 " rounds not committed (%" PRIu64 "..%" PRIu64 ") run 0x%x -> 0x%x set 0x%02x\n",
			since_start_s(), n, gap_prev_round + 1, r->round_id - 1, gap_prev_run, r->run_id, r->commit_set);
	}
	gap_prev_round = r->round_id;
	gap_prev_run = r->run_id;
}

/* ---- the peers' requests: on the consumer, or on worker threads ----
 * At 2 us rounds and 90 % load a node sees ~8 M peer requests a second, and
 * each costs a page read and six histogram adds (~100 ns): one consumer
 * thread was at its limit there, and a short stall then put it behind for
 * good (2026-10-13: 40k-140k records seen > 50 us late and a max of 1.6 ms,
 * on one node at 90 or 99 % of 2 us, D = 2; the dataplane's segments were
 * normal). So with --workers N (2 by default, not with --out) the
 * consumer keeps what has to be in order - the record stream, our own
 * requests, t6 - and hands each commit record with peers' pages to a
 * worker, round-robin, through a queue of the worker's own; the worker
 * reads the pages in place and fills its own histograms, which the reporter
 * merges. t6 stays the consumer's: when the application saw the decision.
 * Records are independent of each other, so their order across workers
 * does not matter. Not with --out: the CSV ring has one writer. On the kernel
 * paths the pages are in the read() buffer, so the reader cycles through
 * RX_BUFS buffers and a worker hands its buffer back when done (at 2 us
 * rounds this work was a quarter of the reader's core, 2026-10-13). */
/* The peers' requests of one commit record: the whole journey of each. */
static void peer_requests(const struct synsus_record *r, uint64_t t5, uint64_t t6, uint64_t t_land, uint64_t t_lfrag,
			  uint64_t t_lctrl, struct hist *H, struct peer_stats *st,
			  const uint8_t *(*page)(void *, uint64_t, uint32_t, uint32_t), void *ctx)
{
	uint32_t self = r->self_index, k, f;

	for (k = 0; k < r->node_count; k++) {
		if (k == self || !(r->present_set & (1u << k)))
			continue;
		for (f = 0; f < r->frag_count[k]; f++) {
			const uint8_t *p = page(ctx, r->round_id, k, f);
			const struct probe_hdr *h = (const struct probe_hdr *)p;
			uint64_t t[CSV_T] = { 0 };

			if (!p || h->magic != PROBE_MAGIC)
				continue;
			st->reqs++;
			t[0] = h->t0_ns;
			t[1] = h->t1_ns;
			t[5] = t5;
			t[6] = t6;
			t[10] = t_land;
			t[11] = t_lfrag;
			t[12] = t_lctrl;
			if (!stamped(h->t2_arrive)) {           /* the cluster runs without CFG_PROBE */
				st->unstamped++;
				csv_line(k, h->seq, r->round_id, t);
				hist_add(&H[H_TOTAL], (int64_t)(t6 - t[0]));
				continue;
			}
			t[2] = ts32_ns(h->t2_arrive, t6);
			t[3] = ts32_ns(h->t3_tx, t6);
			t[4] = ts32_ns(h->t4_rx, t6);
			t[7] = ts32_ns(h->t_db, t6);
			t[8] = ts32_ns(h->t_issue, t6);
			t[9] = ts32_ns(h->t_mac_rx, t6);
			csv_line(k, h->seq, r->round_id, t);
			/* Only the hardware chain has to be ordered (four PHC stamps,
			 * two cards within PTP's tens of ns). t1 -> t2 and t5 -> t6 each
			 * cross from a host's clock model to the PHC and carry that
			 * model's error (tens of ns): they are kept SIGNED. */
			if (!(t[2] <= t[3] && t[3] <= t[4] && t[4] <= t[5])) {
				st->disordered++;               /* a stamp from another second, or a torn record */
				continue;
			}
			hist_add(&H[H_NIC_WIRE],   (int64_t)(t[3] - t[2]));
			hist_add(&H[H_HOP],        (int64_t)(t[4] - t[3]));
			hist_add(&H[H_RX_DECIDE],  (int64_t)(t[5] - t[4]));
			hist_add(&H[H_APP_NIC],    (int64_t)(t[2] - t[1]));
			hist_add(&H[H_DECIDE_APP], (int64_t)(t[6] - t[5]));
			hist_add(&H[H_TOTAL],      (int64_t)(t[6] - t[0]));
		}
	}
}

/* The consumer's side: never blocks; a full queue drops the record's peer
 * requests (counted: peer_dropped) rather than stall the record stream. */
static void dispatch(const struct synsus_record *r, uint64_t t5, uint64_t t6, uint64_t t_land, uint64_t t_lfrag, uint64_t t_lctrl,
		     const uint8_t *(*page)(void *, uint64_t, uint32_t, uint32_t), void *ctx, volatile int *release)
{
	static uint64_t next;
	struct worker *w = &workers[next++ % nworkers];
	uint64_t head = w->head;
	struct work *x;

	if (head - __atomic_load_n(&w->tail, __ATOMIC_ACQUIRE) >= WQ_N) {
		w->dropped++;
		return;
	}
	x = &w->q[head % WQ_N];
	x->r = *r;
	x->t5 = t5;
	x->t6 = t6;
	x->t_land = t_land;
	x->t_lfrag = t_lfrag;
	x->t_lctrl = t_lctrl;
	x->page = page;
	x->ctx = ctx;
	x->release = release;
	if (release)
		__atomic_add_fetch(release, 1, __ATOMIC_RELAXED);      /* the reader keeps off this buffer until it is 0 */
	__atomic_store_n(&w->head, head + 1, __ATOMIC_RELEASE);
}

/* ---- --loghash: is the log the same on every node? (local delivery, 2026-11-01) ----
 * Every node delivers its own pieces from its proposal ring and the peers'
 * from its payload ring; the log is the same everywhere only if those bytes
 * are. Per block of 4096 rounds (round_id >> 12, the same blocks on every node:
 * round ids are PHC time) a CRC32C over each committed round in order: its id,
 * its counts, then every node's pieces in node order, each without bytes 32..63
 * (the NICs write their stamps there: the sender's are only in the frame, the
 * receiver's only in its copy). One line a block, "block first_round rounds
 * crc"; scripts compare the blocks every node has whole. With --loghash the
 * producer fills each request's body from (node, request) so the bytes differ. */
static FILE *loghash_f;
static uint64_t lh_block = ~0ULL, lh_first, lh_rounds, lh_stale;
static uint32_t lh_crc;

__attribute__((target("sse4.2")))
static uint32_t crc32c(uint32_t c, const uint8_t *p, size_t n)
{
	for (; n >= 8; n -= 8, p += 8) {
		uint64_t v;
		memcpy(&v, p, 8);
		c = (uint32_t)__builtin_ia32_crc32di(c, v);
	}
	for (; n; n--, p++)
		c = __builtin_ia32_crc32qi(c, *p);
	return c;
}

static void loghash_flush(void)
{
	if (lh_block != ~0ULL)
		fprintf(loghash_f, "%" PRIu64 " %" PRIu64 " %" PRIu64 " %08x%s\n", lh_block, lh_first, lh_rounds, lh_crc,
			lh_stale ? " stale" : "");
}

static void loghash_round(const struct synsus_record *r, const uint8_t *(*page)(void *, uint64_t, uint32_t, uint32_t), void *ctx)
{
	uint32_t k, f;
	uint8_t hdr[8 + 2 * SYNSUS_VERDICT_MAX_NODES];

	if (r->round_id >> 12 != lh_block) {
		loghash_flush();
		lh_block = r->round_id >> 12;
		lh_first = r->round_id;
		lh_rounds = 0;
		lh_stale = 0;
		lh_crc = ~0u;
	}
	lh_rounds++;
	memcpy(hdr, &r->round_id, 8);
	for (k = 0; k < SYNSUS_VERDICT_MAX_NODES; k++)
		memcpy(hdr + 8 + 2 * k, &r->frag_count[k], 2);
	lh_crc = crc32c(lh_crc, hdr, sizeof hdr);
	for (k = 0; k < r->node_count; k++) {
		if (k != r->self_index && !(r->present_set & (1u << k))) {
			lh_crc = crc32c(lh_crc, (const uint8_t *)"MISSING", 7);   /* a local loss: this block will differ */
			continue;
		}
		for (f = 0; f < r->frag_count[k]; f++) {
			const uint8_t *p = k == r->self_index ? (o.zc ? synsus_zc_own(&dev, r, f) : page(ctx, r->round_id, k, f))
							      : page(ctx, r->round_id, k, f);
			if (!p) {
				lh_crc = crc32c(lh_crc, (const uint8_t *)"MISSING", 7);
				continue;
			}
			/* a peer's page in place already holds a later round: this checker fell more than
			 * the payload ring behind (the CRC is a core's worth at high load), not a delivery
			 * fault; the block is marked and not compared */
			if (o.zc && k != r->self_index) {
				uint64_t pr = 0;
				for (int b = 0; b < 8; b++)
					pr = pr << 8 | p[-SYNSUS_PAGE_PAYLOAD_OFFSET + 20 + b];
				if (pr != r->round_id)
					lh_stale = 1;
			}
			lh_crc = crc32c(lh_crc, p, 32);
			lh_crc = crc32c(lh_crc, p + 64, REQ_BYTES - 64);
		}
	}
}

/* the body of request (node, seq) under --loghash: 8-byte words of a splitmix64 stream */
static void loghash_fill(uint8_t *piece, uint32_t node, uint64_t seq)
{
	uint64_t x = ((uint64_t)node << 48) ^ seq;

	for (size_t i = sizeof(struct probe_hdr); i + 8 <= REQ_BYTES; i += 8) {
		uint64_t z = (x += 0x9e3779b97f4a7c15ULL);
		z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
		z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
		z ^= z >> 31;
		memcpy(piece + i, &z, 8);
	}
}

static void on_record(const struct synsus_record *r, const uint8_t *raw,
		      const uint8_t *(*page)(void *, uint64_t, uint32_t, uint32_t), void *ctx, volatile int *release)
{
	if (r->kind != SYNSUS_VERDICT_KIND_COMMIT) {
		on_event(r);
		return;
	}
	uint64_t t6 = now_ns();
	uint64_t t5 = ts32_ns(raw + SYNSUS_VERDICT_OFF_DECIDE_TS, t6);

	gap_check(r);
	if (loghash_f)
		loghash_round(r, page, ctx);
	if (series)
		series_add(r);
	if (sms)
		sms_add(r);
	/* the round's own stamps, on every CSV line of it */
	uint64_t t_land = ts32_ns(raw + SYNSUS_VERDICT_OFF_LANDED_TS, t6);
	uint64_t t_lfrag = ts32_ns(raw + SYNSUS_VERDICT_OFF_LAST_FRAG_TS, t6);
	uint64_t t_lctrl = ts32_ns(raw + SYNSUS_VERDICT_OFF_LAST_CTRL_TS, t6);
	uint32_t self = r->self_index, k, n;
	int late = (int64_t)(t6 - t5) > SEEN_LATE_NS;

	struct hist *H;

	if (late)
		ost.seen_late++;

	pthread_mutex_lock(&stats_lock);
	H = win[active];
	ost.records_seen++;
	if (dev.regs && !(ost.records_seen & ((1u << 20) - 1)))
		tx_sent();               /* keep the 64-bit count of our frames current (tx_sent) */
	if (ost.last_record_ns)
		hist_add(&H[H_GAP], t6 - ost.last_record_ns);
	ost.last_record_ns = t6;

	/* Our own requests: exactly the entries the record names, read where we
	 * wrote them (local delivery). The piece is the evidence: its probe
	 * header must be this request's, and its t0 / t1 give the latency. */
	{
		uint64_t first = own_req(r->own_first), seq;

		n = r->own_sent[0];
		if (n && (int64_t)(first - ost.next) > 0)
			ost.gap += first - ost.next;
		for (k = 0; k < n; k++) {
			const struct probe_hdr *h = (const struct probe_hdr *)(o.zc ? synsus_zc_own(&dev, r, k)
										   : page(ctx, r->round_id, self, k));
			seq = first + k;
			ost.checked++;
			if (!h || h->magic != PROBE_MAGIC || h->node != self || h->seq != (uint32_t)seq) {
				ost.bad++;
				continue;
			}
			ost.committed++;
			uint64_t t[CSV_T] = { h->t0_ns, h->t1_ns, 0, 0, 0, t5, t6, 0, 0, 0, t_land, t_lfrag, t_lctrl };
			hist_add(&H[H_COMMIT], t6 - t[0]);
			hist_add(&H[H_COMMIT_H], t6 - t[1]);
			csv_line(self, (uint32_t)seq, r->round_id, t);
		}
		if (n && (int64_t)(first + n - ost.next) > 0)
			ost.next = first + n;
	}

	/* the peers' requests: here, or on a worker */
	if (!nworkers)
		peer_requests(r, t5, t6, t_land, t_lfrag, t_lctrl, H, &peer_inline, page, ctx);
	pthread_mutex_unlock(&stats_lock);
	if (nworkers) {
		uint32_t peer_frags = 0;
		for (k = 0; k < r->node_count; k++)
			if (k != self && (r->present_set & (1u << k)))
				peer_frags += r->frag_count[k];
		if (peer_frags)
			dispatch(r, t5, t6, t_land, t_lfrag, t_lctrl, page, ctx, release);
	}

	if (o.verbose)
		printf("seq %" PRIu64 " round %" PRIu64 " run 0x%x commit 0x%02x present 0x%02x frags [%u %u %u] own_first %u\n",
		       r->seq, r->round_id, r->run_id, r->commit_set, r->present_set,
		       r->frag_count[0], r->frag_count[1], r->frag_count[2], r->own_first);
}

/* ---- the zero-copy path: the page in place, header skipped ---- */
static const uint8_t *zc_page(void *ctx, uint64_t round, uint32_t node, uint32_t frag)
{
	uint32_t len;
	const uint8_t *p = synsus_zc_page(ctx, round, node, frag, &len);
	return len >= sizeof(struct probe_hdr) ? p + SYNSUS_PAGE_PAYLOAD_OFFSET : NULL;
}

static void *zc_consumer(void *arg)
{
	struct synsus_record r;
	(void)arg;
	pin_this_thread(consumer_cpu);
	synsus_zc_reset_cursor(&dev);      /* now, not at map time 30 ms ago: that was 16 laps of the ring */
	__atomic_store_n(&consumer_ready, 1, __ATOMIC_RELEASE);

	while (!stop_flag) {
		const uint8_t *raw;
		if (synsus_zc_poll(&dev, &r, &raw)) {
			on_record(&r, raw, zc_page, &dev, NULL);
			synsus_zc_done(&dev, &r);   /* our entries back to the producer (local delivery) */
		}
		/* and otherwise spin: the core is ours */
	}
	return NULL;
}

/* A worker: the peers' pages of the records the consumer hands it. A page is
 * read in place, so a worker more than half the payload ring behind its
 * record skips it (counted: peer_stale) instead of reading a later round's
 * page under this record's name. */
static void *peer_worker(void *arg)
{
	struct worker *w = arg;
	const uint64_t stale_ns = ((uint64_t)1 << dev.info.pay_depth_log2) * dev.info.round_ns / 2;

	pin_this_thread(w->cpu);
	for (;;) {
		uint64_t tail = w->tail;
		struct work *x;

		if (tail == __atomic_load_n(&w->head, __ATOMIC_ACQUIRE)) {
			if (workers_stop)
				return NULL;
			continue;               /* spin: the core is ours */
		}
		x = &w->q[tail % WQ_N];
		if (!x->release && now_ns() - x->t6 > stale_ns) {
			w->st.stale++;          /* in place, and the payload ring may have lapped it */
		} else {
			pthread_mutex_lock(&w->lock);
			peer_requests(&x->r, x->t5, x->t6, x->t_land, x->t_lfrag, x->t_lctrl, w->win[w->active], &w->st,
				      x->page, x->ctx);
			pthread_mutex_unlock(&w->lock);
		}
		if (x->release)
			__atomic_sub_fetch(x->release, 1, __ATOMIC_RELEASE);
		__atomic_store_n(&w->tail, tail + 1, __ATOMIC_RELEASE);
	}
}

static void workers_init(void)
{
	int i, b, k;

	if (!nworkers)
		return;
	workers = aligned_alloc(64, sizeof(struct worker) * nworkers);
	if (!workers) {
		perror("workers");
		exit(1);
	}
	memset(workers, 0, sizeof(struct worker) * nworkers);
	for (i = 0; i < nworkers; i++) {
		pthread_mutex_init(&workers[i].lock, NULL);
		for (b = 0; b < 2; b++) {
			workers[i].win[b] = calloc(H_N, sizeof(struct hist));
			if (!workers[i].win[b]) {
				perror("calloc");
				exit(1);
			}
			for (k = 0; k < H_N; k++)
				hist_clear(&workers[i].win[b][k]);      /* every page now, not on the worker's path */
		}
	}
}

/* ---- the kernel path: read() concatenated each node's pieces ---- */
struct copy_ctx {
	struct synsus_delivery *d;
	const uint8_t *payload;
};

static const uint8_t *copy_page(void *ctx, uint64_t round, uint32_t node, uint32_t frag)
{
	struct copy_ctx *c = ctx;
	(void)round;
	if ((uint64_t)(frag + 1) * REQ_BYTES > c->d->node_len[node])
		return NULL;            /* a piece shorter than a request: not ours */
	return c->payload + c->d->node_off[node] + (size_t)frag * REQ_BYTES;
}

/* read() copies rounds into a buffer; with workers the buffer stays theirs
 * until they have read the peers' requests out of it, so the reader cycles
 * through RX_BUFS of them (and waits, never reads into one still in use).
 * Few and small enough to stay in the cache: 256 of them made every read()
 * copy into cold memory and the reader slower than with one (2026-10-13).
 * copybatch: up to RX_BATCH rounds a read() (SYNSUS_IOC_SET_RX_BATCH). */
#define RX_BUFS 8
#define RX_BATCH 16
static void *copy_consumer(void *arg)
{
	const int batch = !strcmp(o.mode, "copybatch") ? RX_BATCH : 1;
	/* the most one delivery can carry: every node's region full; a batch at least 128 KiB */
	size_t one = sizeof(struct synsus_delivery) + (size_t)dev.info.node_count * dev.info.region_pages * REQ_BYTES;
	size_t cap = batch > 1 && one < (128u << 10) ? (128u << 10) : one;
	uint8_t *bufs = malloc(cap * RX_BUFS);
	struct copy_ctx (*ctx)[RX_BATCH] = calloc(RX_BUFS, sizeof(*ctx));
	static volatile int busy[RX_BUFS];     /* static: the workers drain after this thread returns */
	uint64_t last_seq = 0, next = 0;
	(void)arg;
	if (!bufs || !ctx) {
		perror("rx buffers");
		exit(1);
	}
	/* the device's setting, so every kernel-path run sets it (back to 1 too);
	 * a module before 2026-10-13 has no such ioctl and reads one round a call */
	{
		int ret = synsus_dev_set_rx_batch(&dev, batch);
		if (ret && !(ret == -ENOTTY && batch == 1)) {
			fprintf(stderr, "SYNSUS_IOC_SET_RX_BATCH: %s (load the module of 2026-10-13)\n", strerror(-ret));
			exit(1);
		}
	}
	pin_this_thread(consumer_cpu);
	synsus_dev_reset_cursor(&dev);
	__atomic_store_n(&consumer_ready, 1, __ATOMIC_RELEASE);

	while (!stop_flag) {
		const int b = next % RX_BUFS;
		uint8_t *buf = bufs + b * cap;
		size_t off;
		int n;

		while (__atomic_load_n(&busy[b], __ATOMIC_ACQUIRE) && !stop_flag)
			;
		n = synsus_dev_recv_copy(&dev, buf, cap);
		if (n == -EINTR || n == -EAGAIN)      /* EAGAIN: copybatch polls with O_NONBLOCK */
			continue;
		if (n == -EIO) {
			/* The pages of the record we were on are gone: the payload ring
			 * holds 64 rounds (512 us at 8 us) and we were further behind
			 * (S4, 2026-10-06: a 1.6 ms stall, the page of round R carried
			 * R + 128). The driver still calls that -EIO; until it skips
			 * ahead itself, do it here and count it as lost, like the
			 * zero-copy poller's lap. */
			synsus_dev_reset_cursor(&dev);
			dev.zc_lapped++;
			continue;
		}
		if (n < 0) {
			fprintf(stderr, "read: %s\n", strerror(-n));
			break;
		}
		off = 0;
		for (int i = 0; off < (size_t)n && i < RX_BATCH; i++) {
			struct synsus_delivery *d = (struct synsus_delivery *)(buf + off);
			struct copy_ctx *c = &ctx[b][i];
			struct synsus_record r;

			c->d = d;
			c->payload = buf + off + sizeof(*d);
			synsus_record_decode(d->record, &r);
			/* The driver skips ahead by itself when the verdict or the payload
			 * ring lapped us (2026-10-06) and says nothing: a gap in seq is the
			 * only trace. Count it like a lap of the zero-copy poller, so the
			 * own-request count resynchronises and `lost` shows it. */
			if (r.kind != SYNSUS_VERDICT_KIND_OUTCOME) {     /* (an outcome has its own seq) */
				if (last_seq && r.seq != last_seq + 1)
					dev.zc_lapped++;
				last_seq = r.seq;
			}
			on_record(&r, d->record, copy_page, c, nworkers ? &busy[b] : NULL);
			off += SYNSUS_DLV_SIZE(d);
		}
		next++;
	}
	return NULL;               /* the buffers: the workers may still drain them; freed at exit */
}

/* ---- the producer ---- */
/* seq: the request number, 64 bits (the header keeps its low 32). As uint32_t (until 2026-10-18) `proposed`
 * wrapped at 2^32 requests - an hour at 1.8 M/s (E10's 12-hour run) - and SUMMARY's proposed / offered_rps read
 * 2.2e9 / 0.61 M/s instead of 6.5e9 / 1.8 M/s; the own-request matching (seq % OWN_N) was not affected. */
static int propose_one(uint64_t seq, uint8_t *piece, uint64_t t0, uint64_t now)
{
	struct probe_hdr *h = (struct probe_hdr *)piece;
	int ret;

	h->magic = PROBE_MAGIC;
	h->node = dev.info.node_id;
	h->seq = (uint32_t)seq;
	h->t0_ns = t0;              /* created; a real application builds its batch between t0 and t1 */
	if (o.loghash)
		loghash_fill(piece, h->node, seq);
	memset(h->t_db, 0, 32);         /* the dataplane's stamps: 32..63 */
	for (;;) {
		h->t1_ns = now;         /* the caller's clock read, the moment it decided to send */
		/* Published BEFORE the doorbell: the record committing this request
		 * can arrive 13 us after it, and the consumer must already find
		 * own[seq] and see proposed > seq. Publishing after propose() lost
		 * the race on the first request (the sample array's first realloc
		 * sat in between) and the consumer then charged every record to the
		 * request before it: commit latency read one interval too high for
		 * the whole run (2026-10-04). */
		own[seq % OWN_N] = *h;
		pst.proposed = seq + 1;
		/* zero-copy: the entry only; the main loop rings the doorbell (DB_BATCH) */
		ret = o.zc ? synsus_zc_post(&dev, piece, REQ_BYTES) : synsus_dev_propose_copy(&dev, piece, REQ_BYTES);
		if (ret != -EAGAIN || stop_flag)
			break;
		if (o.zc)
			synsus_zc_doorbell(&dev);  /* full: whatever is posted must reach the NIC to drain */
		pst.proposed = seq;         /* not in the ring yet */
		/* Open loop (an interval): the ring is full, the request is lost,
		 * the schedule goes on - that is what an overloaded node looks
		 * like, and the rejection rate is the measurement. Closed loop
		 * (no interval): wait for a slot. */
		if (o.interval_ns)
			return -EAGAIN;
		now = now_ns();
	}
	if (ret < 0) {
		pst.proposed = seq;
		return ret;
	}
	/* The producer's own histogram, not stats_lock's: the consumer holds
	 * that for a whole record (dozens of peer requests at full load), and a
	 * producer waiting on it fell milliseconds behind its schedule with
	 * three nodes sending (2026-10-05). Swapped by the producer itself (see
	 * prod_swap_req). */
	hist_add(prod_win[prod_active], now_ns() - h->t1_ns);
	return 0;
}

/* ---- --mode copybatch: the requests already due, one write() ----
 * At 2 us rounds a node commits up to 4.5 M requests/s; one write() a request
 * (~0.5 us) held the producer to ~1.7 M/s (2026-10-13). The batch fills only
 * with requests whose time has come (the main loop looks at the next one's due
 * time), so on schedule it is one request and adds no wait; behind schedule,
 * or in a Poisson burst, the due ones go together. */
#define TX_BATCH 16
static uint8_t *batch_buf;
static uint32_t batch_n;

static void batch_add(uint64_t t0, uint64_t now)
{
	struct probe_hdr *h = (struct probe_hdr *)(batch_buf + (size_t)batch_n * REQ_BYTES);

	h->magic = PROBE_MAGIC;
	h->node = dev.info.node_id;
	h->seq = (uint32_t)(pst.proposed + batch_n);
	h->t0_ns = t0;
	if (o.loghash)
		loghash_fill((uint8_t *)h, h->node, pst.proposed + batch_n);
	h->t1_ns = now;
	memset(h->t_db, 0, 32);
	own[(pst.proposed + batch_n) % OWN_N] = *h;   /* published before the write, as propose_one() does */
	batch_n++;
}

/* Returns 0 or a negative errno other than EAGAIN; a short write's remainder
 * is rejected (open loop: the ring was full). */
static int batch_flush(void)
{
	uint64_t base = pst.proposed, now;
	uint32_t k, j;
	int ret;

	if (!batch_n)
		return 0;
	pst.proposed = base + batch_n;
	ret = synsus_dev_propose_copy(&dev, batch_buf, (size_t)batch_n * REQ_BYTES);
	if (ret < 0 && ret != -EAGAIN) {
		pst.proposed = base;
		batch_n = 0;
		return ret;
	}
	k = ret > 0 ? (uint32_t)(ret / REQ_BYTES) : 0;
	pst.proposed = base + k;
	pst.rejected += batch_n - k;
	now = now_ns();
	for (j = 0; j < k; j++)
		hist_add(prod_win[prod_active], now - ((struct probe_hdr *)(batch_buf + (size_t)j * REQ_BYTES))->t1_ns);
	batch_n = 0;
	return 0;
}

/* Request i's due time: Poisson (exponential gaps around the interval) or periodic. --burst K (2026-10-17, the
 * burst experiment): a compound process, K requests due at each instant and the instants K intervals apart on
 * average, so the mean rate is the same and only its burstiness changes. */
static uint64_t next_due(uint64_t prev, uint64_t t0, uint64_t i, uint64_t *rng)
{
	double u;
	const uint64_t k = o.burst > 1 ? (uint64_t)o.burst : 1;

	if (i % k) return prev;
	if (!o.poisson)
		return t0 + i * o.interval_ns;
	*rng ^= *rng << 13; *rng ^= *rng >> 7; *rng ^= *rng << 17;           /* xorshift64 */
	u = (double)(*rng >> 11) / 9007199254740992.0;                      /* (0, 1) */
	return prev + (uint64_t)(-log(1.0 - u) * (double)o.interval_ns * (double)k);
}

/* ---- cores ---- */
static int nic_numa_node(const char *devpath)
{
	char sys[512];
	const char *name = strrchr(devpath, '/') ? strrchr(devpath, '/') + 1 : devpath;
	FILE *f;
	int node = -1;

	snprintf(sys, sizeof sys, "/sys/class/synsus/%s/device/../numa_node", name);
	f = fopen(sys, "r");
	if (f) {
		if (fscanf(f, "%d", &node) != 1) node = -1;
		fclose(f);
	}
	return node;
}

/* All of this process's memory on the NIC's NUMA node, and none of it under
 * automatic NUMA balancing. On the two-node Xeons (S1, S3, S4) the kernel's
 * task_numa_work unmaps the bench's pages every scan period to sample where
 * they are used and then migrates them: one 20 s run at 10 % load on S3 took
 * 81k NUMA hinting faults and 1461 page migrations, and the pinned producer and
 * consumer stalled for 1-6 ms at a time (the verdict ring lapped, own latency
 * read 1.5 ms; 2026-10-06). The GPU servers have one node and never showed it.
 * The scan skips a mapping whose policy lacks MPOL_F_MOF, which an explicit
 * MPOL_BIND does; set here, before any thread or buffer exists, every thread
 * inherits it. kernel.numa_balancing is machine-wide on shared hosts and stays
 * as it is. */
static void bind_memory_to_nic_node(void)
{
	int node = nic_numa_node(o.dev);
	unsigned long mask;

	if (node < 0 || node >= (int)(8 * sizeof mask))
		return;
	mask = 1UL << node;
	if (syscall(SYS_set_mempolicy, 2 /* MPOL_BIND */, &mask, 8 * sizeof mask + 1))
		perror("set_mempolicy");
}

/* --mode copybusy: the driver's poller spins (poll_us = 0) on a core of its
 * own. poll_us is our module's parameter (it touches nothing else on the
 * host); the poller sleeps whenever nobody waits in read(), so a bench killed
 * before it restores the value leaves no spinning thread behind. */
#define POLL_US_PARAM "/sys/module/mqnic_app_synsus/parameters/poll_us"
static int saved_poll_us = -1;

static int set_poll_us(int v)
{
	FILE *f = fopen(POLL_US_PARAM, "r+");
	int old = -1;

	if (!f)
		return -1;
	if (fscanf(f, "%d", &old) != 1)
		old = -1;
	rewind(f);
	fprintf(f, "%d\n", v);
	fclose(f);
	return old;
}

/* Pin the poller thread of our device (synsus<N>-poll, N from /dev/synsus<N>) to cpu. */
static void pin_poller(int cpu)
{
	char want[32], comm[64], path[300];
	const char *n = strrchr(o.dev, 'r');
	DIR *proc = opendir("/proc");
	struct dirent *e;

	snprintf(want, sizeof want, "synsus%s-poll", n ? n + 1 : "0");
	while (proc && (e = readdir(proc))) {
		FILE *f;
		if (e->d_name[0] < '1' || e->d_name[0] > '9')
			continue;
		snprintf(path, sizeof path, "/proc/%s/comm", e->d_name);
		if (!(f = fopen(path, "r")))
			continue;
		if (fgets(comm, sizeof comm, f) && !strncmp(comm, want, strlen(want)) && comm[strlen(want)] == '\n') {
			cpu_set_t set;
			CPU_ZERO(&set);
			CPU_SET(cpu, &set);
			if (sched_setaffinity(atoi(e->d_name), sizeof set, &set))
				perror("pin the poller");
			else
				printf("poller %s (pid %s) spinning on cpu %d\n", want, e->d_name, cpu);
		}
		fclose(f);
	}
	if (proc)
		closedir(proc);
}

/* The two cores for the consumer and the producer: --cpu C and C+2, or the
 * NIC's NUMA node's two highest cores. -1, -1 if nothing fits. */
static void pick_cores(int *consumer_cpu, int *producer_cpu)
{
	cpu_set_t avail;
	int node = nic_numa_node(o.dev), n, last = -1, second = -1;
	char path[128];
	FILE *f;

	if (o.pin_cpu >= 0) { *consumer_cpu = o.pin_cpu; *producer_cpu = o.pin_cpu + 2; return; }
	sched_getaffinity(0, sizeof avail, &avail);
	for (n = CPU_SETSIZE - 1; n >= 0 && second < 0; n--) {
		int on_node = 1;
		if (!CPU_ISSET(n, &avail))
			continue;
		if (node >= 0) {
			snprintf(path, sizeof path, "/sys/devices/system/cpu/cpu%d/node%d", n, node);
			f = fopen(path, "r");
			on_node = f != NULL;
			if (f) fclose(f);
		}
		if (!on_node)
			continue;
		if (last < 0) last = n; else second = n;
	}
	*consumer_cpu = last;
	*producer_cpu = second;
}

static void pin_this_thread(int cpu)
{
	cpu_set_t set;

	if (cpu < 0)
		return;
	CPU_ZERO(&set);
	CPU_SET(cpu, &set);
	pthread_setaffinity_np(pthread_self(), sizeof set, &set);
}

/* Worker i's core: with --cpu C the next ones of the pattern, C+4, C+6, ...
 * (a NUMA node's cores are every other number on these hosts); otherwise the
 * NIC node's next free core below the two pick_cores() took. -1 if none. */
static int pick_worker_core(int i)
{
	int node = nic_numa_node(o.dev), n, seen = 0, low = consumer_cpu < producer_cpu ? consumer_cpu : producer_cpu;
	cpu_set_t avail;
	char path[128];

	if (o.pin_cpu >= 0)
		return o.pin_cpu + 4 + 2 * i;
	sched_getaffinity(0, sizeof avail, &avail);
	for (n = low - 1; n >= 0; n--) {
		FILE *f;
		if (!CPU_ISSET(n, &avail))
			continue;
		if (node >= 0) {
			snprintf(path, sizeof path, "/sys/devices/system/cpu/cpu%d/node%d", n, node);
			f = fopen(path, "r");
			if (!f)
				continue;
			fclose(f);
		}
		if (seen++ == i)
			return n;
	}
	return -1;
}

/* ---- one line a second ---- */
static uint64_t rep_proposed, rep_committed, rep_peers, rep_records, rep_lapped, rep_late, rep_rejected;
static void report_line(uint64_t sec);

static void report_header(void)
{
	printf("%6s | %-39s | %s | %s\n", "s", "ours: req/s commit/s rej/s  lat p50/p99",
	       "peers: req/s  hop p50/p99  app>nic  nic>wire  rx>dec  dec>app  total   (us, p50)",
	       "lost  late");
	fflush(stdout);
}

static void *reporter(void *arg)
{
	uint64_t next = report_t0 + 1000000000ULL;
	(void)arg;
	while (!stop_flag) {
		if (now_ns() < next) {
			usleep(200);
			continue;
		}
		report_line((next - report_t0) / 1000000000ULL);
		next += 1000000000ULL;
	}
	return NULL;
}

static void report_line(uint64_t sec)
{
	struct hist *w = hists_swap();
	int k;
	uint64_t dp = pst.proposed - rep_proposed, dc = ost.committed - rep_committed;
	uint64_t peers_now = peer_sum(NULL).reqs;
	uint64_t dpeer = peers_now - rep_peers, dlost = dev.zc_lapped - rep_lapped;
	uint64_t dclk = ost.seen_late - rep_late, drej = pst.rejected - rep_rejected;

	rep_proposed = pst.proposed; rep_committed = ost.committed; rep_peers = peers_now; rep_records = ost.records_seen;
	rep_lapped = dev.zc_lapped; rep_late = ost.seen_late; rep_rejected = pst.rejected;

	printf("%6" PRIu64 " | %7" PRIu64 " %7" PRIu64 " %6" PRIu64 "  %7.1f/%-7.1f | %7" PRIu64 "  %6.2f/%-6.2f  %6.2f  %8.2f  %6.2f  %6.2f  %7.1f | %4" PRIu64 "  %" PRIu64 "\n",
	       sec, dp, dc, drej, hist_pct(&w[H_COMMIT], 500), hist_pct(&w[H_COMMIT], 990), dpeer,
	       hist_pct(&w[H_HOP], 500), hist_pct(&w[H_HOP], 990), hist_pct(&w[H_APP_NIC], 500), hist_pct(&w[H_NIC_WIRE], 500),
	       hist_pct(&w[H_RX_DECIDE], 500), hist_pct(&w[H_DECIDE_APP], 500), hist_pct(&w[H_TOTAL], 500), dlost, dclk);
	fflush(stdout);
	for (k = 0; k < H_N; k++) {
		hist_merge(&cum[k], &w[k]);
		hist_clear(&w[k]);
	}
}

static void print_status(void)
{
	struct synsus_status s;

	if (synsus_dev_status(&dev, &s))
		return;
	printf("status 0x%02x run 0x%x sound 0x%02x round %llu commits %llu halts %u fault 0x%x seq %llu prop %u/%u\n",
	       s.core_status, s.cur_run_id, s.sound_set, (unsigned long long)s.cur_round,
	       (unsigned long long)s.commit_count, s.halt_count, s.fault,
	       (unsigned long long)s.seq, s.prop_producer, s.prop_consumer);
	if (s.core_status & SYNSUS_CORE_STATUS_HALTED)
		printf("HALTED: reason %u round %llu witness 0x%02x sound before 0x%02x\n",
		       s.halt_reason, (unsigned long long)s.halt_round, s.halt_witness,
		       (s.halt_sound_set >> 8) & 0xff);
}

static void usage(const char *p)
{
	fprintf(stderr,
		"usage: %s [--dev /dev/synsus0] [--mode zc|copy|copyfast|copybusy|copybatch] [--activate RUN --membership M [--rounds-ahead N]]\n"
		"          [--count N] [--seconds S] [--interval-us U | --interval-ns N] [--poisson] [--burst K] [--fail-fast] [--out FILE.csv [--out-every N]] [--series FILE] [--series-ms FILE] [--loghash FILE] [--verbose] [--cpu C]\n"
		"          [--workers N]\n"
		"  runs until ^C, --count N requests or --seconds S, one line of rates and percentiles a second,\n"
		"  then the whole run's distributions and one SUMMARY line; an interval is open loop (a full ring\n"
		"  rejects the request and the schedule goes on), no interval is closed loop\n"
		"       %s [--enable] --monitor SECONDS\n"
		"  a request is one %d-byte fragment; --out writes node,seq,round,t0..t6 (PHC ns) per request seen\n"
		"  --enable turns the timing on without joining a run, so --monitor shows the round advancing\n"
		"  --workers N: threads for the peers' requests (default 2 without --out, on cores C+4, C+6, ...)\n",
		p, p, REQ_BYTES);
	exit(2);
}

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "dev", 1, 0, 'd' }, { "mode", 1, 0, 'm' }, { "activate", 1, 0, 'a' },
		{ "membership", 1, 0, 'M' }, { "rounds-ahead", 1, 0, 'r' }, { "count", 1, 0, 'c' },
		{ "interval-us", 1, 0, 'i' }, { "interval-ns", 1, 0, 'I' }, { "seconds", 1, 0, 'S' }, { "poisson", 0, 0, 'P' }, { "burst", 1, 0, 'K' }, { "out", 1, 0, 'o' },
		{ "verbose", 0, 0, 'v' }, { "monitor", 1, 0, 'w' }, { "cpu", 1, 0, 'C' }, { "series", 1, 0, 'Z' }, { "series-ms", 1, 0, 'Q' }, { "fail-fast", 0, 0, 'F' }, { "hist", 1, 0, 'H' },
		{ "enable", 0, 0, 'e' }, { "workers", 1, 0, 'W' }, { "lead-in-ms", 1, 0, 'L' }, { "out-min-ns", 1, 0, 'T' }, { "out-every", 1, 0, 'Y' }, { "loghash", 1, 0, 'G' }, { 0, 0, 0, 0 },
	};
	int c, ret;
	pthread_t consumer, csv_thread, rep_thread, clk_tid;
	uint8_t *piece;
	uint64_t t0, t1, deadline, peer_dropped;

	while ((c = getopt_long(argc, argv, "d:m:a:M:r:c:i:I:S:Po:vw:C:eZ:W:", lo, NULL)) != -1) {
		switch (c) {
		case 'd': o.dev = optarg; break;
		case 'm':
			o.mode = optarg;
			o.zc = strcmp(optarg, "zc") == 0;
			if (!o.zc && strcmp(optarg, "copy") && strcmp(optarg, "copyfast") && strcmp(optarg, "copybusy") &&
			    strcmp(optarg, "copybatch"))
				usage(argv[0]);
			break;
		case 'a': o.activate = 1; o.run_id = (uint32_t)strtoul(optarg, NULL, 0); break;
		case 'M': o.membership = (uint32_t)strtoul(optarg, NULL, 0); break;
		case 'r': o.rounds_ahead = (uint32_t)strtoul(optarg, NULL, 0); break;
		case 'c': o.count = strtoull(optarg, NULL, 0); break;
		case 'i': o.interval_ns = strtoull(optarg, NULL, 0) * 1000; break;
		case 'I': o.interval_ns = strtoull(optarg, NULL, 0); break;
		case 'S': o.seconds = (uint32_t)strtoul(optarg, NULL, 0); break;
		case 'P': o.poisson = 1; break;
		case 'K': o.burst = atoi(optarg); break;
		case 'H': o.hist = optarg; break;
		case 'o': o.out = optarg; break;
		case 'Z': o.series = optarg; break;
		case 'Q': o.series_ms = optarg; break;
		case 'G': o.loghash = optarg; break;
		case 'F': o.fail_fast = 1; break;
		case 'v': o.verbose = 1; break;
		case 'w': o.monitor_s = atoi(optarg); break;
		case 'C': o.pin_cpu = atoi(optarg); break;
		case 'e': o.enable = 1; break;
		case 'W': o.workers = atoi(optarg); break;
		case 'L': o.lead_in_ms = atof(optarg); break;
		case 'T': o.out_min_ns = strtoull(optarg, NULL, 0); break;
		case 'Y': o.out_every = strtoul(optarg, NULL, 0); break;
		default: usage(argv[0]);
		}
	}
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	if (o.workers < 0)
		o.workers = (!o.out || o.out_min_ns || o.out_every > 1) && !o.monitor_s ? 2 : 0;
	if (o.workers && ((o.out && !o.out_min_ns && o.out_every <= 1) || o.monitor_s)) {
		fprintf(stderr, "--workers: not with --out (unless --out-min-ns or --out-every) or --monitor\n");
		return 2;
	}
	if (o.workers > MAX_WORKERS) {
		fprintf(stderr, "--workers: at most %d\n", MAX_WORKERS);
		return 2;
	}

	/* The verdict ring is 256 records = 2 ms at 8 us a round, so a consumer
	 * thread that is off the CPU for 2 ms loses records, and every lost
	 * record that committed one of our fragments puts the own-latency
	 * accounting off by one for the rest of the run (seen 2026-10-04:
	 * lost 512 / 1024 on two nodes, own p50 261 / 505 us against a true 15).
	 * So the consumer and the producer each get a core of their own on the
	 * NIC's NUMA node, and the process runs at the highest nice level. No
	 * SCHED_FIFO: the RT throttle would stall a spinning thread for 50 ms a
	 * second, worse than the scheduler. --cpu C picks the pair C, C+2
	 * (same node on this layout); the default takes the node's last two. */
	setpriority(PRIO_PROCESS, 0, -20);
	bind_memory_to_nic_node();

	ret = synsus_dev_open(&dev, o.dev);
	if (ret) {
		fprintf(stderr, "open %s: %s\n", o.dev, strerror(-ret));
		return 1;
	}
	printf("%s: node %u of %u, round %u ns, proposal ring 2^%u, mode %s\n", o.dev,
	       dev.info.node_id, dev.info.node_count, dev.info.round_ns, dev.info.prop_depth_log2,
	       o.mode);
	synsus_clock_open_for_synsus(o.dev);
	hists_init();               /* before --monitor too: on_record() fills them (it crashed there, 2026-10-04..05) */
	if (o.series) {
		series_stride = 1 + dev.info.node_count;
		series_rounds = (uint64_t)((o.seconds ? o.seconds : 60) + 2) * 1000000000ULL / dev.info.round_ns;
		series = malloc(series_rounds * series_stride);
		if (!series) {
			perror("series");
			return 1;
		}
		memset(series, 0xff, series_rounds * series_stride);
	}
	if (o.loghash && !(loghash_f = fopen(o.loghash, "w"))) {
		perror(o.loghash);
		return 1;
	}
	if (o.series_ms) {
		sms_stride = 1 + dev.info.node_count;
		sms_bins = (uint64_t)((o.seconds ? o.seconds : 60) + 2) * 1000;
		sms = calloc(sms_bins * sms_stride, sizeof *sms);
		if (!sms) {
			perror("series-ms");
			return 1;
		}
	}
	if (o.out) {
		out = fopen(o.out, "w");
		if (!out) {
			perror(o.out);
			return 1;
		}
		fputs("node,seq,round,t0_app,t1_handed,t2_nic,t3_wire,t4_rx,t5_decide,t6_seen,"
		      "t_db,t_issue,t_mac_rx,t_landed,t_last_frag,t_last_ctrl\n", out);
		csv_ring = malloc(CSV_RING);
		pthread_create(&csv_thread, NULL, csv_writer, NULL);
	}

	if (o.enable && !o.activate) {
		ret = synsus_dev_enable(&dev);
		if (ret) {
			fprintf(stderr, "enable: %s\n", strerror(-ret));
			print_status();
			return 1;
		}
	}

	if (o.activate) {
		ret = synsus_dev_activate(&dev, o.run_id, o.membership, 0, o.rounds_ahead);
		if (!ret)
			ret = synsus_dev_wait_running(&dev, o.run_id, (int)(o.rounds_ahead * dev.info.round_ns / 1000000) + 2000);
		if (ret) {
			fprintf(stderr, "activate run 0x%x: %s\n", o.run_id, strerror(-ret));
			print_status();
			return 1;
		}
		printf("running run 0x%x membership 0x%02x\n", o.run_id, o.membership);
	}

	/* A cluster that is not running (synsusd restarted and nobody did
	 * prepare/start, or a halt) takes 64 + 16 proposals into the ring and
	 * the NIC's slots and then says EAGAIN forever, with no record to
	 * explain it. Say so instead. --monitor is for looking at exactly
	 * that state, so it is exempt. */
	if (!o.monitor_s) {
		struct synsus_status s;

		if (synsus_dev_status(&dev, &s))
			return 1;
		if (s.core_status & SYNSUS_CORE_STATUS_HALTED || !(s.core_status & SYNSUS_CORE_STATUS_TIMING_ARMED) || !s.cur_run_id) {
			fprintf(stderr, "cluster not running on %s (status 0x%02x, run 0x%x%s): prepare/start it with synsusctl first\n",
				o.dev, s.core_status, s.cur_run_id, (s.core_status & SYNSUS_CORE_STATUS_HALTED) ? ", HALTED" : "");
			print_status();
			return 3;
		}
	}

	if (o.zc) {
		ret = synsus_dev_map(&dev);        /* resets the zero-copy cursor too */
		if (ret) {
			fprintf(stderr, "mmap: %s\n", strerror(-ret));
			return 1;
		}
	} else {
		/* The tx mode is the device's, so every copy run sets it. A module
		 * from before 2026-10-06 has no such ioctl and only the register
		 * reads: fine for copy, not for copyfast. */
		ret = synsus_dev_set_tx_mode(&dev, strcmp(o.mode, "copy") ? SYNSUS_TX_MODE_LAZY : SYNSUS_TX_MODE_REG_READS);
		if (ret && !(ret == -ENOTTY && !strcmp(o.mode, "copy"))) {
			fprintf(stderr, "set tx mode: %s (load the module of 2026-10-06 for copyfast)\n", strerror(-ret));
			return 1;
		}
		/* The run may have been committing for a long time before we came:
		 * start from the hardware's next record, not from wherever the
		 * driver's cursor was left. */
		synsus_dev_reset_cursor(&dev);
	}

	if (o.monitor_s) {
		o.verbose = 1;
		pthread_create(&consumer, NULL, o.zc ? zc_consumer : copy_consumer, NULL);
		for (int s = 0; s < o.monitor_s && !stop_flag; s++) {
			sleep(1);
			print_status();
		}
		stop_flag = 1;
		pthread_cancel(consumer);
		pthread_join(consumer, NULL);
		synsus_dev_close(&dev);
		return 0;
	}

	piece = calloc(1, REQ_BYTES);
	if (!piece)
		return 1;
	{
		struct synsus_status st;
		if (synsus_dev_status(&dev, &st))
			return 1;
		ring_base = o.zc ? dev.zc_producer : st.prop_producer;
		tx_last = dev.regs ? dev.regs[SYNSUS_REG_TX_PAY_FRAMES / 4] : 0;
	}
	pick_cores(&consumer_cpu, &producer_cpu);
	nworkers = o.workers;
	workers_init();
	for (int i = 0; i < nworkers; i++)
		workers[i].cpu = pick_worker_core(i);
	printf("cores: consumer %d, producer %d", consumer_cpu, producer_cpu);
	for (int i = 0; i < nworkers; i++)
		printf(", worker %d", workers[i].cpu);
	printf(" (NIC on NUMA node %d)\n", nic_numa_node(o.dev));
	if (!strcmp(o.mode, "copybatch") && fcntl(dev.fd, F_SETFL, fcntl(dev.fd, F_GETFL) | O_NONBLOCK) < 0) {
		perror("O_NONBLOCK");
		return 1;
	}
	if (!strcmp(o.mode, "copybusy")) {
		/* the poller's core: the NIC node's next core below the bench's two
		 * (same parity: on these hosts a node's cores are every other number) */
		int poll_cpu = (consumer_cpu < producer_cpu ? consumer_cpu : producer_cpu) - (consumer_cpu - producer_cpu > 0 ? consumer_cpu - producer_cpu : producer_cpu - consumer_cpu);
		saved_poll_us = set_poll_us(0);
		if (saved_poll_us < 0) {
			fprintf(stderr, "copybusy: cannot set %s (module loaded? root?)\n", POLL_US_PARAM);
			return 1;
		}
		if (poll_cpu >= 0)
			pin_poller(poll_cpu);
	}
	/* Everything else (the reporter, the CSV writer, whatever libc starts)
	 * stays OFF those two cores: a thread created from here inherits the
	 * mask. The reporter's fold of a second's histograms is milliseconds of
	 * work, and on the consumer's core it cost the consumer a lap of the
	 * verdict ring every time (2026-10-04, lost 4608 in 3 s at 10 % load). */
	if (consumer_cpu >= 0 && producer_cpu >= 0) {
		cpu_set_t rest;
		sched_getaffinity(0, sizeof rest, &rest);
		CPU_CLR(consumer_cpu, &rest);
		CPU_CLR(producer_cpu, &rest);
		for (int i = 0; i < nworkers; i++)
			if (workers[i].cpu >= 0)
				CPU_CLR(workers[i].cpu, &rest);
		sched_setaffinity(0, sizeof rest, &rest);
		/* the CSV writer was created before this mask, with every core: it woke every ms on the
		 * consumer's or producer's core and the pinned thread lost ms-long slices to it - verdict
		 * ring lapped every ~100 ms in both CSV runs of 2026-10-15 */
		if (o.out)
			pthread_setaffinity_np(csv_thread, sizeof rest, &rest);
	}
	/* Every page in memory now and for good: the histograms (a new bin is a
	 * new page), the CSV ring, own[], the threads' stacks to come. A first
	 * touch during the run is a page fault on a pinned core, and the counters
	 * it moves schedule that core's vmstat kworker, which then preempts the
	 * producer or the consumer: the per-CPU kworker was what preempted the
	 * bench's cores (perf sched_switch, 2026-10-07), its stalls the tail of the
	 * max latency. */
	if (mlockall(MCL_CURRENT | MCL_FUTURE))
		perror("mlockall");
	pthread_create(&clk_tid, NULL, synsus_clock_thread, (void *)&stop_flag);       /* off the two pinned cores, like the rest */
	for (int i = 0; i < nworkers; i++)
		pthread_create(&workers[i].tid, NULL, peer_worker, &workers[i]);
	pthread_create(&consumer, NULL, o.zc ? zc_consumer : copy_consumer, NULL);
	while (!__atomic_load_n(&consumer_ready, __ATOMIC_ACQUIRE))
		;

	report_header();
	/* The schedule starts 200 ms from now, not now. With t0 = now the first
	 * request was 140-200 us behind its schedule on every host (the thread
	 * still migrates to its pinned core and runs the propose path cold), and
	 * open loop counts that as latency: it was every run's maximum at 10 %.
	 * A 2 ms lead fixed that but not a second effect: from 60 % load up, one
	 * stall 4-29 ms into the run put the producer 1-13 ms behind (node 0
	 * alone at 100 %: 9.7 and 13.3 ms at 0.023 s with a 2 ms lead, none in
	 * two runs with 200 ms). What runs slow in the first tens of ms is not
	 * identified (not the cluster: one node alone shows it); 200 ms keeps it
	 * out of the measurement. 2026-10-06. Now --lead-in-ms, default 300
	 * (2026-10-14, the same as wvr-bench's: there the cause was found - the
	 * cores start at the powersave governor's 800 MHz and need the spinning
	 * to reach their clock; no request is made in it, nothing is excluded). */
	t0 = now_ns() + (uint64_t)(o.lead_in_ms * 1e6);
	report_t0 = t0;
	pthread_create(&rep_thread, NULL, reporter, NULL);
	pin_this_thread(producer_cpu);                  /* last: nothing else is created after this */
	{
		/* Open loop on an absolute schedule: request i goes at t0 + i x interval,
		 * so a slow iteration is caught up, not carried forward. Spinning, no
		 * sleeping: usleep(1) is 50 us on these kernels and quantised the
		 * request phase within the round. */
		uint64_t t_end = o.seconds ? t0 + (uint64_t)o.seconds * 1000000000ULL : UINT64_MAX;
		uint64_t rng = 0x9E3779B97F4A7C15ULL ^ t0, created, now;
		uint64_t due = next_due(t0, t0, 0, &rng);
		const int batching = !strcmp(o.mode, "copybatch");

		if (batching && !(batch_buf = calloc(TX_BATCH, REQ_BYTES))) {
			perror("batch");
			return 1;
		}
		for (uint64_t i = 0; (!o.count || i < o.count) && !stop_flag; i++, due = next_due(due, t0, i, &rng)) {
			/* A strictly periodic source locks its phase to the 8 us round
			 * (every request of a 2857 ns schedule lands at one of 14 phases,
			 * forever) and the latency it measures is that of those phases,
			 * not of the system: 44 us at 40 % and 12 us at 50 % on
			 * 2026-10-04. Poisson arrivals (exponential gaps, the interval
			 * as the mean) spread the phase; the mean rate is the same. */
			/* (due: next_due(), in the loop's increment) */
			/* The reporter wants the propose() window: swap it here,
			 * between two requests (prod_swap_req). */
			if (__atomic_load_n(&prod_swap_req, __ATOMIC_RELAXED)) {
				prod_filled = prod_win[prod_active];
				prod_active ^= 1;
				__atomic_store_n(&prod_swap_req, 0, __ATOMIC_RELEASE);
			}
			/* One clock read decides, dates the hand-over (t1) and
			 * measures the lag: they were four reads (~25 ns each, a
			 * quarter of the producer's time at 2 M requests/s). */
			now = now_ns();
			/* The doorbell, for every entry posted since the last one:
			 * now if the producer is on schedule (it is about to wait
			 * anyway), or after DB_BATCH entries. Behind schedule it posts
			 * the due requests back to back and rings once for them:
			 * the stores after an uncached doorbell write wait for it to
			 * leave the core, and with a doorbell each a Poisson burst
			 * at 90 % of 8000/16 put the producer behind for good
			 * (~650 ns a request back to back; 2026-10-07). The cost is
			 * the batch's first request reaching the NIC up to
			 * DB_BATCH - 1 posts (~0.15 us each) later. */
			if (o.zc && (now < due || !o.interval_ns || dev.zc_producer - dev.zc_rung >= DB_BATCH))
				synsus_zc_doorbell(&dev);
			if (o.interval_ns)
				while (now < due && !stop_flag)
					now = now_ns();
			if (now >= t_end)
				break;
			created = o.interval_ns ? due : now;
			if (o.interval_ns) {
				uint64_t lag = now - due;
				static int was_late;
				if ((int64_t)lag > 20000) {
					pst.sched_late++;
					pst.sched_stalls += !was_late;
				}
				was_late = (int64_t)lag > 20000;
				if ((int64_t)lag > (int64_t)pst.sched_lag_max) {
					pst.sched_lag_max = lag;
					pst.sched_lag_max_at = due - t0;
				}
			}
			if (batching) {
				/* the next request too, if its time has already come */
				uint64_t r2 = rng, peek = next_due(due, t0, i + 1, &r2);

				batch_add(created, now);
				if (batch_n < TX_BATCH && (!o.count || i + 1 < o.count) && peek < t_end && peek <= now_ns())
					continue;
				ret = batch_flush();
				if (ret) {
					fprintf(stderr, "propose %" PRIu64 ": %s\n", i, strerror(-ret));
					break;
				}
				continue;
			}
			if (o.fail_fast && __atomic_load_n(&own_out, __ATOMIC_ACQUIRE)) {
				if (!prod_parked) {           /* what is posted must be visible to the flush */
					if (o.zc)
						synsus_zc_doorbell(&dev);
					__atomic_store_n(&prod_parked, 1, __ATOMIC_RELEASE);
				}
				aborted++;
				continue;
			}
			if (prod_parked)
				__atomic_store_n(&prod_parked, 0, __ATOMIC_RELEASE);
			ret = propose_one(pst.proposed, piece, created, now);   /* not i: a rejected slot takes no number */
			if (ret == -EAGAIN) {
				pst.rejected++;
				continue;
			}
			if (ret) {
				fprintf(stderr, "propose %" PRIu64 ": %s\n", i, strerror(-ret));
				break;
			}
		}
	}
	if (o.zc)
		synsus_zc_doorbell(&dev);
	if (batch_n)
		batch_flush();
	t1 = now_ns();

	/* let the last ones commit (after ^C too): a round plus the control
	 * period, generously */
	deadline = now_ns() + 200000000ULL;
	while (ost.committed < pst.proposed && now_ns() < deadline)
		usleep(100);
	stop_flag = 1;
	pthread_join(rep_thread, NULL);
	pthread_join(clk_tid, NULL);
	if (!o.zc)
		pthread_cancel(consumer);           /* read() may be blocked */
	pthread_join(consumer, NULL);
	workers_stop = 1;                       /* after the consumer: they drain what it handed them */
	for (int i = 0; i < nworkers; i++)
		pthread_join(workers[i].tid, NULL);

	printf("\noffered %" PRIu64 " requests of %d B in %.3f s (%.1f/s): %" PRIu64 " proposed, %" PRIu64 " rejected (ring full); committed %" PRIu64 ", records %" PRIu64 "\n",
	       pst.proposed + pst.rejected, REQ_BYTES, (t1 - t0) / 1e9, (pst.proposed + pst.rejected) * 1e9 / (double)(t1 - t0 ? t1 - t0 : 1),
	       pst.proposed, pst.rejected, ost.committed, ost.records_seen);
	printf("clock: rate %+.3f ppm, fit residual %.0f ns rms at the end\n", (synsus_clock_cur.rate - 1.0) * 1e6, synsus_clock_rms_ns);
	printf("records lost to the ring lapping the poller %" PRIu64 ", torn reads re-polled %" PRIu64 ", CSV lines dropped %" PRIu64 ", records seen >50 us after their decision %" PRIu64 "\n",
	       dev.zc_lapped, dev.zc_torn, csv_dropped, ost.seen_late);
	ost.unseen = ost.gap + ost.unknown;
	printf("own requests (local delivery): %" PRIu64 " pieces read back in place, %" PRIu64 " BAD; %" PRIu64
	       " in no record seen (gap), %" PRIu64 " still open, settled late: %" PRIu64 " committed (latency mean %.1f max %.1f us), %"
	       PRIu64 " failed, %" PRIu64 " unknown\n",
	       ost.checked, ost.bad, ost.gap, ost.open, ost.late, ost.late ? ost.late_sum_us / ost.late : 0.0, ost.late_max_us,
	       ost.failed, ost.unknown);
	if (out) {
		pthread_join(csv_thread, NULL);
		fclose(out);
		out = NULL;
	}
	{
		int k, b;
		for (b = 0; b < 2; b++)
			for (k = 0; k < H_N; k++)
				hist_merge(&cum[k], &win[b][k]);
		for (b = 0; b < 2; b++)
			hist_merge(&cum[H_PROPOSE], prod_win[b]);
		for (int i = 0; i < nworkers; i++)
			for (b = 0; b < 2; b++)
				for (k = H_APP_NIC; k <= H_TOTAL; k++)
					hist_merge(&cum[k], &workers[i].win[b][k]);
	}
	hist_report(hist_name[H_COMMIT], &cum[H_COMMIT]);
	hist_report(hist_name[H_COMMIT_H], &cum[H_COMMIT_H]);
	hist_report(hist_name[H_PROPOSE], &cum[H_PROPOSE]);
	printf("rejected (ring full, open loop) %" PRIu64 "; producer behind schedule by > 20 us: %" PRIu64 " sends in %" PRIu64
	       " stalls, worst %.1f us at %.3f s\n",
	       pst.rejected, pst.sched_late, pst.sched_stalls, pst.sched_lag_max / 1e3, pst.sched_lag_max_at / 1e9);
	if (o.fail_fast)
		printf("failed at once (--fail-fast): %" PRIu64 " flushed at our halts / leaves, %" PRIu64 " arriving while out\n",
		       aborted_flush, aborted);
	struct peer_stats ps = peer_sum(&peer_dropped);
	printf("peers' requests seen %" PRIu64 " (%" PRIu64 " without hardware stamps, %" PRIu64 " with stamps out of order); "
	       "%d workers, records not handed to one (queue full) %" PRIu64 ", skipped by one too far behind %" PRIu64 ":\n",
	       ps.reqs, ps.unstamped, ps.disordered, nworkers, peer_dropped, ps.stale);
	{
		int k;
		for (k = H_APP_NIC; k <= H_GAP; k++)
			hist_report(hist_name[k], &cum[k]);
	}
	print_status();
	if (series) {
		FILE *f = fopen(o.series, "w");
		uint64_t used = 0, i;

		for (i = 0; i < series_rounds; i++)
			if (series[i * series_stride] != 0xff)
				used = i + 1;
		if (!f || fwrite(series, series_stride, used, f) != used)
			perror(o.series);
		if (f)
			fclose(f);
		printf("SERIES file=%s first_round=%" PRIu64 " rounds=%" PRIu64 " stride=%u round_ns=%u round_offset=%" PRIu64 "\n", o.series,
		       series_first, used, series_stride, dev.info.round_ns, (uint64_t)dev.info.round_offset);
	}
	if (sms) {
		FILE *f = fopen(o.series_ms, "w");
		uint64_t used = 0, i;

		for (i = 0; i < sms_bins; i++)
			if (sms[i * sms_stride])
				used = i + 1;
		if (!f || fwrite(sms, sizeof *sms * sms_stride, used, f) != used)
			perror(o.series_ms);
		if (f)
			fclose(f);
		printf("SERIESMS file=%s first_round=%" PRIu64 " bins=%" PRIu64 " stride=%u round_ns=%u bin_ns=1000000 round_offset=%" PRIu64 "\n",
		       o.series_ms, sms_first, used, sms_stride, dev.info.round_ns, (uint64_t)dev.info.round_offset);
	}
	if (loghash_f) {
		loghash_flush();
		fclose(loghash_f);
		printf("LOGHASH file=%s block_rounds=4096\n", o.loghash);
	}
	/* --hist: the commit latency's whole histogram, "lo_ns count" a non-empty
	 * 10 ns bin (the format of wvr-bench, scar-bench and Mu's main-ol --hist) */
	if (o.hist) {
		FILE *hf = fopen(o.hist, "w");
		if (hf) {
			const struct hist *h = &cum[H_COMMIT];
			fprintf(hf, "# latency histogram, ns: bin_lo count (bins of %d ns)\n", HIST_BIN_NS);
			for (size_t b = 0; b < HIST_BINS; b++)
				if (h->bins[b]) fprintf(hf, "%zu %" PRIu64 "\n", b * HIST_BIN_NS, h->bins[b]);
			fprintf(hf, "# over %" PRIu64 " max %" PRId64 " n %" PRIu64 " below %" PRIu64 "\n",
				h->above, h->max, h->n, h->below);
			fclose(hf);
		} else
			perror(o.hist);
	}
	/* one line for scripts: everything a sweep plots */
	printf("SUMMARY node=%u mode=%s arrivals=%s interval_ns=%" PRIu64 " seconds=%.3f proposed=%" PRIu64 " rejected=%" PRIu64
	       " committed=%" PRIu64 " offered_rps=%.1f committed_rps=%.1f records=%" PRIu64   " lost=%" PRIu64 " own_unmatched=%" PRIu64 " own_unseen=%" PRIu64 " own_synced=%d torn=%" PRIu64 " seen_late=%" PRIu64 " sched_late=%" PRIu64 " sched_stalls=%" PRIu64 " sched_lag_max_us=%.1f sched_lag_max_at_s=%.3f"
	       " peers=%" PRIu64 " lat_min=%.2f lat_p50=%.2f lat_p90=%.2f lat_p99=%.2f lat_p999=%.2f lat_max=%.2f lat_mean=%.2f"
	       " lath_p50=%.2f lath_p99=%.2f lath_max=%.2f"
	       " hop_p50=%.2f hop_p99=%.2f hop_p999=%.2f hop_max=%.2f app_nic_p50=%.2f app_nic_p99=%.2f nic_wire_p50=%.2f nic_wire_p99=%.2f"
	       " rx_dec_p50=%.2f rx_dec_p99=%.2f dec_app_p50=%.2f dec_app_p99=%.2f total_p50=%.2f total_p99=%.2f propose_p50=%.2f propose_p99=%.2f"
	       " ev_halt=%" PRIu64 " ev_leave=%" PRIu64 " ev_join=%" PRIu64 " gaps=%" PRIu64 " gap_rounds=%" PRIu64 " gap_max=%" PRIu64
	       " workers=%d peer_dropped=%" PRIu64 " peer_stale=%" PRIu64 " aborted=%" PRIu64 " aborted_flush=%" PRIu64
	       " own_checked=%" PRIu64 " own_bad=%" PRIu64 " own_gap=%" PRIu64 " own_open=%" PRIu64 " own_late=%" PRIu64
	       " own_late_mean_us=%.1f own_late_max_us=%.1f own_failed=%" PRIu64 " own_unknown=%" PRIu64 " own_gap_lib=%" PRIu64 "\n",
	       dev.info.node_id, o.mode, o.poisson ? "poisson" : "periodic", o.interval_ns, (t1 - t0) / 1e9, pst.proposed + pst.rejected + aborted, pst.rejected,
	       ost.committed, (pst.proposed + pst.rejected + aborted) * 1e9 / (double)(t1 - t0 ? t1 - t0 : 1),
	       ost.committed * 1e9 / (double)(t1 - t0 ? t1 - t0 : 1),
	       ost.records_seen, dev.zc_lapped, (uint64_t)0, ost.unseen, 1, dev.zc_torn, ost.seen_late, pst.sched_late, pst.sched_stalls, pst.sched_lag_max / 1e3, pst.sched_lag_max_at / 1e9, ps.reqs,
	       cum[H_COMMIT].n ? cum[H_COMMIT].min / 1e3 : 0.0, hist_pct(&cum[H_COMMIT], 500), hist_pct(&cum[H_COMMIT], 900),
	       hist_pct(&cum[H_COMMIT], 990), hist_pct(&cum[H_COMMIT], 999), cum[H_COMMIT].n ? cum[H_COMMIT].max / 1e3 : 0.0,
	       cum[H_COMMIT].n ? (double)cum[H_COMMIT].sum / cum[H_COMMIT].n / 1e3 : 0.0,
	       hist_pct(&cum[H_COMMIT_H], 500), hist_pct(&cum[H_COMMIT_H], 990), cum[H_COMMIT_H].n ? cum[H_COMMIT_H].max / 1e3 : 0.0,
	       hist_pct(&cum[H_HOP], 500), hist_pct(&cum[H_HOP], 990), hist_pct(&cum[H_HOP], 999),
	       cum[H_HOP].n ? cum[H_HOP].max / 1e3 : 0.0, hist_pct(&cum[H_APP_NIC], 500), hist_pct(&cum[H_APP_NIC], 990),
	       hist_pct(&cum[H_NIC_WIRE], 500), hist_pct(&cum[H_NIC_WIRE], 990), hist_pct(&cum[H_RX_DECIDE], 500), hist_pct(&cum[H_RX_DECIDE], 990),
	       hist_pct(&cum[H_DECIDE_APP], 500), hist_pct(&cum[H_DECIDE_APP], 990), hist_pct(&cum[H_TOTAL], 500), hist_pct(&cum[H_TOTAL], 990),
	       hist_pct(&cum[H_PROPOSE], 500), hist_pct(&cum[H_PROPOSE], 990), ev_halt, ev_leave, ev_join, gaps, gap_rounds, gap_max,
	       nworkers, peer_dropped, ps.stale, aborted, aborted_flush,
	       ost.checked, ost.bad, ost.gap, ost.open, ost.late, ost.late ? ost.late_sum_us / ost.late : 0.0, ost.late_max_us,
	       ost.failed, ost.unknown, dev.zc_own_gap);

	if (saved_poll_us >= 0)
		set_poll_us(saved_poll_us);
	synsus_dev_close(&dev);
	return ost.committed == pst.proposed ? 0 : 3;
}
