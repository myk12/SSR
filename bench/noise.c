/*
 * noise.c - synsus-noise: controlled host interference for the noise experiment (2026-10-20). One thread per core
 * named in --cpus, each pinned there, for --seconds, then a NOISE summary line per thread and one in all.
 *
 *   synsus-noise --mode cpu --cpus LIST --burst-us B --rate HZ [--poisson] [--burst-exp] [--policy fifo|other]
 *             [--prio P] [--seconds S] [--delay D] [--seed N] [--pidfile F]
 *   synsus-noise --mode mem --cpus LIST [--op copy|read|write] [--gbps G] [--buf-mib M] [--on-ms A --off-ms B]
 *             [--seconds S] [--delay D] [--pidfile F]
 *
 * cpu: a stall of B us on the core, HZ times a second (periodic, or Poisson with --poisson; B fixed, or exponential
 * with mean B with --burst-exp). With --policy fifo (the default, needs root) the thread spins at SCHED_FIFO
 * priority P, so a CFS thread pinned to that core (every bench thread) does not run at all for those B us: the stall
 * an interrupt handler, a kworker or a softirq run causes, at a length and rate we choose. With --policy other the
 * thread competes as a normal CFS thread (nice 0), which shares the core rather than stealing a known interval; on
 * an SMT sibling of a bench core either policy slows that core (shared pipeline and L1/L2) instead of stopping it.
 * The threads draw their own gaps (seed + thread index), so stalls of different cores are independent.
 *
 * mem: streams memory on each core of LIST through a private buffer of M MiB (first touched after pinning, so it
 * sits on that core's NUMA node), 1 MiB at a time: copy (memcpy from one half to the other: bytes read + written),
 * read (a sum over the words) or write (memset). --gbps G paces each thread to G GB/s of traffic (0 = as fast as
 * it goes); --on-ms / --off-ms gate it into bursts. What it competes for is the memory controller and the LLC that
 * the NIC's DMA writes and the bench's page reads use.
 *
 * --delay D: the threads wait D seconds (pinned, asleep) before the noise starts, so it begins with a system's
 * load rather than during its start-up (a Waverunner election, a bench's set-up); --seconds counts from then.
 * Exits by itself after --seconds (default 60) or at SIGTERM / SIGINT; prints what it actually did (bursts, the
 * busy fraction, wake-up lateness; bytes and GB/s), so a run records the interference it got, not only what was
 * asked. Clock: CLOCK_MONOTONIC (the schedule is relative; the driver aligns it with the bench by starting both).
 */
#define _GNU_SOURCE
#include <errno.h>
#include <getopt.h>
#include <inttypes.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

static struct {
	int mode_mem, poisson, burst_exp, fifo, prio, op, nc;
	int cpus[256];
	double burst_us, rate, gbps, seconds, on_ms, off_ms, delay;
	size_t buf_mib;
	uint64_t seed;
	const char *pidfile;
} o = { .fifo = 1, .prio = 50, .burst_us = 50, .rate = 100, .seconds = 60, .buf_mib = 256, .seed = 1 };
enum { OP_COPY, OP_READ, OP_WRITE };

static volatile int stop;
static uint64_t t_go;                                   /* when the noise starts: now + --delay */
static void on_sig(int s) { (void)s; stop = 1; }

static inline uint64_t now_ns(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

static void sleep_until(uint64_t t)
{
	struct timespec ts = { (time_t)(t / 1000000000ull), (long)(t % 1000000000ull) };
	while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &ts, NULL) == EINTR && !stop)
		;
}

/* xorshift64*: each thread's own stream, reproducible from --seed */
static inline double urand(uint64_t *s)
{
	*s ^= *s >> 12; *s ^= *s << 25; *s ^= *s >> 27;
	return ((*s * 2685821657736338717ull) >> 11) * (1.0 / 9007199254740992.0);
}

struct th {
	pthread_t t;
	int idx, cpu;
	uint64_t bursts, busy_ns, late_max_ns, late_sum_ns, bytes, t0, t1;
	double sum;
};

static void pin(struct th *w)
{
	cpu_set_t c;
	CPU_ZERO(&c);
	CPU_SET(w->cpu, &c);
	if (pthread_setaffinity_np(pthread_self(), sizeof c, &c))
		fprintf(stderr, "synsus-noise: cannot pin to cpu %d\n", w->cpu), exit(1);
}

