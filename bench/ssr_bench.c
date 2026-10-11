// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * ssr_bench - propose, watch the verdicts, measure every request end to end.
 *
 * The same experiment on both paths of /dev/ssrN:
 *
 *   --mode copy      write() / read(): the kernel copies, a poller thread wakes
 *                    us; write() reads three registers a call (SSR_TX_MODE_REG_READS,
 *                    the kernel path as first built)
 *   --mode copyfast  the same, but write() keeps its own producer and reads the
 *                    consumer only when the ring looks full (SSR_TX_MODE_LAZY)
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
 * A REQUEST IS ONE FRAGMENT. The bench proposes whole 1984-byte pieces, each
 * standing for a batch of application requests, and every piece starts with
 * the probe header below: an id (node, seq) that names the request on every
 * node, and its timestamps. The application writes t0 and t1; when the
 * cluster runs with CFG_PROBE set (ssr.cfg [cluster] probe = 1) the dataplane
 * writes t2, t3 and t4 into the same beat on the way (ssr_packet.vh, THE
 * LATENCY PROBE; offsets in ssr_regs.h); the verdict record that commits the
 * piece carries t5; t6 is when this program sees that record. All seven are
 * on the PHC: the hosts' CLOCK_REALTIME is phc2sys's mirror of it, and the
 * PHC's remaining offset from it (the UTC offset, when there is one) is read
 * once at start and taken out.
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
 *   ssr_bench --dev /dev/ssr0 --mode zc [--interval-us 200] [--out req.csv]    until ^C
 *   ssr_bench --dev /dev/ssr0 --mode zc --count 10000 --interval-us 100        one run
 *   ssr_bench --dev /dev/ssr0 --mode zc --activate 0x77 --membership 7 ...     (without ssrd)
 *   ssr_bench --dev /dev/ssr0 [--enable] --monitor 10                          (just print records)
 */
#define _GNU_SOURCE
#include "ssr_clock.h"
#include "ssr_dev.h"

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

#define PROBE_MAGIC 0x5353525052424531ULL   /* "SSRPRBE1" */
#define REQ_BYTES   SSR_PROPOSAL_PIECE_BYTES /* a request is a whole fragment */
#define DB_BATCH    8                        /* zero-copy: at most this many entries a doorbell (main loop) */

/*
 * The first 64 bytes of every piece = the first beat of the fragment's payload.
 * Bytes 0..31 are ours, host order (every host here is x86); 32..55 are the
 * dataplane's, six 4-byte stamps (bit 31 written, bits 29..0 the PHC's ns in
 * its second), zero until it writes them (SSR_PROBE_OFF_* in ssr_regs.h pin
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
static_assert(offsetof(struct probe_hdr, t_db) == SSR_PROBE_OFF_TS_DB, "ssr_regs.h");
static_assert(offsetof(struct probe_hdr, t_issue) == SSR_PROBE_OFF_TS_ISSUE, "ssr_regs.h");
static_assert(offsetof(struct probe_hdr, t2_arrive) == SSR_PROBE_OFF_TS_ARRIVE, "ssr_regs.h");
static_assert(offsetof(struct probe_hdr, t3_tx) == SSR_PROBE_OFF_TS_TX, "ssr_regs.h");
static_assert(offsetof(struct probe_hdr, t_mac_rx) == SSR_PROBE_OFF_TS_MAC_RX, "ssr_regs.h");
static_assert(offsetof(struct probe_hdr, t4_rx) == SSR_PROBE_OFF_TS_RX, "ssr_regs.h");
static_assert(sizeof(struct probe_hdr) == 64, "one beat");

struct opts {
	const char *dev;
	const char *out;
	const char *series;         /* --series FILE: per-round commits, for the failure plots */
	const char *hist;           /* --hist FILE: the whole commit-latency histogram (E1's CDF) */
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
	int verbose;
	int monitor_s;
	int enable;                 /* timing on, no run: makes CUR_ROUND visible in --monitor */
	int pin_cpu;
};

static struct opts o = {
	.dev = "/dev/ssr0", .mode = "copy", .membership = 0x7, .rounds_ahead = 2500, .count = 0,
	.interval_ns = 200000, .pin_cpu = -1,
};

static struct ssr_dev dev;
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
 * (control/ssr_clock.h). A hardware stamp is {sec[15:0], ns[31:0]}: its
 * seconds are completed from the PHC's now. */
static inline uint64_t now_ns(void)
{
	return ssr_clock_now();
}

/* A 4-byte probe stamp (bit 31 written, bits 29..0 the PHC's ns within its
 * second) as PHC ns: the second is the one that puts the stamp nearest to
 * `now`, which is right while the stamp is within half a second of it (a
 * record is seen microseconds after its stamps). 0 if never written. */
