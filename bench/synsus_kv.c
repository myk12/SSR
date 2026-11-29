// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * synsus_kv - the replicated key-value store (kv.h, docs/kvstore.md) on Synsus's zero-copy path: YCSB clients in this
 * process, open loop, every replica serving its own.
 *
 *   producer   (main thread) kv_client_run: Poisson arrivals at --rate commands/s, one open piece per partition,
 *              the piece budget (90 % of frags / T of this card's configuration); post = synsus_zc_post (a full
 *              proposal ring rejects the piece), doorbell = synsus_zc_doorbell
 *   consumer   synsus_zc_poll: each commit's pieces in log order (replica id, then fragment) to kv_deliver - the
 *              peers' in place in the payload ring, our own in place in the proposal ring (local delivery) - and
 *              kv_mark(round) after each; records go back (synsus_zc_done, in order) once every apply thread has
 *              passed a later commit's mark
 *   apply      kv.c's threads; our own pieces (their first command names the origin) complete our commands
 *
 * The marks are round ids, the same on every replica, so the DIGEST lines (--digest FILE) of two replicas can be
 * compared round by round (a digest at every round that is a multiple of 2^16) when every replica starts at one
 * round (--start-round R: the clients wait for it and the log is applied from it; kv_sweep.sh takes R from
 * --print-round on node 0 plus a few seconds).
 *
 * The run's store is lost (state_lost=1 in SUMMARY, its numbers not to be used) if this replica halts or leaves
 * (no catch-up yet), loses a record or a peer's page, or the slowest apply thread falls more than half the
 * payload ring behind the newest round (apply_lapped: past that it would read pages a later round overwrote;
 * the store's saturation, the run stops).
 *
 * Usage (sweeps: scripts/kv_sweep.sh):
 *   synsus-kv --dev /dev/synsus0 --rate 5e6 --seconds 20 --parts 8 --keys 10000000 --zipf 0.99 --read-pct 50 \
 *          --cpu 31 [--hist FILE] [--digest FILE]
 * Cores with --cpu C: producer C, consumer C+2, apply threads C+4, C+6, ... (a NUMA node's cores are every other
 * number on these hosts); --apply-cores a,b,... instead.
 */
#define _GNU_SOURCE
#include "kv.h"
#include "synsus_dev.h"

#include <errno.h>
#include <getopt.h>
#include <inttypes.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

#define PEND_N  (1u << 14)            /* records polled and not yet given back */

static struct {
	const char *dev, *hist, *digest, *dump;
	double rate, seconds, piece_rate, lead_in_ms;
	uint64_t start_round;
	int cpu, print_round;
	char apply_cores[256];
} o = { .dev = "/dev/synsus0", .rate = 1e6, .seconds = 10, .cpu = -1, .lead_in_ms = 300 };
static struct kv_opts ko = { .parts = 8, .keys = 10000000, .zipf = 0.99, .read_pct = 50 };

static struct synsus_dev dev;

/* --dump FILE: (round, node, fragment, CRC32C of the piece) of the first DUMP_N pieces delivered from the start
 * round on, to find where two replicas' logs differ (the digests say only that they do) */
#define DUMP_N (1u << 20)
static struct dump_ent { uint64_t round; uint32_t node_frag, crc; } *dump;
static uint32_t ndump;
__attribute__((target("sse4.2"))) static uint32_t piece_crc(const uint8_t *p)
{
	uint32_t c = 0;
	for (uint32_t i = 0; i < KV_PIECE_BYTES; i += 8) {
		uint64_t w;
		memcpy(&w, p + i, 8);
		c = (uint32_t)__builtin_ia32_crc32di(c, w);
	}
	return c;
}
static volatile int stop_flag, consumer_ready, consumer_stop;

static struct __attribute__((aligned(128))) {   /* the consumer's, apart from the producer's lines */
	uint64_t records, commits, halts, leaves, joins, outcomes, missing_pages, apply_lapped, own_pieces, bad;
	uint64_t gap_max, gap_at, lap_at, lap_rounds;   /* the consumer's longest stall; the lap: when, how far */
	uint64_t first_round;                           /* the first commit polled */
} cst;

static void on_signal(int sig) { (void)sig; stop_flag = 1; }

static void pin(int cpu)
{
	cpu_set_t set;
	if (cpu < 0)
		return;
	CPU_ZERO(&set);
	CPU_SET(cpu, &set);
	pthread_setaffinity_np(pthread_self(), sizeof set, &set);
}

/* Memory on the NIC's node and out of NUMA balancing (synsus_bench.c bind_memory_to_nic_node: its scans stalled the
 * pinned threads 1-6 ms on the two-node Xeons). */
static void bind_memory(void)
{
	char sys[512];
	const char *name = strrchr(o.dev, '/') ? strrchr(o.dev, '/') + 1 : o.dev;
	int node = -1;
	unsigned long mask;

	snprintf(sys, sizeof sys, "/sys/class/synsus/%s/device/../numa_node", name);
	FILE *f = fopen(sys, "r");
	if (f) {
		if (fscanf(f, "%d", &node) != 1) node = -1;
		fclose(f);
	}
	if (node < 0 || node >= 64)
		return;
	mask = 1UL << node;
	if (syscall(SYS_set_mempolicy, 2 /* MPOL_BIND */, &mask, 8 * sizeof mask + 1))
		perror("set_mempolicy");
}

/* ---- the producer's two calls ---- */
static int zc_post(void *ctx, const void *piece, uint32_t len)
{
	(void)ctx;
	return synsus_zc_post(&dev, piece, len) > 0 ? 0 : -1;
}
static void zc_doorbell(void *ctx) { (void)ctx; synsus_zc_doorbell(&dev); }

/* ---- the consumer ---- */
static struct synsus_record pend[PEND_N];

static uint64_t t_run;   /* the schedule's start: times in SUMMARY are seconds from it (negative: the lead-in) */
static double rel_s(uint64_t t) { return t ? ((double)t - (double)t_run) / 1e9 : 0.0; }

static void *consumer(void *arg)
{
	struct synsus_record r;
	uint64_t polled = 0, done = 0, ring_rounds = 1ull << dev.info.pay_depth_log2, oldest_round = 0;
	(void)arg;

	pin(o.cpu >= 0 ? o.cpu + 2 : -1);
	synsus_zc_reset_cursor(&dev);
	__atomic_store_n(&consumer_ready, 1, __ATOMIC_RELEASE);
	uint64_t last = kv_now();
	while (!consumer_stop) {
		uint64_t now = kv_now();
		if (now - last > cst.gap_max) {
			cst.gap_max = now - last;
			cst.gap_at = now;
		}
		last = now;
		/* back to the producer: every record up to the last commit all apply threads have passed */
		uint64_t a = kv_applied();
		while (done < polled) {
			const struct synsus_record *x = &pend[done & (PEND_N - 1)];
			if (x->kind == SYNSUS_VERDICT_KIND_COMMIT && x->round_id > a)
				break;
			if (x->kind == SYNSUS_VERDICT_KIND_COMMIT)
				oldest_round = x->round_id;
			synsus_zc_done(&dev, x);
			done++;
		}
		/* events after the last commit wait for the next one's mark (they hold no pieces) */
		if (polled - done >= PEND_N || !synsus_zc_poll(&dev, &r, NULL))
			continue;
		cst.records++;
		if (r.kind == SYNSUS_VERDICT_KIND_COMMIT) {
			cst.commits++;
			if (!cst.first_round)
				cst.first_round = r.round_id;
			/* rounds before the common start hold nothing of the store's (no replica proposes before it) */
			for (uint32_t k = 0; r.round_id >= o.start_round && k < r.node_count; k++) {
				for (uint32_t f = 0; f < r.frag_count[k]; f++) {
					const uint8_t *p;
					if (k == r.self_index) {
						p = synsus_zc_own(&dev, &r, f);
						cst.own_pieces++;
					} else if (r.present_set & (1u << k)) {
						p = synsus_zc_page(&dev, r.round_id, k, f, NULL) + SYNSUS_PAGE_PAYLOAD_OFFSET;
					} else {
						p = NULL;
					}
					if (!p) {
						cst.missing_pages++;
						continue;
					}
					if (dump && ndump < DUMP_N)
						dump[ndump++] = (struct dump_ent){ r.round_id, k << 16 | f, piece_crc(p) };
					if (kv_deliver(p))
						cst.bad++;
				}
			}
			kv_mark(r.round_id);
			/* the slowest apply thread must stay within half the payload ring of this round */
			if (oldest_round && r.round_id - oldest_round > ring_rounds / 2 && !cst.apply_lapped) {
				cst.apply_lapped = 1;
				cst.lap_at = kv_now();
				cst.lap_rounds = r.round_id - oldest_round;
				stop_flag = 1;
			}
		} else if (r.kind == SYNSUS_VERDICT_KIND_HALT) {
			cst.halts++;
		} else if (r.kind == SYNSUS_VERDICT_KIND_LEAVE) {
			cst.leaves++;
		} else if (r.kind == SYNSUS_VERDICT_KIND_JOIN) {
			cst.joins++;
		} else if (r.kind == SYNSUS_VERDICT_KIND_OUTCOME) {
			cst.outcomes++;
		}
		pend[polled++ & (PEND_N - 1)] = r;
	}
	return NULL;
}

static void usage(const char *p)
{
	fprintf(stderr, "usage: %s [--dev /dev/synsus0] --rate CMDS_PER_S --seconds S [--parts P] [--keys K] [--zipf THETA|0] "
		"[--read-pct R] [--cpu C | --apply-cores a,b,..] [--piece-rate PIECES_PER_S] [--hist FILE] [--digest FILE] "
		"[--start-round R | --lead-in-ms MS]\n       %s [--dev /dev/synsus0] --print-round\n", p, p);
	exit(2);
}

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "dev", 1, 0, 'd' }, { "rate", 1, 0, 'r' }, { "seconds", 1, 0, 's' }, { "parts", 1, 0, 'P' },
		{ "keys", 1, 0, 'K' }, { "zipf", 1, 0, 'z' }, { "read-pct", 1, 0, 'R' }, { "cpu", 1, 0, 'c' },
		{ "apply-cores", 1, 0, 'a' }, { "piece-rate", 1, 0, 'b' }, { "hist", 1, 0, 'H' }, { "digest", 1, 0, 'D' },
		{ "lead-in-ms", 1, 0, 'L' }, { "dump", 1, 0, 'U' }, { "start-round", 1, 0, 'S' }, { "print-round", 0, 0, 'p' }, { 0 } };
	int c;
	while ((c = getopt_long(argc, argv, "", lo, NULL)) != -1) {
		switch (c) {
		case 'd': o.dev = optarg; break;
		case 'r': o.rate = atof(optarg); break;
		case 's': o.seconds = atof(optarg); break;
		case 'P': ko.parts = atoi(optarg); break;
		case 'K': ko.keys = strtoull(optarg, NULL, 0); break;
		case 'z': ko.zipf = atof(optarg); break;
		case 'R': ko.read_pct = atoi(optarg); break;
		case 'c': o.cpu = atoi(optarg); break;
		case 'a': snprintf(o.apply_cores, sizeof o.apply_cores, "%s", optarg); break;
		case 'b': o.piece_rate = atof(optarg); break;
		case 'H': o.hist = optarg; break;
		case 'D': o.digest = optarg; break;
		case 'L': o.lead_in_ms = atof(optarg); break;
		case 'S': o.start_round = strtoull(optarg, NULL, 0); break;
		case 'p': o.print_round = 1; break;
		case 'U': o.dump = optarg; dump = calloc(DUMP_N, sizeof *dump); break;
		default: usage(argv[0]);
		}
	}
	if (o.print_round) {   /* for kv_sweep.sh: this card's round now, to name a common start */
		struct synsus_status st;
		if (synsus_dev_open(&dev, o.dev) || synsus_dev_status(&dev, &st))
			return 1;
		printf("%" PRIu64 "\n", (uint64_t)st.cur_round);
		return 0;
	}
	if (o.rate <= 0 || ko.parts < 1 || ko.parts > KV_MAX_PARTS)
		usage(argv[0]);
	for (uint32_t i = 0; i < ko.parts; i++)
		ko.cores[i] = o.cpu >= 0 ? o.cpu + 4 + 2 * (int)i : -1;
	if (o.apply_cores[0]) {
		char *s = o.apply_cores, *t;
		for (uint32_t i = 0; i < ko.parts && (t = strsep(&s, ",")); i++)
			ko.cores[i] = atoi(t);
	}

	bind_memory();
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	if (synsus_dev_open(&dev, o.dev) || synsus_dev_map(&dev)) {
		fprintf(stderr, "%s: open / map failed\n", o.dev);
		return 1;
	}
	uint32_t frags = dev.regs[SYNSUS_REG_CFG_FRAGS_PER_ROUND / 4] & 0xff;
	/* the latency probe writes the PHC stamps into a fragment's first payload beat = the piece's first command
	 * (value bytes), each receiver its own: the replicas' stores would differ (2026-11-04, every digest) */
	if (dev.regs[SYNSUS_REG_CFG_PROBE / 4] & 1) {
		fprintf(stderr, "%s: the latency probe is on (synsus.cfg [cluster] probe = 1); the store needs it off\n", o.dev);
		return 1;
	}
	if (o.piece_rate <= 0)                    /* the budget: 90 % of this node's fragments a second */
		o.piece_rate = 0.9 * frags * 1e9 / dev.info.round_ns;
	ko.node = dev.info.node_id;
	ko.seed = 0x5353524b56ull;               /* kv.c mixes in the node: every replica its own request stream */
	if (mlockall(MCL_CURRENT | MCL_FUTURE))
		perror("mlockall");
	if (kv_start(&ko)) {
		fprintf(stderr, "kv: cannot start the store\n");
		return 1;
	}
	fprintf(stderr, "synsus-kv: node %u of %u, round %u ns x %u frags, piece budget %.2f M/s; %u partitions, %" PRIu64
		" keys, zipf %.2f, %u %% reads; %.3f M commands/s for %.0f s\n", dev.info.node_id, dev.info.node_count,
		dev.info.round_ns, frags, o.piece_rate / 1e6, ko.parts, ko.keys, ko.zipf, ko.read_pct, o.rate / 1e6,
		o.seconds);

	pthread_t ct;
	pthread_create(&ct, NULL, consumer, NULL);
	while (!__atomic_load_n(&consumer_ready, __ATOMIC_ACQUIRE))
		sched_yield();
	pin(o.cpu);

	struct kv_sys sys = { NULL, zc_post, zc_doorbell };
	struct kv_client_opts cl = { .rate = o.rate, .piece_rate = o.piece_rate, .piece_burst = frags, .db_batch = 8 };
	cl.t_start = kv_now() + (uint64_t)(o.lead_in_ms * 1e6);
	if (o.start_round) {
		/* every replica's clients start at one round, and every replica applies the log from it: the stores
		 * begin equal (the same preload) and see the same log, so their digests compare. A replica whose
		 * consumer started after that round missed pieces: start_late=1, its digests are not comparable.
		 * The wait spins (a status read every 100 us): after seconds of usleep the producer's core ran its first
		 * ~15 ms slowly (frequency, caches) and fell 1.6-2.1 ms behind a 15 M/s schedule at once (2026-11-04). */
		struct synsus_status st;
		uint64_t t = kv_now();
		while (!synsus_dev_status(&dev, &st) && st.cur_round < o.start_round) {
			while (kv_now() - t < 100000)
				;
			t = kv_now();
		}
		cl.t_start = kv_now();
	}
	cl.t_end = cl.t_start + (uint64_t)(o.seconds * 1e9);
	t_run = cl.t_start;
	kv_client_run(&cl, &sys, &stop_flag);

	/* the drain: what was posted commits within a few rounds */
	struct kv_totals t;
	uint64_t t_drain = kv_now();
	do {
		usleep(1000);
		kv_totals(&t);
	} while (t.own_done < t.posted_cmds && kv_now() - t_drain < 100000000ull && !cst.apply_lapped);
	consumer_stop = 1;
	pthread_join(ct, NULL);
	kv_stop();
	kv_totals(&t);

	int start_late = o.start_round && cst.first_round > o.start_round;
	int lost = start_late || cst.halts || cst.leaves || cst.missing_pages || cst.apply_lapped || dev.zc_lapped || cst.bad;
	double s = o.seconds;
	printf("SUMMARY mode=synsus-kv node=%u count=%u round_ns=%u frags=%u rate=%.0f seconds=%.1f piece_rate=%.0f "
	       "kv_parts=%u kv_keys=%" PRIu64 " kv_zipf=%.2f kv_read_pct=%u offered=%" PRIu64 " rejected=%" PRIu64
	       " pieces=%" PRIu64 " pieces_partial=%" PRIu64 " fill=%.2f own_per_s=%.0f log_per_s=%.0f applied=%" PRIu64
	       " gets=%" PRIu64 " puts=%" PRIu64 " own_done=%" PRIu64 " own_unknown=%" PRIu64 " bad=%" PRIu64
	       " records=%" PRIu64 " commits=%" PRIu64 " halts=%" PRIu64 " leaves=%" PRIu64 " joins=%" PRIu64
	       " outcomes=%" PRIu64 " missing_pages=%" PRIu64 " apply_lapped=%" PRIu64 " verdict_lapped=%" PRIu64
	       " sched_late=%" PRIu64 " sched_lag_max_us=%.1f state_lost=%d lat_mean_us=%.3f lat_p50_us=%.3f"
	       " lat_p90_us=%.3f lat_p99_us=%.3f lat_p999_us=%.3f lat_p9999_us=%.3f lat_p99999_us=%.3f"
	       " lat_max_us=%.3f lat_over=%" PRIu64 " apply_gap_max_us=%.1f apply_gap_at_s=%.3f apply_gap_part=%u"
	       " cons_gap_max_us=%.1f cons_gap_at_s=%.3f lap_at_s=%.3f lap_rounds=%" PRIu64 " q_stalls=%" PRIu64
	       " sched_lag_at_s=%.3f start_round=%" PRIu64 " first_round=%" PRIu64 " start_late=%d\n",
	       dev.info.node_id, dev.info.node_count, dev.info.round_ns, frags, o.rate, s, o.piece_rate, ko.parts,
	       ko.keys, ko.zipf, ko.read_pct, t.offered, t.rejected, t.posted_pieces, t.partial_pieces,
	       t.posted_pieces ? (double)t.posted_cmds / t.posted_pieces : 0.0, t.own_done / s, t.applied / s, t.applied,
	       t.gets, t.puts, t.own_done, t.own_unknown, t.bad_pieces + cst.bad, cst.records, cst.commits, cst.halts,
	       cst.leaves, cst.joins, cst.outcomes, cst.missing_pages, cst.apply_lapped, dev.zc_lapped, t.sched_late,
	       t.sched_lag_max_ns / 1e3, lost, t.lat_mean_us, kv_lat_pct(0.5), kv_lat_pct(0.9), kv_lat_pct(0.99),
	       kv_lat_pct(0.999), kv_lat_pct(0.9999), kv_lat_pct(0.99999), t.lat_max_ns / 1e3, t.lat_over,
	       t.apply_gap_max_ns / 1e3, rel_s(t.apply_gap_at), t.apply_gap_part, cst.gap_max / 1e3, rel_s(cst.gap_at),
	       rel_s(cst.lap_at), cst.lap_rounds, t.q_stalls,
	       rel_s(t.sched_lag_at), o.start_round, cst.first_round, start_late);
	if (o.hist) {
		FILE *f = fopen(o.hist, "w");
		if (f) { kv_write_hist(f); fclose(f); }
	}
	if (o.dump) {
		FILE *f = fopen(o.dump, "w");
		for (uint32_t i = 0; f && i < ndump; i++)
			fprintf(f, "%" PRIu64 " %u %u %08x\n", dump[i].round, dump[i].node_frag >> 16, dump[i].node_frag & 0xffff,
				dump[i].crc);
		if (f) fclose(f);
	}
	if (o.digest) {
		FILE *f = fopen(o.digest, "w");
		if (f) { kv_write_digests(f); fclose(f); }
	}
	synsus_dev_close(&dev);
	return 0;
}