static void *cpu_thread(void *arg)
{
	struct th *w = arg;
	pin(w);
	if (o.fifo) {
		struct sched_param p = { .sched_priority = o.prio };
		if (pthread_setschedparam(pthread_self(), SCHED_FIFO, &p))
			fprintf(stderr, "synsus-noise: SCHED_FIFO refused (root?)\n"), exit(1);
	}
	sleep_until(t_go);
	uint64_t seed = o.seed * 0x9E3779B97F4A7C15ull + (uint64_t)w->idx + 1;
	double gap_ns = 1e9 / o.rate, b_ns = o.burst_us * 1e3;
	uint64_t t = w->t0 = now_ns(), end = t + (uint64_t)(o.seconds * 1e9);
	t += (uint64_t)((o.poisson ? -log(1 - urand(&seed)) : urand(&seed)) * gap_ns);   /* phases differ per thread */
	while (!stop && t < end) {
		sleep_until(t);
		uint64_t s = now_ns(), late = s > t ? s - t : 0;
		w->late_sum_ns += late;
		if (late > w->late_max_ns) w->late_max_ns = late;
		uint64_t len = (uint64_t)(o.burst_exp ? -log(1 - urand(&seed)) * b_ns : b_ns);
		while (now_ns() - s < len)
			;
		w->busy_ns += now_ns() - s;
		w->bursts++;
		t += (uint64_t)(o.poisson ? -log(1 - urand(&seed)) * gap_ns : gap_ns);
		uint64_t n = now_ns();
		if (t < n) t = n;                               /* a burst longer than the gap: the next starts at once */
	}
	w->t1 = now_ns();
	return NULL;
}

static void *mem_thread(void *arg)
{
	struct th *w = arg;
	pin(w);
	size_t sz = o.buf_mib << 20, chunk = 1 << 20;
	char *buf = aligned_alloc(4096, sz);
	if (!buf) fprintf(stderr, "synsus-noise: no memory\n"), exit(1);
	memset(buf, 1, sz);                                     /* first touch on this core's node */
	sleep_until(t_go);
	size_t half = sz / 2, off = 0;
	double rate = o.gbps * 1e9;                             /* bytes/s, 0 = unpaced */
	uint64_t t = w->t0 = now_ns(), end = t + (uint64_t)(o.seconds * 1e9);
	uint64_t period = (uint64_t)((o.on_ms + o.off_ms) * 1e6), on = (uint64_t)(o.on_ms * 1e6);
	uint64_t paced = 0, pace_t0 = t;
	double acc = 0;
	while (!stop) {
		uint64_t n = now_ns();
		if (n >= end) break;
		if (period && (n - w->t0) % period >= on) {         /* the off part of a burst period */
			sleep_until(w->t0 + ((n - w->t0) / period + 1) * period);
			paced = 0; pace_t0 = now_ns();
			continue;
		}
		switch (o.op) {
		case OP_COPY:
			memcpy(buf + half + off, buf + off, chunk);
			w->bytes += 2 * chunk; paced += 2 * chunk;
			break;
		case OP_READ: {
			const uint64_t *p = (const uint64_t *)(buf + off);
			uint64_t s0 = 0, s1 = 0, s2 = 0, s3 = 0;
			for (size_t i = 0; i < chunk / 8; i += 4)
				s0 += p[i], s1 += p[i + 1], s2 += p[i + 2], s3 += p[i + 3];
			acc += (double)(s0 + s1 + s2 + s3);
			w->bytes += chunk; paced += chunk;
			break;
		}
		default:
			memset(buf + off, (int)off, chunk);
			w->bytes += chunk; paced += chunk;
		}
		off = (off + chunk) % (o.op == OP_COPY ? half : sz);
		if (rate > 0) {
			uint64_t due = pace_t0 + (uint64_t)(paced / rate * 1e9);
			if (due > now_ns()) sleep_until(due);
		}
	}
	w->sum = acc;
	w->t1 = now_ns();
	free(buf);
	return NULL;
}

