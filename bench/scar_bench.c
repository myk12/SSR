/* scar-bench - configure, run and measure the scarHW baseline (mqnic_app_scar).
 *
 *   scar-bench [--dev /dev/scar0] status
 *   scar-bench [--dev D] configure --node I --count N --value BYTES --round-ns R
 *              [--adj-ns A] [--boot-ns B] [--engines G] --src-mac M --peer-macs M0,M1,..
 *              (G replication units, scarHW pipelined, Fig. 2b; 1 = vanilla)
 *   scar-bench [--dev D] enable | disable
 *   scar-bench [--dev D] run --seconds S --interval-ns I [--cores P,C] [--poisson 0|1] [--out FILE]
 *              [--start-at UNIX_SECONDS] [--hist FILE] [--rejoin [--rejoin-backoff-us U]]
 *              [--xfer-peers IP0,IP1,.. [--xfer-netns NS] [--xfer-port P] [--keep-log2 K]]
 *
 * run is the measurement, on every node at once (every replica proposes:
 * scarHW's load distribution, 3.2): an open-loop schedule of requests
 * (Poisson by default), each written into the proposal ring as one entry
 * (zero copy, doorbell by MMIO write, batched when behind schedule), as in
 * synsus-bench and wvr-bench. The value's first 16 bytes are {request number,
 * t(posted)}. A request's latency is t(the decision record holding it, seen
 * by the consumer thread) - t(created), its time on the open-loop schedule
 * (synsus-bench's t0: the same definition for every system of E1); both ends on this host,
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
 * --rejoin (ours, 2026-11-05; the paper's 4.3 allows it and specifies nothing):
 * a HALT record starts the recovery here, the host's part of the engine's JOIN.
 * The producer pauses; the NIC is disabled, the proposal ring flushed (this
 * node's undecided requests are dropped: own_lost, unless state transfer finds
 * one decided by the others), both record rings go back to the start, and the
 * NIC is enabled with CONTROL.join. A HALT while joining (the cause, a burst
 * say, has not passed) repeats it, after --rejoin-backoff-us. The outage ends at
 * the first decision after the join: one OUTAGE line each (halt seen -> that
 * decision, tries, instances missed). The instances missed come from a peer
 * (state transfer, --xfer-peers): every bench keeps its last 2^--keep-log2
 * decisions by instance and serves a range of them over TCP (--xfer-port, in
 * --xfer-netns: the control port p2, as synsusd's FetchRounds); the joiner asks
 * the peers in turn, applies what they send (own requests decided there count
 * as committed, own_xfer, with their latency, h_xfer) and prints an XFER line.
 *
 * eng_* in SUMMARY: the paper's own latency, decide_ts - prop_ts of an instance
 * with an own value (engine to engine, no host), next to its 5.4 us.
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
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>

#include "scar_dev.h"

static struct {
	const char *dev, *out, *hist;
	int node, count, value, poisson, engines;
	uint32_t round_ns, adj_ns, boot_ns;
	uint64_t src_mac, peer_mac[8];
	int peers;
	double seconds, interval_ns, start_at;
	int cpu[2];
	int rejoin, keep_log2, xfer_port, nxfer;
	double rejoin_backoff_us;
	const char *xfer_netns;
	uint32_t xfer_ip[8];
} o = { .keep_log2 = 16, .xfer_port = 6061, .dev = "/dev/scar0", .node = -1, .count = 3, .value = 64, .poisson = 1, .round_ns = 4000, .engines = 1,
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
static uint64_t t_start;
static volatile uint64_t posted;          /* requests that entered the ring */
static volatile uint64_t own_done;        /* own requests decided */
static volatile int run_done, cons_ready;
static volatile uint64_t drain_deadline = UINT64_MAX;
static uint64_t rejected, sched_late, max_lag, decisions, hb_only, late, halts, halt_reason, delivered, inst_gaps, misorder;
static struct hist *h_lat, *h_eng, *h_out, *h_xfer;
static FILE *out;

