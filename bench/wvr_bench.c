/* wvr-bench - configure, run and measure the Waverunner baseline (mqnic_app_wvr).
 *
 *   wvr-bench [--dev /dev/wvr0] status
 *   wvr-bench [--dev D] configure --node I --count N --leader L --op BYTES
 *             --src-mac M --peer-macs M0,M1,.. [--term T] [--last-index X --last-term Y]
 *             [--batch B --batch-timeout-ns NS]
 *   wvr-bench [--dev D] enable | disable
 *   wvr-bench [--dev D] follow --seconds S [--cores C]
 *   wvr-bench [--dev D] lead --seconds S --interval-ns I [--cores P,C] [--poisson 0|1] [--hist FILE]
 *
 * lead is the measurement, ssr-bench's own commit latency: an open-loop
 * schedule of requests (Poisson by default), each written into the proposal
 * ring as one entry (zero copy, doorbell by MMIO write, batched when behind
 * schedule). The leader's hardware puts two messages per request into its
 * log (the ENTRY, then a COMMIT when committed: paper, 4.1); a request's
 * latency is t(the COMMIT message covering it, seen by the consumer thread)
 * - t(created), its time on the open-loop schedule (ssr-bench's t0: the same
 * definition for every system of E1). Request k of the run is log index base + 1 + k, base being
 * lastLogIndex when the run starts. A full proposal ring REJECTS the request
 * and the schedule goes on (`rejected`, as in ssr-bench). Times are
 * CLOCK_MONOTONIC_RAW; both ends are on this host.
 *
 * follow is a follower's application: read the log, check every ENTRY's
 * index, ring the consumer doorbells.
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

static struct {
	const char *dev, *hist;
	int node, count, leader, op, poisson, batch;
	uint32_t term, last_term;
	uint64_t last_index, src_mac, peer_mac[8];
	int peers;
	double seconds, interval_ns, batch_timeout_ns;
	int cpu[2];
} o = { .dev = "/dev/wvr0", .node = -1, .count = 3, .leader = 0, .op = 64, .poisson = 1, .batch = 1, .term = 1,
	.seconds = 10, .interval_ns = 10000, .cpu = { -1, -1 } };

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
	wvr_wr(&dev, WVR_REG_NODE, o.node | (o.count << 8) | ((o.count / 2 + 1) << 24));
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
	wvr_wr(&dev, WVR_REG_RETX_SLOTS, WVR_RETX_BEATS / wvr_frame_beats(o.op));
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
static volatile uint64_t posted;          /* requests that entered the ring */
static volatile uint64_t fetched;         /* proposal entries the NIC has taken (ENTRY messages seen) */
static volatile int run_done, cons_ready;
static volatile uint64_t drain_deadline = UINT64_MAX;
static uint64_t base_index, rejected, committed, messages, halts, rejects, sched_late, max_lag;
static struct hist *h_lat;

static void *consumer(void *arg)
{
	(void)arg;
	pin(o.cpu[1]);
	struct wvr_msg m;
	uint64_t k = 0, done = 0, entries = 0;
	cons_ready = 1;
	for (;;) {
		unsigned n = wvr_cpl_poll(&dev);
		if (!n) {
			if (run_done && (done >= posted || now_ns() > drain_deadline)) break;
			continue;
		}
		uint64_t t = now_ns();
		for (; k < dev.msg_seq; k++) {
			wvr_msg_get(&dev, k, &m);
			messages++;
			if (m.type == WVR_T_APPEND) entries++;
			else if (m.type == WVR_T_COMMIT)
				while (done < posted && base_index + 1 + done <= m.commit) {
					hadd(h_lat, t - t_post[done % TQ]);
					done++;
				}
			else if (m.type == WVR_T_HALT) halts++;
			else if (m.type == WVR_T_REJECT) rejects++;
		}
		fetched = entries;
		wvr_wr(&dev, WVR_REG_LOG_CONSUMER, (uint32_t)dev.msg_seq);
		wvr_wr(&dev, WVR_REG_CPL_CONSUMER, (uint32_t)dev.cpl_seq);
	}
	committed = done;
	return NULL;
}

