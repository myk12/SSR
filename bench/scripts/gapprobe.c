/* gapprobe.c - how often a pinned, spinning thread loses its core, and for how long.
 *
 *   gcc -O2 -o gapprobe gapprobe.c; sudo ./gapprobe CORE SECONDS [MIN_GAP_NS]
 *
 * Spins on CORE reading CLOCK_MONOTONIC_RAW and counts every gap between two reads
 * longer than MIN_GAP_NS (default 2000): an interrupt, a kernel thread, an SMI. Run
 * it as root (a user's ssh session can sit in a cgroup with a CPU quota: 16 ms gaps).
 * Used to find the bench cores without the card's interrupt vectors (EVALUATION.md
 * E1, 2026-10-11): -13's core 45 had 594 gaps of 5-10 us a second, a clean core ~2. */
#define _GNU_SOURCE
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static long long now(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC_RAW, &t);
	return t.tv_sec * 1000000000LL + t.tv_nsec;
}

int main(int argc, char **argv)
{
	if (argc < 3) { fprintf(stderr, "usage: gapprobe CORE SECONDS [MIN_GAP_NS]\n"); return 2; }
	int core = atoi(argv[1]);
	long long min = argc > 3 ? atoll(argv[3]) : 2000;
	cpu_set_t s;
	CPU_ZERO(&s);
	CPU_SET(core, &s);
	sched_setaffinity(0, sizeof s, &s);
	long long t0 = now(), end = t0 + (long long)(atof(argv[2]) * 1e9), p = t0, n = 0, mx = 0, h[5] = {0};
	for (;;) {
		long long t = now(), g = t - p;
		p = t;
		if (t > end) break;
		if (g > min) {
			n++;
			if (g > mx) mx = g;
			h[g < 5000 ? 0 : g < 10000 ? 1 : g < 20000 ? 2 : g < 100000 ? 3 : 4]++;
		}
	}
	printf("core %d: %lld gaps > %lld ns; <5us %lld, 5-10 %lld, 10-20 %lld, 20-100 %lld, >100 %lld; max %.1f us\n",
	       core, n, min, h[0], h[1], h[2], h[3], h[4], mx / 1e3);
	return 0;
}