/* ---------------------------------------------------------------- rejoin (--rejoin) */
static volatile int recovering, prod_paused;
static volatile uint64_t freed_extra;     /* own requests a flush dropped: the ring has room for them again */
static uint64_t rejoins, outages, own_xfer, xfer_vals, xfer_insts, xfer_missing, rec_rejected;

/* the retained decisions, by instance (state transfer): a slot's inst is written last, and set to ~0 first */
struct keep { volatile uint64_t inst; uint8_t values, hb; };
static struct keep *keep_hdr;
static uint8_t *keep_val;
static size_t keep_vbytes;               /* n x value bytes */

static void keep_put(const struct scar_rec *r)
{
	struct keep *k = &keep_hdr[r->inst & ((1ull << o.keep_log2) - 1)];
	__atomic_store_n(&k->inst, ~0ull, __ATOMIC_RELEASE);
	uint8_t *v = keep_val + (r->inst & ((1ull << o.keep_log2) - 1)) * keep_vbytes;
	for (unsigned j = 0; j < dev.n; j++)
		if (((r->values & ~r->hb) >> j) & 1)
			memcpy(v + (size_t)j * dev.value_bytes, (const void *)scar_rec_value(&dev, r, j), dev.value_bytes);
	k->values = r->values;
	k->hb = r->hb;
	__atomic_store_n(&k->inst, r->inst, __ATOMIC_RELEASE);
}

static void enter_netns(void)
{
	char p[256];
	if (!o.xfer_netns) return;
	snprintf(p, sizeof p, "/var/run/netns/%s", o.xfer_netns);
	int fd = open(p, O_RDONLY);
	if (fd < 0 || setns(fd, CLONE_NEWNET)) { perror(p); exit(1); }
	close(fd);
}

static int io_all(int fd, void *b, size_t n, int wr)
{
	for (size_t d = 0; d < n; ) {
		ssize_t k = wr ? send(fd, (char *)b + d, n - d, MSG_NOSIGNAL) : recv(fd, (char *)b + d, n - d, 0);
		if (k <= 0) return -1;
		d += (size_t)k;
	}
	return 0;
}

/* a request {first, last}; per instance a header {inst, values, hb, have} and, if have, the values
 * that are not heartbeats in ascending proposer order */
struct xhdr { uint64_t inst; uint8_t values, hb, have, pad[5]; };

static void *xfer_server(void *arg)
{
	(void)arg;
	enter_netns();
	int ls = socket(AF_INET, SOCK_STREAM, 0), one = 1;
	setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(o.xfer_port), .sin_addr.s_addr = o.xfer_ip[o.node] };
	if (bind(ls, (struct sockaddr *)&a, sizeof a) || listen(ls, 8)) { perror("xfer listen"); return NULL; }
	uint8_t *buf = malloc(keep_vbytes);
	for (;;) {
		int fd = accept(ls, NULL, NULL);
		if (fd < 0) continue;
		setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
		uint64_t q[2];
		if (!io_all(fd, q, sizeof q, 0))
			for (uint64_t i = q[0]; i <= q[1]; i++) {
				const struct keep *k = &keep_hdr[i & ((1ull << o.keep_log2) - 1)];
				struct xhdr h = { .inst = i };
				uint64_t a1 = __atomic_load_n(&k->inst, __ATOMIC_ACQUIRE);
				h.values = k->values; h.hb = k->hb;
				memcpy(buf, keep_val + (i & ((1ull << o.keep_log2) - 1)) * keep_vbytes, keep_vbytes);
				h.have = a1 == i && __atomic_load_n(&k->inst, __ATOMIC_ACQUIRE) == i;
				if (io_all(fd, &h, sizeof h, 1)) break;
				if (h.have)
					for (unsigned j = 0; j < dev.n; j++)
						if (((h.values & ~h.hb) >> j) & 1 && io_all(fd, buf + (size_t)j * dev.value_bytes, dev.value_bytes, 1))
							goto done;
			}
done:
		close(fd);
	}
	return NULL;
}

