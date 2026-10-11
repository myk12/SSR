/* scar-bench - configure, run and measure the scarHW baseline (mqnic_app_scar).
 *
 *   scar-bench [--dev /dev/scar0] status
 *   scar-bench [--dev D] configure --node I --count N --value BYTES --round-ns R
 *              [--adj-ns A] [--boot-ns B] [--engines G] --src-mac M --peer-macs M0,M1,..
 *              (G replication units, scarHW pipelined, Fig. 2b; 1 = vanilla)
 *   scar-bench [--dev D] enable | disable
 *   scar-bench [--dev D] run --seconds S --interval-ns I [--cores P,C] [--poisson 0|1] [--out FILE]
 *              [--start-at UNIX_SECONDS] [--hist FILE]
 *
 * run is the measurement, on every node at once (every replica proposes:
 * scarHW's load distribution, 3.2): an open-loop schedule of requests
 * (Poisson by default), each written into the proposal ring as one entry
 * (zero copy, doorbell by MMIO write, batched when behind schedule), as in
 * ssr-bench and wvr-bench. The value's first 16 bytes are {request number,
 * t(posted)}. A request's latency is t(the decision record holding it, seen
 * by the consumer thread) - t(created), its time on the open-loop schedule
 * (ssr-bench's t0: the same definition for every system of E1); both ends on this host,
 * CLOCK_MONOTONIC_RAW. A full proposal ring (posted - own requests decided
 * >= depth) REJECTS the request and the schedule goes on.
 *
 * The first request on any node starts the cluster (sync-start, Alg. 3);
 * from then on the engines run instances back to back, with heartbeats when
 * nothing is pending, and every decision is a record: keep the consumers
 * running, and disable every node after the run (a record ring nobody reads
 * fills and stops the engine).
 *
 * --start-at: the schedule begins at this CLOCK_REALTIME instant (the consumer
 * runs from the start), so that the three nodes' benches, started one after
 * the other, all read records before the first request starts the cluster.
 *
 * --out FILE: one line per delivered value, "instance proposer request", for
 * comparing the nodes' delivery sequences afterwards.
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

#include "scar_dev.h"

static struct {
	const char *dev, *out, *hist;
	int node, count, value, poisson, engines;
	uint32_t round_ns, adj_ns, boot_ns;
	uint64_t src_mac, peer_mac[8];
	int peers;
	double seconds, interval_ns, start_at;
	int cpu[2];
} o = { .dev = "/dev/scar0", .node = -1, .count = 3, .value = 64, .poisson = 1, .round_ns = 4000, .engines = 1,
	.seconds = 10, .interval_ns = 10000, .cpu = { -1, -1 } };

static struct scar_dev dev;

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
	static const char *names[] = SCAR_CNT_NAMES;
	printf("COUNTERS");
	for (int k = 0; k < SCAR_CNT_COUNT; k++)
		if (names[k][0] != '-') printf(" %s=%u", names[k], scar_rd(&dev, SCAR_REG_CNT(k)));
	printf("\n");
}

static void cmd_status(void)
{
	uint32_t st = scar_rd(&dev, SCAR_REG_STATUS), nd = scar_rd(&dev, SCAR_REG_NODE), eng = scar_rd(&dev, SCAR_REG_ENGINE);
	printf("%s: control 0x%x status 0x%x (started %d running %d halted %d reason %u) id %u of %u value %u B "
	       "round %u ns adj %u ns boot %u ns engines %u of %u\n", dev.path, scar_rd(&dev, SCAR_REG_CONTROL), st, !!(st & SCAR_ST_STARTED),
	       !!(st & SCAR_ST_RUNNING), !!(st & SCAR_ST_HALTED), SCAR_ST_REASON(st), nd & 0xff, (nd >> 8) & 0xff,
	       scar_rd(&dev, SCAR_REG_VALUE_BYTES), scar_rd(&dev, SCAR_REG_ROUND_NS), scar_rd(&dev, SCAR_REG_ADJ_NS),
	       scar_rd(&dev, SCAR_REG_BOOT_NS), scar_rd(&dev, SCAR_REG_ENGINES), scar_rd(&dev, SCAR_REG_UNITS));
	printf("instance %" PRIu64 " round %u V 0x%02x locked 0x%02x suspect 0x%02x | proposals produced %u consumed %u | "
	       "records written %u (host at %u), ring 2^%u\n", scar_rd64(&dev, SCAR_REG_INSTANCE), eng & 0xff,
	       (eng >> 8) & 0xff, (eng >> 16) & 0xff, eng >> 24, scar_rd(&dev, SCAR_REG_PROP_PRODUCER),
	       scar_rd(&dev, SCAR_REG_PROP_CONSUMER), scar_rd(&dev, SCAR_REG_REC_PRODUCER),
	       scar_rd(&dev, SCAR_REG_REC_CONSUMER), scar_rd(&dev, SCAR_REG_REC_DEPTH));
	print_counters();
}

static void cmd_configure(void)
{
	if (scar_rd(&dev, SCAR_REG_CONTROL) & SCAR_CTL_ENABLE) { fprintf(stderr, "disable first\n"); exit(1); }
	if (o.node < 0 || o.node >= o.count || o.count > SCAR_MAX_N || !(o.count & 1) || o.peers != o.count ||
	    o.value < 64 || o.value > SCAR_MAX_VALUE || o.value % 64) {
		fprintf(stderr, "configure needs --node < --count (odd, <= %d), --peer-macs with --count MACs, "
			"--value a multiple of 64 up to %d\n", SCAR_MAX_N, SCAR_MAX_VALUE);
		exit(2);
	}
	unsigned rb = scar_rec_beats(o.count, o.value);
	scar_wr(&dev, SCAR_REG_NODE, o.node | (o.count << 8));
	scar_wr(&dev, SCAR_REG_VALUE_BYTES, o.value);
	scar_wr(&dev, SCAR_REG_ROUND_NS, o.round_ns);
	scar_wr(&dev, SCAR_REG_ADJ_NS, o.adj_ns);
	scar_wr(&dev, SCAR_REG_BOOT_NS, o.boot_ns);
	scar_wr(&dev, SCAR_REG_STAGE_SLOTS, SCAR_STAGE_BEATS / rb);
	scar_wr(&dev, SCAR_REG_ENGINES, o.engines);
	scar_wr(&dev, SCAR_REG_REC_DEPTH, scar_rec_depth_log2(&dev, o.count, o.value));
	scar_wr(&dev, SCAR_REG_SRC_MAC_HI, (uint32_t)(o.src_mac >> 32));
	scar_wr(&dev, SCAR_REG_SRC_MAC_LO, (uint32_t)o.src_mac);
	for (int k = 0; k < o.count; k++) {
		scar_wr(&dev, SCAR_REG_PEER_MAC(k), (uint32_t)o.peer_mac[k]);
		scar_wr(&dev, SCAR_REG_PEER_MAC(k) + 4, (uint32_t)(o.peer_mac[k] >> 32));
	}
	/* a fresh start: proposals flushed, both record rings read from the beginning.
	 * The rings in host memory are zeroed too: the last run's completion
	 * descriptors carry the same sequence numbers 1, 2, ... a new run starts
	 * with, so a consumer would take them for new ones (it did, 2026-10-10: the
	 * consumer index ran past the producer and the engine stopped, reason 3). */
	memset((void *)dev.cpl, 0, dev.info.cpl_ring_bytes);
	memset((void *)dev.rec, 0, dev.info.rec_ring_bytes);
	scar_wr(&dev, SCAR_REG_CONTROL, SCAR_CTL_PROP_FLUSH);
	scar_wr(&dev, SCAR_REG_REC_CONSUMER, 0);
	scar_wr(&dev, SCAR_REG_CPL_CONSUMER, 0);
	scar_wr(&dev, SCAR_REG_CONTROL, 0);
	cmd_status();
}

