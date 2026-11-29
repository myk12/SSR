/* synsus_clock.c - CLOCK_MONOTONIC_RAW mapped onto a PHC (synsus_clock.h). */
#define _GNU_SOURCE
#include "synsus_clock.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/ptp_clock.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

struct synsus_clock_model synsus_clock_cur = { 0, 0, 1.0 };
uint32_t synsus_clock_seq;
char synsus_clock_path[64];
double synsus_clock_rms_ns;
int synsus_clock_raw_ioctl = 1;        /* cleared at the first EINVAL: a pre-6.12 kernel */
uint64_t synsus_clock_dropped;
void (*synsus_clock_hook)(uint64_t m, uint64_t p, int64_t w);
static int clk_fd = -1;

/* One (raw, phc) pair. Since 6.12 PTP_SYS_OFFSET_EXTENDED takes a clock id
 * in what used to be rsv[0] and brackets the PHC latch with
 * CLOCK_MONOTONIC_RAW itself: no host clock involved at all (the GPU
 * servers, 6.18). Older kernels (the lab hosts, 6.1) want rsv[0] == 0 and
 * bracket with CLOCK_REALTIME; the bracket's midpoint is then carried over
 * to CLOCK_MONOTONIC_RAW through a (realtime, raw) pair read back to back
 * just before, and a sample across which CLOCK_REALTIME moved differently
 * from raw (stepped, or slewed hard) is dropped. */
static int clk_sample(uint64_t *m_out, uint64_t *p_out, int64_t *width_out)
{
	struct ptp_sys_offset_extended ext = { .n_samples = 4 };
	struct timespec r0, m0, r1, m1;
	int64_t best = INT64_MAX;
	uint64_t mid = 0, phc = 0;
	unsigned i;

	if (synsus_clock_raw_ioctl) {
		ext.rsv[0] = CLOCK_MONOTONIC_RAW;               /* 'clockid' in 6.12+ headers */
		if (ioctl(clk_fd, PTP_SYS_OFFSET_EXTENDED, &ext) == 0) {
			for (i = 0; i < ext.n_samples; i++) {
				uint64_t a = (uint64_t)ext.ts[i][0].sec * 1000000000ULL + ext.ts[i][0].nsec;
				uint64_t p = (uint64_t)ext.ts[i][1].sec * 1000000000ULL + ext.ts[i][1].nsec;
				uint64_t b = (uint64_t)ext.ts[i][2].sec * 1000000000ULL + ext.ts[i][2].nsec;
				if ((int64_t)(b - a) < best) { best = (int64_t)(b - a); mid = a + (b - a) / 2; phc = p; }
			}
			*m_out = mid;
			*p_out = phc;
			*width_out = best;
			return 1;
		}
		if (errno != EINVAL)
			return 0;
		synsus_clock_raw_ioctl = 0;
		ext.rsv[0] = 0;
	}
	clock_gettime(CLOCK_REALTIME, &r0);
	clock_gettime(CLOCK_MONOTONIC_RAW, &m0);
	if (ioctl(clk_fd, PTP_SYS_OFFSET_EXTENDED, &ext))
		return 0;
	clock_gettime(CLOCK_MONOTONIC_RAW, &m1);
	clock_gettime(CLOCK_REALTIME, &r1);
	if (llabs((int64_t)(synsus_ts_ns(&r1) - synsus_ts_ns(&r0)) - (int64_t)(synsus_ts_ns(&m1) - synsus_ts_ns(&m0))) > 1000)
		return 0;
	for (i = 0; i < ext.n_samples; i++) {
		uint64_t a = (uint64_t)ext.ts[i][0].sec * 1000000000ULL + ext.ts[i][0].nsec;
		uint64_t p = (uint64_t)ext.ts[i][1].sec * 1000000000ULL + ext.ts[i][1].nsec;
		uint64_t b = (uint64_t)ext.ts[i][2].sec * 1000000000ULL + ext.ts[i][2].nsec;
		if ((int64_t)(b - a) < best) { best = (int64_t)(b - a); mid = a + (b - a) / 2; phc = p; }
	}
	*m_out = synsus_ts_ns(&m0) + (mid - synsus_ts_ns(&r0));
	*p_out = phc;
	*width_out = best;
	return 1;
}

/* Least squares over the window, in offsets (phc - raw) so the numbers stay
 * small: offset = d0 + c (raw - m_c). Publishes the model. */
#define CLK_WIN 50                  /* 50 x 2 ms = 100 ms */
#define CLK_MAX_WINDOW_NS 5000
static uint64_t clk_m[CLK_WIN], clk_p[CLK_WIN];
static int clk_n, clk_head;