/* the joiner's side: one range at a time, from the first peer that has it all */
static volatile uint64_t xfer_first, xfer_last, xfer_want;
static uint64_t *t_post;
static void *xfer_client(void *arg)
{
	(void)arg;
	enter_netns();
	uint8_t *v = malloc(dev.value_bytes);
	for (;;) {
		while (!__atomic_load_n(&xfer_want, __ATOMIC_ACQUIRE)) usleep(50);
		uint64_t first = xfer_first, last = xfer_last, t0 = now_ns(), got = 0, miss = 0;
		for (int p = 0; p < o.nxfer && first <= last; p++) {
			if (p == o.node) continue;
			int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1;
			struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(o.xfer_port), .sin_addr.s_addr = o.xfer_ip[p] };
			setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
			uint64_t q[2] = { first, last };
			if (connect(fd, (struct sockaddr *)&a, sizeof a) || io_all(fd, q, sizeof q, 1)) { close(fd); continue; }
			uint64_t next = first;
			for (; next <= last; next++) {
				struct xhdr h;
				if (io_all(fd, &h, sizeof h, 0) || !h.have) break;
				for (unsigned j = 0; j < dev.n; j++) {
					if (!(((h.values & ~h.hb) >> j) & 1)) continue;
					if (io_all(fd, v, dev.value_bytes, 0)) goto lost;
					xfer_vals++;
					if (out) fprintf(out, "%" PRIu64 " %u %" PRIu64 "\n", h.inst, j, *(uint64_t *)v);
					if (j == (unsigned)o.node) {          /* an own request the others decided while we were out */
						uint64_t req = *(uint64_t *)v;
						hadd(h_xfer, now_ns() - t_post[req % TQ]);
						own_xfer++;
					}
				}
				got++;
			}
lost:
			close(fd);
			first = next;                               /* the rest from the next peer */
		}
		miss = first <= last ? last - first + 1 : 0;
		xfer_insts += got;
		xfer_missing += miss;
		printf("XFER range=%" PRIu64 "..%" PRIu64 " got=%" PRIu64 " missing=%" PRIu64 " us=%.1f\n",
		       xfer_first, last, got, miss, (now_ns() - t0) / 1e3);
		fflush(stdout);
		__atomic_store_n(&xfer_want, 0, __ATOMIC_RELEASE);
	}
	return NULL;
}

/* the host's part of a rejoin: the consumer's thread, the producer paused */
static void recover(int retry)
{
	prod_paused = 0;                        /* the producer acknowledges this request, not an old one */
	__atomic_store_n(&recovering, 1, __ATOMIC_SEQ_CST);
	for (uint64_t t = now_ns(); !prod_paused && now_ns() - t < 1000000; ) ;
	if (retry && o.rejoin_backoff_us > 0)
		for (uint64_t t = now_ns(); now_ns() - t < (uint64_t)(o.rejoin_backoff_us * 1e3); ) ;
	scar_wr(&dev, SCAR_REG_CONTROL, 0);
	scar_wr(&dev, SCAR_REG_CONTROL, SCAR_CTL_PROP_FLUSH);
	for (uint64_t t = now_ns(); (scar_rd(&dev, SCAR_REG_STATUS) & SCAR_ST_PROP_PENDING) && now_ns() - t < 10000000; ) ;
	memset((void *)dev.cpl, 0, dev.info.cpl_ring_bytes);
	memset((void *)dev.rec, 0, dev.info.rec_ring_bytes);
	dev.cpl_seq = 0;
	scar_wr(&dev, SCAR_REG_REC_CONSUMER, 0);
	scar_wr(&dev, SCAR_REG_CPL_CONSUMER, 0);
	__atomic_store_n(&freed_extra, posted - own_done, __ATOMIC_RELEASE);   /* the flush emptied the ring */
	scar_wr(&dev, SCAR_REG_CONTROL, SCAR_CTL_ENABLE | SCAR_CTL_JOIN);
	rejoins++;
	__atomic_store_n(&recovering, 0, __ATOMIC_SEQ_CST);
}