static uint64_t ts32_ns(const uint8_t *p, uint64_t now)
{
	uint32_t v = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
	uint64_t t;

	if (!(v & SSR_PROBE_TS_WRITTEN))
		return 0;
	t = now / 1000000000ULL * 1000000000ULL + (v & SSR_PROBE_TS_NS_MASK);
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
 * Every segment goes into a histogram of 10 ns bins up to 4 ms (1.6 MB):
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
	uint32_t bins[HIST_BINS];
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

/* The reporter's turn: swap the windows, return the one just filled. */
static struct hist *hists_swap(void)
{
	struct hist *filled;

	uint64_t give_up;

	pthread_mutex_lock(&stats_lock);
	filled = win[active];
	active ^= 1;
	pthread_mutex_unlock(&stats_lock);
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
static uint64_t proposed, committed;
static uint32_t consumer_base;       /* PROP_CONSUMER when we started: the record's consumer minus
                                      * this is how many of OUR entries the NIC has taken */
static uint64_t rejected;            /* open loop: the ring was full, the request was not sent */
/* How far the producer was behind its schedule when it handed a request:
 * an open-loop measurement is only that if this stays small (t0 is the
 * scheduled time, so a producer behind schedule shows up as latency). */
static uint64_t sched_late, sched_lag_max;      /* sends > 20 us behind; the worst lag, ns */
static uint64_t sched_stalls, sched_lag_max_at; /* episodes of lateness (one stall makes many late sends); when the worst was, ns after t0 */
/* The producer waits for this: the consumer resets its cursor to the
 * hardware's next record when it starts, and a record written before that
 * is skipped - if it committed one of our first requests, the own-request
 * count stays behind for the whole run (gpu-01, 2026-10-05: the consumer
 * reached its core ~150 us after the producer started; 12 requests, +133 us
 * on every own latency). */
static int consumer_ready;
static uint64_t seen_lapped;         /* dev.zc_lapped when the last loss was noticed */
/* Our own pages never come back, so our requests are matched to records by
 * counting frag_count[self] off in order; a lost record loses its count, and
 * every later latency used to be charged to the wrong request (p50 647 us on
 * -14, 2026-10-06, after one lap). After a loss the count is suspended
 * (own_synced = 0) until it can be set EXACTLY from three consecutive records
 * R-2, R-1, R (prop_consumer c, own fragments F; record R is written ~2 us
 * into round R+1):
 *   c(R-2) == c(R)        the NIC fetched nothing after ~2 us into R-1, so
 *                         every fetch completed long before R-1's cutoff;
 *   F(R-1) == F(R) == 0   nothing of ours went out in R-1 or R, so its slots
 *                         were empty at R-1's window (anything waiting would
 *                         have gone then) and nothing reached R either.
 * Then every entry the NIC has fetched has committed: committed = c(R). At
 * 4000 req/s that holds within a few records; at full load it may not until
 * the load drops. The requests committed in between are not matched
 * (own_unmatched): their latencies are missing, and they are the ones the
 * stall delayed, so a run with own_unmatched > 0 understates its own tail. */
static int own_synced = 1;
static uint64_t own_unmatched;
static struct { uint64_t round; uint32_t c; uint16_t f; } own_prev[2];
static int own_nprev;
static uint64_t records_seen, peer_reqs, peer_unstamped, peer_disordered;
/* Records seen more than 50 us after their decision (normal: 0.5 us): the
 * consumer was off its core for that long. Counted, NOT excluded - they are
 * real latency. (Until 2026-10-05 this flag excluded samples, because then
 * the bench's clock was CLOCK_REALTIME and ntpd stepped it; with the clock
 * mapped from CLOCK_MONOTONIC_RAW nothing steps it, and excluding would only
 * hide the tail.) */
#define SEEN_LATE_NS 50000
static uint64_t seen_late;
static uint64_t last_record_ns;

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
		return;
	}
	for (i = 0; i < len; i++)
		csv_ring[(head + i) % CSV_RING] = line[i];
	__sync_synchronize();
	csv_head = head + len;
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

static void on_event(const struct ssr_record *r)
{
	static const char *kind[] = { "commit", "HALT", "LEAVE", "JOIN" };

	if (r->kind == SSR_VERDICT_KIND_HALT) ev_halt++;
	else if (r->kind == SSR_VERDICT_KIND_LEAVE) ev_leave++;
	else if (r->kind == SSR_VERDICT_KIND_JOIN) ev_join++;
	fprintf(stderr, "EVENT t=%.6f %s reason %u round %" PRIu64 " run 0x%x set 0x%02x used 0x%02x seq %" PRIu64 "\n",
		since_start_s(), r->kind < 4 ? kind[r->kind] : "?", r->reason, r->round_id, r->run_id, r->commit_set,
		r->used_set, r->seq);
}

/* --series: what this node's application saw committed, round by round, for
 * the failure experiments' throughput plots (scripts/e5_plot.py): per round
 * one byte of commit set, then each node's committed request count; 0xff in
 * the first byte = this node committed nothing for that round (it was out, or
 * the round was the activation's quiet one). Indexed by round - the first
 * record's round; written raw at the end, the layout printed on the SERIES
 * line. Kept in memory: 1 + N bytes a round, 7.5 MB for 15 s at 8 us. */
static uint8_t *series;
static uint64_t series_first, series_rounds;
static uint32_t series_stride;

static void series_add(const struct ssr_record *r)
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

static void gap_check(const struct ssr_record *r)
{
	if (gap_prev_round && r->round_id > gap_prev_round + 1) {
		uint64_t n = r->round_id - gap_prev_round - 1;

		gaps++;
		gap_rounds += n;
		if (n > gap_max)
			gap_max = n;
		fprintf(stderr, "GAP t=%.6f %" PRIu64 " rounds not committed (%" PRIu64 "..%" PRIu64 ") run 0x%x -> 0x%x set 0x%02x\n",
			since_start_s(), n, gap_prev_round + 1, r->round_id - 1, gap_prev_run, r->run_id, r->commit_set);
	}
	gap_prev_round = r->round_id;
	gap_prev_run = r->run_id;
}

static void on_record(const struct ssr_record *r, const uint8_t *raw,
		      const uint8_t *(*page)(void *, uint64_t, uint32_t, uint32_t), void *ctx)
{
	if (r->kind != SSR_VERDICT_KIND_COMMIT) {
		on_event(r);
		return;
	}
	uint64_t t6 = now_ns();
	uint64_t t5 = ts32_ns(raw + SSR_VERDICT_OFF_DECIDE_TS, t6);

	gap_check(r);
	if (series)
		series_add(r);
	/* the round's own stamps, on every CSV line of it */
	uint64_t t_land = ts32_ns(raw + SSR_VERDICT_OFF_LANDED_TS, t6);
	uint64_t t_lfrag = ts32_ns(raw + SSR_VERDICT_OFF_LAST_FRAG_TS, t6);
	uint64_t t_lctrl = ts32_ns(raw + SSR_VERDICT_OFF_LAST_CTRL_TS, t6);
	uint32_t self = r->self_index, k, f, n;
	int late = (int64_t)(t6 - t5) > SEEN_LATE_NS;

	struct hist *H;

	if (late)
		seen_late++;

	pthread_mutex_lock(&stats_lock);
	H = win[active];
	records_seen++;
	if (last_record_ns)
		hist_add(&H[H_GAP], t6 - last_record_ns);
	last_record_ns = t6;

	/* our own requests commit in order: frag_count[self] counts them off */
	if (dev.zc_lapped != seen_lapped) {
		seen_lapped = dev.zc_lapped;
		own_synced = 0;
		own_nprev = 0;
	}
	if (own_synced) {
		for (n = r->frag_count[self]; n; n--, committed++)
			if (committed < proposed) {
				const struct probe_hdr *h = &own[committed % OWN_N];
				uint64_t t[CSV_T] = { h->t0_ns, h->t1_ns, 0, 0, 0, t5, t6, 0, 0, 0, t_land, t_lfrag, t_lctrl };
				hist_add(&H[H_COMMIT], t6 - t[0]);
				hist_add(&H[H_COMMIT_H], t6 - t[1]);
				csv_line(self, (uint32_t)committed, r->round_id, t);
			}
	} else {
		if (own_nprev == 2 && own_prev[0].round + 2 == r->round_id && own_prev[1].round + 1 == r->round_id &&
		    own_prev[0].c == r->prop_consumer && own_prev[1].f == 0 && r->frag_count[self] == 0) {
			uint64_t c = (uint32_t)(r->prop_consumer - consumer_base);

			if (c > committed)
				own_unmatched += c - committed;
			committed = c;
			own_synced = 1;
		} else {
			if (own_nprev == 2)
				own_prev[0] = own_prev[1];
			else
				own_nprev++;
			own_prev[own_nprev - 1].round = r->round_id;
			own_prev[own_nprev - 1].c = r->prop_consumer;
			own_prev[own_nprev - 1].f = r->frag_count[self];
		}
	}

	/* the peers' requests: the whole journey */
	for (k = 0; k < r->node_count; k++) {
		if (k == self || !(r->present_set & (1u << k)))
			continue;
		for (f = 0; f < r->frag_count[k]; f++) {
			const uint8_t *p = page(ctx, r->round_id, k, f);
			const struct probe_hdr *h = (const struct probe_hdr *)p;
			uint64_t t[CSV_T] = { 0 };

			if (!p || h->magic != PROBE_MAGIC)
				continue;
			peer_reqs++;
			t[0] = h->t0_ns;
			t[1] = h->t1_ns;
			t[5] = t5;
			t[6] = t6;
			t[10] = t_land;
			t[11] = t_lfrag;
			t[12] = t_lctrl;
			if (!stamped(h->t2_arrive)) {           /* the cluster runs without CFG_PROBE */
				peer_unstamped++;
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
				peer_disordered++;              /* a stamp from another second, or a torn record */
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
	pthread_mutex_unlock(&stats_lock);

	if (o.verbose)
		printf("seq %" PRIu64 " round %" PRIu64 " run 0x%x commit 0x%02x present 0x%02x frags [%u %u %u] consumer %u\n",
		       r->seq, r->round_id, r->run_id, r->commit_set, r->present_set,
		       r->frag_count[0], r->frag_count[1], r->frag_count[2], r->prop_consumer);
}

/* ---- the zero-copy path: the page in place, header skipped ---- */
static const uint8_t *zc_page(void *ctx, uint64_t round, uint32_t node, uint32_t frag)
{
	uint32_t len;
	const uint8_t *p = ssr_zc_page(ctx, round, node, frag, &len);
	return len >= sizeof(struct probe_hdr) ? p + SSR_PAGE_PAYLOAD_OFFSET : NULL;
}

static void *zc_consumer(void *arg)
{
	struct ssr_record r;
	(void)arg;
	pin_this_thread(consumer_cpu);
	ssr_zc_reset_cursor(&dev);      /* now, not at map time 30 ms ago: that was 16 laps of the ring */
	__atomic_store_n(&consumer_ready, 1, __ATOMIC_RELEASE);

	while (!stop_flag) {
		const uint8_t *raw;
		if (ssr_zc_poll(&dev, &r, &raw))
			on_record(&r, raw, zc_page, &dev);
		/* and otherwise spin: the core is ours */
	}
	return NULL;
}

/* ---- the kernel path: read() concatenated each node's pieces ---- */
struct copy_ctx {
	struct ssr_delivery *d;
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

static void *copy_consumer(void *arg)
{
	// TODO: calculate the maximum size based on the number of nodes and fragments
	// For now, we'll use a conservative estimate
	size_t cap = sizeof(struct ssr_delivery) + (size_t)dev.info.node_count * dev.info.region_pages * REQ_BYTES;
	uint8_t *buf = malloc(cap);
	uint64_t last_seq = 0;
	(void)arg;
	pin_this_thread(consumer_cpu);
	ssr_dev_reset_cursor(&dev);
	__atomic_store_n(&consumer_ready, 1, __ATOMIC_RELEASE);

	while (!stop_flag) {
		int n = ssr_dev_recv_copy(&dev, buf, cap);
		struct ssr_delivery *d = (struct ssr_delivery *)buf;
		struct ssr_record r;
		struct copy_ctx c = { d, buf + sizeof(*d) };

		if (n == -EINTR)
			continue;
		if (n == -EIO) {
			/* The pages of the record we were on are gone: the payload ring
			 * holds 64 rounds (512 us at 8 us) and we were further behind
			 * (-14, 2026-10-06: a 1.6 ms stall, the page of round R carried
			 * R + 128). The driver still calls that -EIO; until it skips
			 * ahead itself, do it here and count it as lost, like the
			 * zero-copy poller's lap. */
			ssr_dev_reset_cursor(&dev);
			dev.zc_lapped++;
			continue;
		}
		if (n < 0) {
			fprintf(stderr, "read: %s\n", strerror(-n));
			break;
		}
		ssr_record_decode(d->record, &r);
		/* The driver skips ahead by itself when the verdict or the payload
		 * ring lapped us (2026-10-06) and says nothing: a gap in seq is the
		 * only trace. Count it like a lap of the zero-copy poller, so the
		 * own-request count resynchronises and `lost` shows it. */
		if (last_seq && r.seq != last_seq + 1)
			dev.zc_lapped++;
		last_seq = r.seq;
		on_record(&r, d->record, copy_page, &c);
	}
	free(buf);
	return NULL;
}

/* ---- the producer ---- */
static int propose_one(uint32_t seq, uint8_t *piece, uint64_t t0, uint64_t now)
{
	struct probe_hdr *h = (struct probe_hdr *)piece;
	int ret;

	h->magic = PROBE_MAGIC;
	h->node = dev.info.node_id;
	h->seq = seq;
	h->t0_ns = t0;              /* created; a real application builds its batch between t0 and t1 */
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
		proposed = (uint64_t)seq + 1;
		/* zero-copy: the entry only; the main loop rings the doorbell (DB_BATCH) */
		ret = o.zc ? ssr_zc_post(&dev, piece, REQ_BYTES) : ssr_dev_propose_copy(&dev, piece, REQ_BYTES);
		if (ret != -EAGAIN || stop_flag)
			break;
		if (o.zc)
			ssr_zc_doorbell(&dev);  /* full: whatever is posted must reach the NIC to drain */
		proposed = seq;         /* not in the ring yet */
		/* Open loop (an interval): the ring is full, the request is lost,
		 * the schedule goes on - that is what an overloaded node looks
		 * like, and the rejection rate is the measurement. Closed loop
		 * (no interval): wait for a slot. */
		if (o.interval_ns)
			return -EAGAIN;
		now = now_ns();
	}
	if (ret < 0) {
		proposed = seq;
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

/* ---- cores ---- */
static int nic_numa_node(const char *devpath)
{
	char sys[512];
	const char *name = strrchr(devpath, '/') ? strrchr(devpath, '/') + 1 : devpath;
	FILE *f;
	int node = -1;

	snprintf(sys, sizeof sys, "/sys/class/ssr/%s/device/../numa_node", name);
	f = fopen(sys, "r");
	if (f) {
		if (fscanf(f, "%d", &node) != 1) node = -1;
		fclose(f);
	}
	return node;
}

/* All of this process's memory on the NIC's NUMA node, and none of it under
 * automatic NUMA balancing. On the two-node Xeons (-12, -13, -14) the kernel's
 * task_numa_work unmaps the bench's pages every scan period to sample where
 * they are used and then migrates them: one 20 s run at 10 % load on -13 took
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
#define POLL_US_PARAM "/sys/module/mqnic_app_ssr/parameters/poll_us"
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

/* Pin the poller thread of our device (ssr<N>-poll, N from /dev/ssr<N>) to cpu. */
static void pin_poller(int cpu)
{
	char want[32], comm[64], path[300];
	const char *n = strrchr(o.dev, 'r');
	DIR *proc = opendir("/proc");
	struct dirent *e;

	snprintf(want, sizeof want, "ssr%s-poll", n ? n + 1 : "0");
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
	uint64_t dp = proposed - rep_proposed, dc = committed - rep_committed;
	uint64_t dpeer = peer_reqs - rep_peers, dlost = dev.zc_lapped - rep_lapped;
	uint64_t dclk = seen_late - rep_late, drej = rejected - rep_rejected;

	rep_proposed = proposed; rep_committed = committed; rep_peers = peer_reqs; rep_records = records_seen;
	rep_lapped = dev.zc_lapped; rep_late = seen_late; rep_rejected = rejected;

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
	struct ssr_status s;

	if (ssr_dev_status(&dev, &s))
		return;
	printf("status 0x%02x run 0x%x sound 0x%02x round %llu commits %llu halts %u fault 0x%x seq %llu prop %u/%u\n",
	       s.core_status, s.cur_run_id, s.sound_set, (unsigned long long)s.cur_round,
	       (unsigned long long)s.commit_count, s.halt_count, s.fault,
	       (unsigned long long)s.seq, s.prop_producer, s.prop_consumer);
	if (s.core_status & SSR_CORE_STATUS_HALTED)
		printf("HALTED: reason %u round %llu witness 0x%02x sound before 0x%02x\n",
		       s.halt_reason, (unsigned long long)s.halt_round, s.halt_witness,
		       (s.halt_sound_set >> 8) & 0xff);
}

static void usage(const char *p)
{
	fprintf(stderr,
		"usage: %s [--dev /dev/ssr0] [--mode zc|copy|copyfast|copybusy] [--activate RUN --membership M [--rounds-ahead N]]\n"
		"          [--count N] [--seconds S] [--interval-us U | --interval-ns N] [--poisson] [--out FILE.csv] [--series FILE] [--verbose] [--cpu C]\n"
		"  runs until ^C, --count N requests or --seconds S, one line of rates and percentiles a second,\n"
		"  then the whole run's distributions and one SUMMARY line; an interval is open loop (a full ring\n"
		"  rejects the request and the schedule goes on), no interval is closed loop\n"
		"       %s [--enable] --monitor SECONDS\n"
		"  a request is one %d-byte fragment; --out writes node,seq,round,t0..t6 (PHC ns) per request seen\n"
		"  --enable turns the timing on without joining a run, so --monitor shows the round advancing\n",
		p, p, REQ_BYTES);
	exit(2);
}

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "dev", 1, 0, 'd' }, { "mode", 1, 0, 'm' }, { "activate", 1, 0, 'a' },
		{ "membership", 1, 0, 'M' }, { "rounds-ahead", 1, 0, 'r' }, { "count", 1, 0, 'c' },
		{ "interval-us", 1, 0, 'i' }, { "interval-ns", 1, 0, 'I' }, { "seconds", 1, 0, 'S' }, { "poisson", 0, 0, 'P' }, { "out", 1, 0, 'o' },
		{ "verbose", 0, 0, 'v' }, { "monitor", 1, 0, 'w' }, { "cpu", 1, 0, 'C' }, { "series", 1, 0, 'Z' }, { "hist", 1, 0, 'H' },
		{ "enable", 0, 0, 'e' }, { 0, 0, 0, 0 },
	};
	int c, ret;
	pthread_t consumer, csv_thread, rep_thread, clk_tid;
	uint8_t *piece;
	uint64_t t0, t1, deadline;

	while ((c = getopt_long(argc, argv, "d:m:a:M:r:c:i:I:S:Po:vw:C:eZ:", lo, NULL)) != -1) {
		switch (c) {
		case 'd': o.dev = optarg; break;
		case 'm':
			o.mode = optarg;
			o.zc = strcmp(optarg, "zc") == 0;
			if (!o.zc && strcmp(optarg, "copy") && strcmp(optarg, "copyfast") && strcmp(optarg, "copybusy"))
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
		case 'H': o.hist = optarg; break;
		case 'o': o.out = optarg; break;
		case 'Z': o.series = optarg; break;
		case 'v': o.verbose = 1; break;
		case 'w': o.monitor_s = atoi(optarg); break;
		case 'C': o.pin_cpu = atoi(optarg); break;
		case 'e': o.enable = 1; break;
		default: usage(argv[0]);
		}
	}
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);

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

	ret = ssr_dev_open(&dev, o.dev);
	if (ret) {
		fprintf(stderr, "open %s: %s\n", o.dev, strerror(-ret));
		return 1;
	}
	printf("%s: node %u of %u, round %u ns, proposal ring 2^%u, mode %s\n", o.dev,
	       dev.info.node_id, dev.info.node_count, dev.info.round_ns, dev.info.prop_depth_log2,
	       o.mode);
	ssr_clock_open_for_ssr(o.dev);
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
		ret = ssr_dev_enable(&dev);
		if (ret) {
			fprintf(stderr, "enable: %s\n", strerror(-ret));
			print_status();
			return 1;
		}
	}

	if (o.activate) {
		ret = ssr_dev_activate(&dev, o.run_id, o.membership, 0, o.rounds_ahead);
		if (!ret)
			ret = ssr_dev_wait_running(&dev, o.run_id, (int)(o.rounds_ahead * dev.info.round_ns / 1000000) + 2000);
		if (ret) {
			fprintf(stderr, "activate run 0x%x: %s\n", o.run_id, strerror(-ret));
			print_status();
			return 1;
		}
		printf("running run 0x%x membership 0x%02x\n", o.run_id, o.membership);
	}

	/* A cluster that is not running (ssrd restarted and nobody did
	 * prepare/start, or a halt) takes 64 + 16 proposals into the ring and
	 * the NIC's slots and then says EAGAIN forever, with no record to
	 * explain it. Say so instead. --monitor is for looking at exactly
	 * that state, so it is exempt. */
	if (!o.monitor_s) {
		struct ssr_status s;

		if (ssr_dev_status(&dev, &s))
			return 1;
		if (s.core_status & SSR_CORE_STATUS_HALTED || !(s.core_status & SSR_CORE_STATUS_TIMING_ARMED) || !s.cur_run_id) {
			fprintf(stderr, "cluster not running on %s (status 0x%02x, run 0x%x%s): prepare/start it with ssrctl first\n",
				o.dev, s.core_status, s.cur_run_id, (s.core_status & SSR_CORE_STATUS_HALTED) ? ", HALTED" : "");
			print_status();
			return 3;
		}
	}

	dev.zc_room_from_records = getenv("SSR_ROOM_MMIO") ? 0 : 1;     /* SSR_ROOM_MMIO=1: the old register read */
	if (o.zc) {
		ret = ssr_dev_map(&dev);        /* resets the zero-copy cursor too */
		if (ret) {
			fprintf(stderr, "mmap: %s\n", strerror(-ret));
			return 1;
		}
	} else {
		/* The tx mode is the device's, so every copy run sets it. A module
		 * from before 2026-10-06 has no such ioctl and only the register
		 * reads: fine for copy, not for copyfast. */
		ret = ssr_dev_set_tx_mode(&dev, strcmp(o.mode, "copy") ? SSR_TX_MODE_LAZY : SSR_TX_MODE_REG_READS);
		if (ret && !(ret == -ENOTTY && !strcmp(o.mode, "copy"))) {
			fprintf(stderr, "set tx mode: %s (load the module of 2026-10-06 for copyfast)\n", strerror(-ret));
			return 1;
		}
		/* The run may have been committing for a long time before we came:
		 * start from the hardware's next record, not from wherever the
		 * driver's cursor was left. */
		ssr_dev_reset_cursor(&dev);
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
		ssr_dev_close(&dev);
		return 0;
	}

	piece = calloc(1, REQ_BYTES);
	if (!piece)
		return 1;
	{
		struct ssr_status st;
		if (ssr_dev_status(&dev, &st))
			return 1;
		consumer_base = st.prop_consumer;
	}
	pick_cores(&consumer_cpu, &producer_cpu);
	printf("cores: consumer %d, producer %d (NIC on NUMA node %d)\n", consumer_cpu, producer_cpu, nic_numa_node(o.dev));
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
		sched_setaffinity(0, sizeof rest, &rest);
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
	pthread_create(&clk_tid, NULL, ssr_clock_thread, (void *)&stop_flag);       /* off the two pinned cores, like the rest */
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
	 * out of the measurement. 2026-10-06. */
	t0 = now_ns() + 200000000ULL;
	report_t0 = t0;
	pthread_create(&rep_thread, NULL, reporter, NULL);
	pin_this_thread(producer_cpu);                  /* last: nothing else is created after this */
	{
		/* Open loop on an absolute schedule: request i goes at t0 + i x interval,
		 * so a slow iteration is caught up, not carried forward. Spinning, no
		 * sleeping: usleep(1) is 50 us on these kernels and quantised the
		 * request phase within the round. */
		uint64_t t_end = o.seconds ? t0 + (uint64_t)o.seconds * 1000000000ULL : UINT64_MAX;
		uint64_t due = t0, rng = 0x9E3779B97F4A7C15ULL ^ t0, created, now;

		for (uint64_t i = 0; (!o.count || i < o.count) && !stop_flag; i++) {
			/* A strictly periodic source locks its phase to the 8 us round
			 * (every request of a 2857 ns schedule lands at one of 14 phases,
			 * forever) and the latency it measures is that of those phases,
			 * not of the system: 44 us at 40 % and 12 us at 50 % on
			 * 2026-10-04. Poisson arrivals (exponential gaps, the interval
			 * as the mean) spread the phase; the mean rate is the same. */
			if (o.poisson) {
				double u;
				rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;          /* xorshift64 */
				u = (double)(rng >> 11) / 9007199254740992.0;                 /* (0, 1) */
				due += (uint64_t)(-log(1.0 - u) * (double)o.interval_ns);
			} else
				due = t0 + i * o.interval_ns;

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
				ssr_zc_doorbell(&dev);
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
					sched_late++;
					sched_stalls += !was_late;
				}
				was_late = (int64_t)lag > 20000;
				if ((int64_t)lag > (int64_t)sched_lag_max) {
					sched_lag_max = lag;
					sched_lag_max_at = due - t0;
				}
			}
			ret = propose_one((uint32_t)proposed, piece, created, now);   /* not i: a rejected slot takes no number */
			if (ret == -EAGAIN) {
				rejected++;
				continue;
			}
			if (ret) {
				fprintf(stderr, "propose %" PRIu64 ": %s\n", i, strerror(-ret));
				break;
			}
		}
	}
	if (o.zc)
		ssr_zc_doorbell(&dev);
	t1 = now_ns();

	/* let the last ones commit (after ^C too): a round plus the control
	 * period, generously */
	deadline = now_ns() + 200000000ULL;
	while (committed < proposed && now_ns() < deadline)
		usleep(100);
	stop_flag = 1;
	pthread_join(rep_thread, NULL);
	pthread_join(clk_tid, NULL);
	if (!o.zc)
		pthread_cancel(consumer);           /* read() may be blocked */
	pthread_join(consumer, NULL);

	printf("\noffered %" PRIu64 " requests of %d B in %.3f s (%.1f/s): %" PRIu64 " proposed, %" PRIu64 " rejected (ring full); committed %" PRIu64 ", records %" PRIu64 "\n",
	       proposed + rejected, REQ_BYTES, (t1 - t0) / 1e9, (proposed + rejected) * 1e9 / (double)(t1 - t0 ? t1 - t0 : 1),
	       proposed, rejected, committed, records_seen);
	printf("clock: rate %+.3f ppm, fit residual %.0f ns rms at the end\n", (ssr_clock_cur.rate - 1.0) * 1e6, ssr_clock_rms_ns);
	printf("records lost to the ring lapping the poller %" PRIu64 ", torn reads re-polled %" PRIu64 ", CSV lines dropped %" PRIu64 ", records seen >50 us after their decision %" PRIu64 "\n",
	       dev.zc_lapped, dev.zc_torn, csv_dropped, seen_late);
	if (dev.zc_lapped)
		printf("WARNING: records were lost; %" PRIu64 " own requests committed while the count was resynchronising "
		       "have no latency (the stalled ones: the own tail is understated)%s; the peers' segments are unaffected.\n",
		       own_unmatched, own_synced ? "" : ", and the count was NOT resynchronised by the end");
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
	}
	hist_report(hist_name[H_COMMIT], &cum[H_COMMIT]);
	hist_report(hist_name[H_COMMIT_H], &cum[H_COMMIT_H]);
	hist_report(hist_name[H_PROPOSE], &cum[H_PROPOSE]);
	printf("rejected (ring full, open loop) %" PRIu64 "; producer behind schedule by > 20 us: %" PRIu64 " sends in %" PRIu64
	       " stalls, worst %.1f us at %.3f s\n",
	       rejected, sched_late, sched_stalls, sched_lag_max / 1e3, sched_lag_max_at / 1e9);
	printf("peers' requests seen %" PRIu64 " (%" PRIu64 " without hardware stamps, %" PRIu64 " with stamps out of order):\n",
	       peer_reqs, peer_unstamped, peer_disordered);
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
		printf("SERIES file=%s first_round=%" PRIu64 " rounds=%" PRIu64 " stride=%u round_ns=%u\n", o.series,
		       series_first, used, series_stride, dev.info.round_ns);
	}
	/* --hist: the commit latency's whole histogram, "lo_ns count" a non-empty
	 * 10 ns bin (the format of wvr-bench, scar-bench and Mu's main-ol --hist) */
	if (o.hist) {
		FILE *hf = fopen(o.hist, "w");
		if (hf) {
			const struct hist *h = &cum[H_COMMIT];
			fprintf(hf, "# latency histogram, ns: bin_lo count (bins of %d ns)\n", HIST_BIN_NS);
			for (size_t b = 0; b < HIST_BINS; b++)
				if (h->bins[b]) fprintf(hf, "%zu %u\n", b * HIST_BIN_NS, h->bins[b]);
			fprintf(hf, "# over %" PRIu64 " max %" PRId64 " n %" PRIu64 " below %" PRIu64 "\n",
				h->above, h->max, h->n, h->below);
			fclose(hf);
		} else
			perror(o.hist);
	}
	/* one line for scripts: everything a sweep plots */
	printf("SUMMARY node=%u mode=%s arrivals=%s interval_ns=%" PRIu64 " seconds=%.3f proposed=%" PRIu64 " rejected=%" PRIu64
	       " committed=%" PRIu64 " offered_rps=%.1f committed_rps=%.1f records=%" PRIu64   " lost=%" PRIu64 " own_unmatched=%" PRIu64 " own_synced=%d torn=%" PRIu64 " seen_late=%" PRIu64 " sched_late=%" PRIu64 " sched_stalls=%" PRIu64 " sched_lag_max_us=%.1f sched_lag_max_at_s=%.3f"
	       " peers=%" PRIu64 " lat_min=%.2f lat_p50=%.2f lat_p90=%.2f lat_p99=%.2f lat_p999=%.2f lat_max=%.2f lat_mean=%.2f"
	       " lath_p50=%.2f lath_p99=%.2f lath_max=%.2f"
	       " hop_p50=%.2f hop_p99=%.2f app_nic_p50=%.2f app_nic_p99=%.2f nic_wire_p50=%.2f nic_wire_p99=%.2f"
	       " rx_dec_p50=%.2f rx_dec_p99=%.2f dec_app_p50=%.2f dec_app_p99=%.2f total_p50=%.2f total_p99=%.2f propose_p50=%.2f propose_p99=%.2f"
	       " ev_halt=%" PRIu64 " ev_leave=%" PRIu64 " ev_join=%" PRIu64 " gaps=%" PRIu64 " gap_rounds=%" PRIu64 " gap_max=%" PRIu64 "\n",
	       dev.info.node_id, o.mode, o.poisson ? "poisson" : "periodic", o.interval_ns, (t1 - t0) / 1e9, proposed + rejected, rejected, committed,
	       (proposed + rejected) * 1e9 / (double)(t1 - t0 ? t1 - t0 : 1), committed * 1e9 / (double)(t1 - t0 ? t1 - t0 : 1),
	       records_seen, dev.zc_lapped, own_unmatched, own_synced, dev.zc_torn, seen_late, sched_late, sched_stalls, sched_lag_max / 1e3, sched_lag_max_at / 1e9, peer_reqs,
	       cum[H_COMMIT].n ? cum[H_COMMIT].min / 1e3 : 0.0, hist_pct(&cum[H_COMMIT], 500), hist_pct(&cum[H_COMMIT], 900),
	       hist_pct(&cum[H_COMMIT], 990), hist_pct(&cum[H_COMMIT], 999), cum[H_COMMIT].n ? cum[H_COMMIT].max / 1e3 : 0.0,
	       cum[H_COMMIT].n ? (double)cum[H_COMMIT].sum / cum[H_COMMIT].n / 1e3 : 0.0,
	       hist_pct(&cum[H_COMMIT_H], 500), hist_pct(&cum[H_COMMIT_H], 990), cum[H_COMMIT_H].n ? cum[H_COMMIT_H].max / 1e3 : 0.0,
	       hist_pct(&cum[H_HOP], 500), hist_pct(&cum[H_HOP], 990), hist_pct(&cum[H_APP_NIC], 500), hist_pct(&cum[H_APP_NIC], 990),
	       hist_pct(&cum[H_NIC_WIRE], 500), hist_pct(&cum[H_NIC_WIRE], 990), hist_pct(&cum[H_RX_DECIDE], 500), hist_pct(&cum[H_RX_DECIDE], 990),
	       hist_pct(&cum[H_DECIDE_APP], 500), hist_pct(&cum[H_DECIDE_APP], 990), hist_pct(&cum[H_TOTAL], 500), hist_pct(&cum[H_TOTAL], 990),
	       hist_pct(&cum[H_PROPOSE], 500), hist_pct(&cum[H_PROPOSE], 990), ev_halt, ev_leave, ev_join, gaps, gap_rounds, gap_max);

	if (saved_poll_us >= 0)
		set_poll_us(saved_poll_us);
	ssr_dev_close(&dev);
	return committed == proposed ? 0 : 3;
}