static void clk_fit(void)
{
	int i, n = clk_n < CLK_WIN ? clk_n : CLK_WIN;
	double sx = 0, sy = 0, sxx = 0, sxy = 0, c = 0, d0, rss = 0;
	uint64_t m_c = clk_m[(clk_head + CLK_WIN - 1) % CLK_WIN];
	int64_t d_c = (int64_t)(clk_p[(clk_head + CLK_WIN - 1) % CLK_WIN] - m_c);
	struct synsus_clock_model m;

	for (i = 0; i < n; i++) {
		double x = (double)(int64_t)(clk_m[i] - m_c);
		double y = (double)((int64_t)(clk_p[i] - clk_m[i]) - d_c);
		sx += x; sy += y; sxx += x * x; sxy += x * y;
	}
	if (n >= 3 && n * sxx - sx * sx > 0)
		c = (n * sxy - sx * sy) / (n * sxx - sx * sx);
	d0 = (sy - c * sx) / n;
	for (i = 0; i < n; i++) {
		double x = (double)(int64_t)(clk_m[i] - m_c);
		double r = (double)((int64_t)(clk_p[i] - clk_m[i]) - d_c) - (d0 + c * x);
		rss += r * r;
	}
	synsus_clock_rms_ns = n ? sqrt(rss / n) : 0;
	m.m_ref = m_c;
	m.p_ref = m_c + (uint64_t)(d_c + (int64_t)llround(d0));
	m.rate = 1.0 + c;
	__atomic_fetch_add(&synsus_clock_seq, 1, __ATOMIC_ACQ_REL);
	synsus_clock_cur = m;
	__atomic_fetch_add(&synsus_clock_seq, 1, __ATOMIC_RELEASE);
}

static void clk_take(void)
{
	uint64_t m, p;
	int64_t w;

	/* A read whose bracket is wider than CLK_MAX_WINDOW_NS says little about
	 * when the PHC was latched: one of 85 us (a PCIe read stalled behind the
	 * host's own DMA, selfint at 40 %) entered the fit, moved the mapped clock
	 * by 42 us and made it step back. A good read takes 0.5 us. */
	if (!clk_sample(&m, &p, &w) || w > CLK_MAX_WINDOW_NS) {
		synsus_clock_dropped++;
		return;
	}
	if (synsus_clock_hook)
		synsus_clock_hook(m, p, w);
	clk_m[clk_head] = m;
	clk_p[clk_head] = p;
	clk_head = (clk_head + 1) % CLK_WIN;
	clk_n++;
	clk_fit();
}

void *synsus_clock_thread(void *stop)
{
	volatile sig_atomic_t *s = stop;

	while (!*s) {
		clk_take();
		usleep(2000);
	}
	return NULL;
}

void synsus_clock_open(const char *ptp_path)
{
	int i;

	snprintf(synsus_clock_path, sizeof synsus_clock_path, "%s", ptp_path);
	clk_fd = open(synsus_clock_path, O_RDONLY);
	if (clk_fd < 0) {
		fprintf(stderr, "%s: %s\n", synsus_clock_path, strerror(errno));
		exit(1);
	}
	/* the first window, before anything is timed: 20 samples, 1 ms apart */
	for (i = 0; i < 20; i++) {
		clk_take();
		usleep(1000);
	}
	if (clk_n < 3) {
		fprintf(stderr, "%s: no usable PHC samples (%s)\n", synsus_clock_path,
			synsus_clock_raw_ioctl ? "PTP_SYS_OFFSET_EXTENDED failed" : "CLOCK_REALTIME kept moving under every sample");
		exit(1);
	}
	printf("clock: CLOCK_MONOTONIC_RAW -> PHC %s (%s), rate %+.3f ppm, fit residual %.0f ns rms over %d samples\n",
	       synsus_clock_path, synsus_clock_raw_ioctl ? "raw-clock ioctl" : "bridged through CLOCK_REALTIME",
	       (synsus_clock_cur.rate - 1.0) * 1e6, synsus_clock_rms_ns, clk_n < CLK_WIN ? clk_n : CLK_WIN);
}

void synsus_clock_open_for_synsus(const char *devpath)
{
	char sys[512], pci[PATH_MAX], cand[PATH_MAX];
	const char *name = strrchr(devpath, '/') ? strrchr(devpath, '/') + 1 : devpath;
	int i;

	snprintf(sys, sizeof sys, "/sys/class/synsus/%s/device/..", name);
	if (realpath(sys, pci))
		for (i = 0; i < 32; i++) {
			snprintf(sys, sizeof sys, "/sys/class/ptp/ptp%d/device", i);
			if (realpath(sys, cand) && !strcmp(cand, pci)) {
				snprintf(sys, sizeof sys, "/dev/ptp%d", i);
				synsus_clock_open(sys);
				return;
			}
		}
	fprintf(stderr, "no PHC found for %s\n", devpath);
	exit(1);
}