/* ---------------------------------------------------------------- the measurement */
#define TQ (1u << 22)
static uint64_t *t_post;
static volatile uint64_t posted;          /* requests that entered the ring */
static volatile uint64_t own_done;        /* own requests decided */
static volatile int run_done, cons_ready;
static volatile uint64_t drain_deadline = UINT64_MAX;
static uint64_t rejected, sched_late, max_lag, decisions, hb_only, late, halts, halt_reason, delivered, inst_gaps, misorder;
static struct hist *h_lat;
static FILE *out;

static void *consumer(void *arg)
{
	(void)arg;
	pin(o.cpu[1]);
	struct scar_rec r;
	uint64_t last_inst[256] = { 0 }, recs = 0, own_next = 0;
	const unsigned self = (unsigned)o.node;
	cons_ready = 1;
	for (;;) {
		if (!scar_rec_poll(&dev, &r)) {
			if (run_done && (own_done >= posted || now_ns() > drain_deadline)) break;
			continue;
		}
		uint64_t t = now_ns();
		recs++;
		if (r.kind == SCAR_R_HALT) {
			halts++;
			halt_reason = r.reason;
		} else {
			decisions++;
			/* the pipelined NIC interleaves its groups' decisions: instances follow per group */
			if (last_inst[r.group] && r.inst != last_inst[r.group] + 1) inst_gaps++;
			last_inst[r.group] = r.inst;
			if (r.round > 2) late++;
			uint8_t vals = r.values & ~r.hb;
			if (!vals) hb_only++;
			for (unsigned k = 0; k < dev.n; k++) {
				if (!((vals >> k) & 1)) continue;
				const volatile uint8_t *v = scar_rec_value(&dev, &r, k);
				uint64_t req = *(const volatile uint64_t *)v;
				delivered++;
				if (out) fprintf(out, "%" PRIu64 " %u %" PRIu64 "\n", r.inst, k, req);
				if (k == self) {
					/* in order with one group; with G, request i was group i mod G's */
					if (req != own_next) misorder++;
					own_next = req + 1;
					hadd(h_lat, t - t_post[req % TQ]);
					own_done++;
				}
			}
		}
		scar_wr(&dev, SCAR_REG_REC_CONSUMER, (uint32_t)dev.cpl_seq);
		scar_wr(&dev, SCAR_REG_CPL_CONSUMER, (uint32_t)dev.cpl_seq);
	}
	(void)recs;
	return NULL;
}