static int parse_cpus(const char *s)
{
	char *d = strdup(s), *save, *tok;
	for (tok = strtok_r(d, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
		int a, b;
		if (sscanf(tok, "%d-%d", &a, &b) != 2) b = a = atoi(tok);
		for (int c = a; c <= b && o.nc < 256; c++) o.cpus[o.nc++] = c;
	}
	free(d);
	return o.nc;
}

int main(int argc, char **argv)
{
	static struct option lo[] = {
		{"mode", 1, 0, 'm'}, {"cpus", 1, 0, 'c'}, {"burst-us", 1, 0, 'b'}, {"rate", 1, 0, 'r'},
		{"poisson", 0, 0, 'P'}, {"burst-exp", 0, 0, 'E'}, {"policy", 1, 0, 'p'}, {"prio", 1, 0, 'q'},
		{"op", 1, 0, 'o'}, {"gbps", 1, 0, 'g'}, {"buf-mib", 1, 0, 'M'}, {"on-ms", 1, 0, 'n'},
		{"off-ms", 1, 0, 'f'}, {"seconds", 1, 0, 's'}, {"delay", 1, 0, 'D'}, {"seed", 1, 0, 'S'}, {"pidfile", 1, 0, 'F'}, {0, 0, 0, 0}};
	int ch;
	while ((ch = getopt_long(argc, argv, "", lo, NULL)) != -1)
		switch (ch) {
		case 'm': o.mode_mem = !strcmp(optarg, "mem"); if (!o.mode_mem && strcmp(optarg, "cpu")) goto usage; break;
		case 'c': parse_cpus(optarg); break;
		case 'b': o.burst_us = atof(optarg); break;
		case 'r': o.rate = atof(optarg); break;
		case 'P': o.poisson = 1; break;
		case 'E': o.burst_exp = 1; break;
		case 'p': o.fifo = !strcmp(optarg, "fifo"); break;
		case 'q': o.prio = atoi(optarg); break;
		case 'o': o.op = !strcmp(optarg, "read") ? OP_READ : !strcmp(optarg, "write") ? OP_WRITE : OP_COPY; break;
		case 'g': o.gbps = atof(optarg); break;
		case 'M': o.buf_mib = (size_t)atol(optarg); break;
		case 'n': o.on_ms = atof(optarg); break;
		case 'f': o.off_ms = atof(optarg); break;
		case 's': o.seconds = atof(optarg); break;
		case 'D': o.delay = atof(optarg); break;
		case 'S': o.seed = strtoull(optarg, NULL, 0); break;
		case 'F': o.pidfile = optarg; break;
		default: goto usage;
		}
	if (!o.nc || o.rate <= 0 || (o.on_ms > 0) != (o.off_ms > 0)) goto usage;
	if (o.pidfile) {
		FILE *f = fopen(o.pidfile, "w");
		if (f) fprintf(f, "%d\n", getpid()), fclose(f);
	}
	signal(SIGTERM, on_sig);
	signal(SIGINT, on_sig);
	mlockall(MCL_CURRENT | MCL_FUTURE);
	t_go = now_ns() + (uint64_t)(o.delay * 1e9);
	struct th *w = calloc((size_t)o.nc, sizeof *w);
	for (int i = 0; i < o.nc; i++) {
		w[i].idx = i; w[i].cpu = o.cpus[i];
		pthread_create(&w[i].t, NULL, o.mode_mem ? mem_thread : cpu_thread, &w[i]);
	}
	uint64_t tot_b = 0, tot_bursts = 0, tot_busy = 0;
	double span_max = 0;
	for (int i = 0; i < o.nc; i++) {
		pthread_join(w[i].t, NULL);
		double span = (double)(w[i].t1 - w[i].t0) / 1e9;
		if (span > span_max) span_max = span;
		if (o.mode_mem)
			printf("NOISE mode=mem cpu=%d op=%s bytes=%" PRIu64 " seconds=%.3f gbps=%.2f\n", w[i].cpu,
			       o.op == OP_COPY ? "copy" : o.op == OP_READ ? "read" : "write", w[i].bytes, span,
			       w[i].bytes / span / 1e9);
		else
			printf("NOISE mode=cpu cpu=%d bursts=%" PRIu64 " busy_frac=%.5f rate_hz=%.1f burst_mean_us=%.2f"
			       " late_mean_us=%.2f late_max_us=%.2f seconds=%.3f\n", w[i].cpu, w[i].bursts,
			       w[i].busy_ns / 1e9 / span, w[i].bursts / span,
			       w[i].bursts ? w[i].busy_ns / 1e3 / w[i].bursts : 0.0,
			       w[i].bursts ? w[i].late_sum_ns / 1e3 / w[i].bursts : 0.0, w[i].late_max_ns / 1e3, span);
		tot_b += w[i].bytes; tot_bursts += w[i].bursts; tot_busy += w[i].busy_ns;
	}
	if (o.mode_mem)
		printf("NOISE total mode=mem threads=%d op=%s target_gbps=%.2f gbps=%.2f on_ms=%g off_ms=%g seconds=%.3f\n",
		       o.nc, o.op == OP_COPY ? "copy" : o.op == OP_READ ? "read" : "write", o.gbps * o.nc,
		       tot_b / span_max / 1e9, o.on_ms, o.off_ms, span_max);
	else
		printf("NOISE total mode=cpu threads=%d policy=%s burst_us=%g%s rate_hz=%g%s bursts=%" PRIu64
		       " busy_frac=%.5f seconds=%.3f seed=%" PRIu64 "\n", o.nc, o.fifo ? "fifo" : "other", o.burst_us,
		       o.burst_exp ? "(exp)" : "", o.rate, o.poisson ? "(poisson)" : "", tot_bursts,
		       tot_busy / 1e9 / span_max / o.nc, span_max, o.seed);
	if (o.pidfile) unlink(o.pidfile);
	return 0;
usage:
	fprintf(stderr, "usage: synsus-noise --mode cpu|mem --cpus LIST [cpu: --burst-us B --rate HZ [--poisson] [--burst-exp]"
		" [--policy fifo|other] [--prio P]] [mem: --op copy|read|write --gbps G --buf-mib M [--on-ms A --off-ms B]]"
		" [--seconds S] [--delay D] [--seed N] [--pidfile F]\n");
	return 2;
}