static void *consumer(void *arg)
{
	(void)arg;
	pin(o.cpu[1]);
	struct scar_rec r;
	uint64_t last_inst[256] = { 0 }, recs = 0, own_next = 0;
	uint64_t t_halt = 0, out_tries = 0, before = 0;
	int out_on = 0;
	const unsigned self = (unsigned)o.node;
	cons_ready = 1;
	for (;;) {
		if (!scar_rec_poll(&dev, &r)) {
			if (run_done && (own_done + freed_extra >= posted || now_ns() > drain_deadline)) break;
			continue;
		}
		uint64_t t = now_ns();
		recs++;
		if (r.kind == SCAR_R_HALT) {
			halts++;
			halt_reason = r.reason;
			if (o.rejoin && !run_done) {
				if (!out_on) { out_on = 1; t_halt = t; out_tries = 0; before = last_inst[0]; }
				out_tries++;
				recover(out_tries > 1);
				memset(last_inst, 0, sizeof last_inst);
				own_next = posted;
				continue;                       /* the rings start again: no doorbell for this record */
			}
		} else {
			if (out_on) {                       /* the first decision after a join: the outage is over */
				out_on = 0;
				outages++;
				hadd(h_out, t - t_halt);
				printf("OUTAGE at_s=%.6f us=%.1f tries=%" PRIu64 " back_inst=%" PRIu64 " missed=%" PRIu64 "\n",
				       (t_halt - t_start) / 1e9, (t - t_halt) / 1e3, out_tries, r.inst,
				       before && r.inst > before + 1 ? r.inst - before - 1 : 0);
				fflush(stdout);
				if (o.nxfer && before && r.inst > before + 1 && !__atomic_load_n(&xfer_want, __ATOMIC_ACQUIRE)) {
					xfer_first = before + 1;
					xfer_last = r.inst - 1;
					__atomic_store_n(&xfer_want, 1, __ATOMIC_RELEASE);
				}
			}
			if (keep_hdr) keep_put(&r);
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
					hadd(h_eng, (r.decide_ns - r.prop_ns + 1000000000u) % 1000000000u);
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
	h_eng = hist_new();
	h_out = hist_new();
	h_xfer = hist_new();
	if (o.nxfer) {
		if (o.nxfer != (int)dev.n) { fprintf(stderr, "--xfer-peers needs %u addresses\n", dev.n); exit(2); }
		keep_vbytes = (size_t)dev.n * dev.value_bytes;
		keep_hdr = calloc(1ull << o.keep_log2, sizeof *keep_hdr);
		keep_val = mmap(NULL, (1ull << o.keep_log2) * keep_vbytes, PROT_READ | PROT_WRITE,
				MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
		if (!keep_hdr || keep_val == MAP_FAILED) die("keep");
		for (size_t i = 0; i < (1ull << o.keep_log2); i++) keep_hdr[i].inst = ~0ull;
		pthread_t xs, xc;
		pthread_create(&xs, NULL, xfer_server, NULL);
		pthread_create(&xc, NULL, xfer_client, NULL);
	}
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
	t_start = t0;
	double next = (double)t0;
	while ((uint64_t)next < t_end) {
		uint64_t now;
		while ((now = now_ns()) < (uint64_t)next)
			if (recovering) prod_paused = 1;     /* the consumer is resetting the rings (--rejoin) */
		uint64_t lag = now - (uint64_t)next;
		if (lag > max_lag) max_lag = lag;
		if (lag > 20000) sched_late++;
		if (recovering) {
			prod_paused = 1;
			rejected++;
			rec_rejected++;
		} else if (k - own_done - __atomic_load_n(&freed_extra, __ATOMIC_ACQUIRE) >= depth) {
			rejected++;
		} else {
			uint8_t *e = scar_prop_entry(&dev, prod0 + (uint32_t)k);
			/* latency from the request's creation on the open-loop schedule
			 * (synsus-bench's t0 = due), not from when the producer got to it */
			uint64_t due = (uint64_t)next;
			uint64_t hdr[2] = { k, due };
			memcpy(e + 64, hdr, sizeof hdr);
			t_post[k % TQ] = due;
			k++;
			__atomic_store_n(&posted, k, __ATOMIC_RELEASE);
			/* ring now if on schedule, else every 8 posts (synsus-bench's DB_BATCH) */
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
	       " sched_lag_max_us=%.1f eng_mean_us=%.3f eng_p50_us=%.3f eng_p99_us=%.3f eng_max_us=%.3f"
	       " rejoins=%" PRIu64 " outages=%" PRIu64 " out_p50_us=%.1f out_p99_us=%.1f out_max_us=%.1f out_sum_ms=%.3f"
	       " own_lost=%" PRIu64 " own_xfer=%" PRIu64 " xfer_insts=%" PRIu64 " xfer_vals=%" PRIu64 " xfer_missing=%" PRIu64
	       " rec_rejected=%" PRIu64 "\n",
	       o.node, dev.n, dev.value_bytes, scar_rd(&dev, SCAR_REG_ROUND_NS), scar_rd(&dev, SCAR_REG_ENGINES), 1e9 / o.interval_ns, k, own_done,
	       own_done / secs, rejected, delivered, delivered / secs, decisions, hb_only, late, inst_gaps, misorder,
	       halts, halt_reason, h_lat->n ? h_lat->sum / 1e3 / h_lat->n : 0, hq(h_lat, .5), hq(h_lat, .99),
	       hq(h_lat, .999), h_lat->max / 1e3, h_lat->min / 1e3, sched_late, max_lag / 1e3,
	       h_eng->n ? h_eng->sum / 1e3 / h_eng->n : 0, hq(h_eng, .5), hq(h_eng, .99), h_eng->max / 1e3,
	       rejoins, outages, hq(h_out, .5), hq(h_out, .99), h_out->max / 1e3, h_out->sum / 1e6,
	       freed_extra - own_xfer, own_xfer, xfer_insts, xfer_vals, xfer_missing, rec_rejected);
	print_counters();
	if (o.hist) hdump(h_lat, o.hist);
}

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "dev", 1, 0, 'd' }, { "node", 1, 0, 'n' }, { "count", 1, 0, 'N' }, { "value", 1, 0, 'v' },
		{ "round-ns", 1, 0, 'r' }, { "adj-ns", 1, 0, 'a' }, { "boot-ns", 1, 0, 'b' },
		{ "src-mac", 1, 0, 'm' }, { "peer-macs", 1, 0, 'M' }, { "seconds", 1, 0, 's' },
		{ "interval-ns", 1, 0, 'i' }, { "cores", 1, 0, 'c' }, { "poisson", 1, 0, 'P' }, { "out", 1, 0, 'o' }, { "start-at", 1, 0, 'S' }, { "engines", 1, 0, 'E' }, { "hist", 1, 0, 'H' },
		{ "rejoin", 0, 0, 1000 }, { "rejoin-backoff-us", 1, 0, 1001 }, { "keep-log2", 1, 0, 1002 },
		{ "xfer-port", 1, 0, 1003 }, { "xfer-peers", 1, 0, 1004 }, { "xfer-netns", 1, 0, 1005 }, { 0 } };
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
		case 1000: o.rejoin = 1; break;
		case 1001: o.rejoin_backoff_us = atof(optarg); break;
		case 1002: o.keep_log2 = atoi(optarg); break;
		case 1003: o.xfer_port = atoi(optarg); break;
		case 1004:
			for (tok = strtok(optarg, ","); tok && o.nxfer < 8; tok = strtok(NULL, ",")) o.xfer_ip[o.nxfer++] = inet_addr(tok);
			break;
		case 1005: o.xfer_netns = optarg; break;
		default: fprintf(stderr, "see the header of scar_bench.c\n"); return 2;
		}
	}
	if (optind >= argc) { fprintf(stderr, "a command: status configure enable disable run\n"); return 2; }
	const char *cmd = argv[optind];
	int ret = scar_open(&dev, o.dev);
	if (ret) { fprintf(stderr, "%s: %s\n", o.dev, strerror(-ret)); return 1; }

	/* memory on the NIC's node and resident, as synsus-bench (NUMA balancing stalls) */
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