static void cmd_run(void)
{
	uint32_t st = scar_rd(&dev, SCAR_REG_STATUS);
	if (!(scar_rd(&dev, SCAR_REG_CONTROL) & SCAR_CTL_ENABLE) || (st & SCAR_ST_HALTED)) {
		fprintf(stderr, "not enabled, or halted (status 0x%x): configure and enable every node first\n", st);
		exit(1);
	}
	uint32_t prod0 = scar_rd(&dev, SCAR_REG_PROP_PRODUCER);
	/* records may already be there (another node's first request started the
	 * cluster): the consumer reads them from the first; proposals must be fresh */
	if (prod0 != scar_rd(&dev, SCAR_REG_PROP_CONSUMER)) {
		fprintf(stderr, "not a fresh run: configure and enable, then run\n");
		exit(1);
	}
	if (o.out && !(out = fopen(o.out, "w"))) die(o.out);
	t_post = calloc(TQ, sizeof(uint64_t));
	h_lat = hist_new();
	const uint32_t depth = 1u << dev.info.prop_depth_log2;
	pthread_t ct;
	pthread_create(&ct, NULL, consumer, NULL);
	pin(o.cpu[0]);
	while (!cons_ready) ;
	/* --start-at: every node's schedule starts at one wall-clock instant, so
	 * the consumers already run when the first request starts the cluster */
	if (o.start_at > 0) {
		struct timespec rt;
		do clock_gettime(CLOCK_REALTIME, &rt); while (rt.tv_sec + rt.tv_nsec * 1e-9 < o.start_at);
	}

	uint64_t rng = 0x9e3779b97f4a7c15ull ^ ((uint64_t)o.node << 32), k = 0, last_db = 0;
	const uint64_t t0 = now_ns() + 2000000, t_end = t0 + (uint64_t)(o.seconds * 1e9);
	double next = (double)t0;
	while ((uint64_t)next < t_end) {
		uint64_t now;
		while ((now = now_ns()) < (uint64_t)next) ;
		uint64_t lag = now - (uint64_t)next;
		if (lag > max_lag) max_lag = lag;
		if (lag > 20000) sched_late++;
		if (k - own_done >= depth) {
			rejected++;
		} else {
			uint8_t *e = scar_prop_entry(&dev, prod0 + (uint32_t)k);
			/* latency from the request's creation on the open-loop schedule
			 * (ssr-bench's t0 = due), not from when the producer got to it */
			uint64_t due = (uint64_t)next;
			uint64_t hdr[2] = { k, due };
			memcpy(e + 64, hdr, sizeof hdr);
			t_post[k % TQ] = due;
			k++;
			__atomic_store_n(&posted, k, __ATOMIC_RELEASE);
			/* ring now if on schedule, else every 8 posts (ssr-bench's DB_BATCH) */
			if (lag < 1000 || k - last_db >= 8) {
				__atomic_thread_fence(__ATOMIC_RELEASE);
				scar_wr(&dev, SCAR_REG_PROP_PRODUCER, prod0 + (uint32_t)k);
				last_db = k;
			}
		}
		if (o.poisson) {
			rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
			next += -log(((rng >> 11) + 1) * (1.0 / 9007199254740993.0)) * o.interval_ns;
		} else
			next += o.interval_ns;
	}
	scar_wr(&dev, SCAR_REG_PROP_PRODUCER, prod0 + (uint32_t)k);
	drain_deadline = now_ns() + 1000000000ull;
	run_done = 1;
	pthread_join(ct, NULL);
	if (out) fclose(out);
	double secs = o.seconds;
	printf("SUMMARY mode=run node=%d n=%u value=%u round_ns=%u engines=%u offered_per_s=%.0f posted=%" PRIu64
	       " committed=%" PRIu64 " committed_per_s=%.0f rejected=%" PRIu64 " delivered=%" PRIu64
	       " delivered_per_s=%.0f decisions=%" PRIu64 " heartbeat_only=%" PRIu64 " late=%" PRIu64
	       " inst_gaps=%" PRIu64 " misorder=%" PRIu64 " halts=%" PRIu64 " halt_reason=%" PRIu64
	       " mean_us=%.3f p50_us=%.3f p99_us=%.3f p999_us=%.3f max_us=%.3f min_us=%.3f sched_late=%" PRIu64
	       " sched_lag_max_us=%.1f\n",
	       o.node, dev.n, dev.value_bytes, scar_rd(&dev, SCAR_REG_ROUND_NS), scar_rd(&dev, SCAR_REG_ENGINES), 1e9 / o.interval_ns, k, own_done,
	       own_done / secs, rejected, delivered, delivered / secs, decisions, hb_only, late, inst_gaps, misorder,
	       halts, halt_reason, h_lat->n ? h_lat->sum / 1e3 / h_lat->n : 0, hq(h_lat, .5), hq(h_lat, .99),
	       hq(h_lat, .999), h_lat->max / 1e3, h_lat->min / 1e3, sched_late, max_lag / 1e3);
	print_counters();
	if (o.hist) hdump(h_lat, o.hist);
}

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "dev", 1, 0, 'd' }, { "node", 1, 0, 'n' }, { "count", 1, 0, 'N' }, { "value", 1, 0, 'v' },
		{ "round-ns", 1, 0, 'r' }, { "adj-ns", 1, 0, 'a' }, { "boot-ns", 1, 0, 'b' },
		{ "src-mac", 1, 0, 'm' }, { "peer-macs", 1, 0, 'M' }, { "seconds", 1, 0, 's' },
		{ "interval-ns", 1, 0, 'i' }, { "cores", 1, 0, 'c' }, { "poisson", 1, 0, 'P' }, { "out", 1, 0, 'o' }, { "start-at", 1, 0, 'S' }, { "engines", 1, 0, 'E' }, { "hist", 1, 0, 'H' }, { 0 } };
	int c;
	char *tok;
	while ((c = getopt_long(argc, argv, "", lo, NULL)) != -1) {
		switch (c) {
		case 'd': o.dev = optarg; break;
		case 'n': o.node = atoi(optarg); break;
		case 'N': o.count = atoi(optarg); break;
		case 'v': o.value = atoi(optarg); break;
		case 'r': o.round_ns = strtoul(optarg, NULL, 0); break;
		case 'a': o.adj_ns = strtoul(optarg, NULL, 0); break;
		case 'b': o.boot_ns = strtoul(optarg, NULL, 0); break;
		case 'm': o.src_mac = parse_mac(optarg); break;
		case 'M':
			for (tok = strtok(optarg, ","); tok && o.peers < 8; tok = strtok(NULL, ",")) o.peer_mac[o.peers++] = parse_mac(tok);
			break;
		case 's': o.seconds = atof(optarg); break;
		case 'i': o.interval_ns = atof(optarg); break;
		case 'c': sscanf(optarg, "%d,%d", &o.cpu[0], &o.cpu[1]); break;
		case 'P': o.poisson = atoi(optarg); break;
		case 'o': o.out = optarg; break;
		case 'S': o.start_at = atof(optarg); break;
		case 'E': o.engines = atoi(optarg); break;
		case 'H': o.hist = optarg; break;
		default: fprintf(stderr, "see the header of scar_bench.c\n"); return 2;
		}
	}
	if (optind >= argc) { fprintf(stderr, "a command: status configure enable disable run\n"); return 2; }
	const char *cmd = argv[optind];
	int ret = scar_open(&dev, o.dev);
	if (ret) { fprintf(stderr, "%s: %s\n", o.dev, strerror(-ret)); return 1; }

	/* memory on the NIC's node and resident, as ssr-bench (NUMA balancing stalls) */
	if (dev.info.numa_node >= 0) {
		unsigned long mask = 1ul << dev.info.numa_node;
		if (set_mempolicy(MPOL_BIND, &mask, 8 * sizeof mask + 1)) perror("set_mempolicy");
	}
	if (mlockall(MCL_CURRENT | MCL_FUTURE)) perror("mlockall");

	if (!strcmp(cmd, "status")) cmd_status();
	else if (!strcmp(cmd, "configure")) cmd_configure();
	else if (!strcmp(cmd, "enable")) scar_wr(&dev, SCAR_REG_CONTROL, SCAR_CTL_ENABLE);
	else if (!strcmp(cmd, "disable")) scar_wr(&dev, SCAR_REG_CONTROL, 0);
	else if (!strcmp(cmd, "run")) {
		scar_load_geometry(&dev);
		o.node = scar_rd(&dev, SCAR_REG_NODE) & 0xff;   /* our own requests are slot node of a record */
		cmd_run();
	}
	else { fprintf(stderr, "unknown command %s\n", cmd); return 2; }
	scar_close(&dev);
	return 0;
}