static void cmd_lead(void)
{
	uint32_t st = wvr_rd(&dev, WVR_REG_STATUS);
	if (!(st & WVR_ST_RUNNING) || !(wvr_rd(&dev, WVR_REG_CONTROL) & WVR_CTL_LEADER)) {
		fprintf(stderr, "not a running leader (status 0x%x)\n", st);
		exit(1);
	}
	t_post = calloc(TQ, sizeof(uint64_t));
	h_lat = hist_new();
	base_index = wvr_rd64(&dev, WVR_REG_LAST_INDEX);
	uint32_t prod0 = wvr_rd(&dev, WVR_REG_PROP_PRODUCER), cons0 = wvr_rd(&dev, WVR_REG_PROP_CONSUMER);
	if (prod0 != cons0 || wvr_rd(&dev, WVR_REG_LOG_PRODUCER) != 0) {
		fprintf(stderr, "not a fresh run: proposals %u / %u, log %u messages (configure, enable, then lead)\n",
			prod0, cons0, wvr_rd(&dev, WVR_REG_LOG_PRODUCER));
		exit(1);
	}
	const uint32_t depth = 1u << dev.info.prop_depth_log2;
	pthread_t ct;
	pthread_create(&ct, NULL, consumer, NULL);
	pin(o.cpu[0]);
	while (!cons_ready) ;

	uint64_t rng = 0x9e3779b97f4a7c15ull, k = 0, last_db = 0;
	const uint64_t t0 = now_ns() + 2000000, t_end = t0 + (uint64_t)(o.seconds * 1e9);
	double next = (double)t0;
	while ((uint64_t)next < t_end) {
		uint64_t now;
		while ((now = now_ns()) < (uint64_t)next) ;
		uint64_t lag = now - (uint64_t)next;
		if (lag > max_lag) max_lag = lag;
		if (lag > 20000) sched_late++;
		if (k - fetched >= depth) {
			rejected++;
		} else {
			uint8_t *e = wvr_prop_entry(&dev, prod0 + (uint32_t)k);
			/* latency from the request's creation on the open-loop schedule
			 * (ssr-bench's t0 = due), not from when the producer got to it */
			uint64_t due = (uint64_t)next;
			uint64_t hdr[2] = { k, due };
			memcpy(e + 64, hdr, sizeof hdr < (size_t)o.op ? sizeof hdr : (size_t)o.op);
			t_post[k % TQ] = due;
			k++;
			__atomic_store_n(&posted, k, __ATOMIC_RELEASE);
			/* ring now if on schedule, else every 8 posts (ssr-bench's DB_BATCH) */
			if (lag < 1000 || k - last_db >= 8) {
				__atomic_thread_fence(__ATOMIC_RELEASE);
				wvr_wr(&dev, WVR_REG_PROP_PRODUCER, prod0 + (uint32_t)k);
				last_db = k;
			}
		}
		if (o.poisson) {
			rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
			next += -log(((rng >> 11) + 1) * (1.0 / 9007199254740993.0)) * o.interval_ns;
		} else
			next += o.interval_ns;
	}
	wvr_wr(&dev, WVR_REG_PROP_PRODUCER, prod0 + (uint32_t)k);
	drain_deadline = now_ns() + 1000000000ull;
	run_done = 1;
	pthread_join(ct, NULL);
	double secs = o.seconds;
	printf("SUMMARY mode=lead op=%d batch=%d offered_per_s=%.0f posted=%" PRIu64 " committed=%" PRIu64
	       " committed_per_s=%.0f rejected=%" PRIu64 " messages=%" PRIu64 " halts=%" PRIu64 " rejects=%" PRIu64
	       " mean_us=%.3f p50_us=%.3f p99_us=%.3f p999_us=%.3f max_us=%.3f min_us=%.3f sched_late=%" PRIu64 " sched_lag_max_us=%.1f\n",
	       o.op, (int)wvr_rd(&dev, WVR_REG_BATCH), 1e9 / o.interval_ns, k, committed, committed / secs, rejected, messages, halts, rejects,
	       h_lat->n ? h_lat->sum / 1e3 / h_lat->n : 0, hq(h_lat, .5), hq(h_lat, .99), hq(h_lat, .999), h_lat->max / 1e3, h_lat->min / 1e3,
	       sched_late, max_lag / 1e3);
	print_counters();
	if (o.hist) hdump(h_lat, o.hist);
}

/* ---------------------------------------------------------------- a follower's application */
static void cmd_follow(void)
{
	struct wvr_msg m;
	uint64_t k = 0, entries = 0, bad = 0, last = wvr_rd64(&dev, WVR_REG_LAST_INDEX), commit = 0;
	const uint64_t t_end = now_ns() + (uint64_t)(o.seconds * 1e9);
	pin(o.cpu[0]);
	while (now_ns() < t_end) {
		if (!wvr_cpl_poll(&dev)) continue;
		for (; k < dev.msg_seq; k++) {
			wvr_msg_get(&dev, k, &m);
			if (m.type != WVR_T_APPEND) continue;
			if (m.index != last) bad++;               /* an entry follows the one before it */
			last = m.index + 1;
			commit = m.commit;
			entries++;
		}
		wvr_wr(&dev, WVR_REG_LOG_CONSUMER, (uint32_t)dev.msg_seq);
		wvr_wr(&dev, WVR_REG_CPL_CONSUMER, (uint32_t)dev.cpl_seq);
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
		{ "batch-timeout-ns", 1, 0, 'T' }, { "seconds", 1, 0, 's' }, { "interval-ns", 1, 0, 'i' },
		{ "cores", 1, 0, 'c' }, { "poisson", 1, 0, 'P' }, { "hist", 1, 0, 'H' }, { 0 } };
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
		case 'i': o.interval_ns = atof(optarg); break;
		case 'c': sscanf(optarg, "%d,%d", &o.cpu[0], &o.cpu[1]); break;
		case 'P': o.poisson = atoi(optarg); break;
		case 'H': o.hist = optarg; break;
		default: fprintf(stderr, "see the header of wvr_bench.c\n"); return 2;
		}
	}
	if (optind >= argc) { fprintf(stderr, "a command: status configure enable disable follow lead\n"); return 2; }
	const char *cmd = argv[optind];
	int ret = wvr_open(&dev, o.dev);
	if (ret) { fprintf(stderr, "%s: %s\n", o.dev, strerror(-ret)); return 1; }

	/* memory on the NIC's node and resident, as ssr-bench (NUMA balancing stalls) */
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
