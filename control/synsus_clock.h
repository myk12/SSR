/* synsus_clock.h - CLOCK_MONOTONIC_RAW mapped onto a PHC.
 *
 * Every time a host program of Synsus takes is on the PHC, the clock the core,
 * the hardware stamps and PTP use. It used to be CLOCK_REALTIME with phc2sys
 * making that a mirror of the PHC, but CLOCK_REALTIME is the machine's: ntpd
 * steps it on the lab hosts, and on the GPU servers a lab PTP service drives
 * it - our phc2sys fighting that one dragged a whole PTP domain (2026-10-05).
 * So the programs read CLOCK_MONOTONIC_RAW (vDSO, ~25 ns, never stepped or
 * slewed by anyone) and map it: a thread pairs it with the PHC every 2 ms
 * (PTP_SYS_OFFSET_EXTENDED, the latch bracketed to a few hundred ns) and fits
 * phc = p_ref + (raw - m_ref) x rate over the last 100 ms; readers take the
 * fit through a seqlock.
 *
 * Users: bench/synsus_bench.c (the PHC of the Synsus card it measures),
 * bench/baselines/swsynsus/{swsynsus,selfint}.c (the ConnectX port's PHC, synchronised
 * by that baseline's own ptp4l, ptp.sh), bench/wvr_bench.c, bench/wvr_raft.c and
 * bench/xburst.c.
 */
#ifndef SYNSUS_CLOCK_H
#define SYNSUS_CLOCK_H

#include <signal.h>
#include <stdint.h>
#include <time.h>

struct synsus_clock_model {
	uint64_t m_ref;             /* CLOCK_MONOTONIC_RAW, ns */
	uint64_t p_ref;             /* the PHC at m_ref, ns */
	double rate;                /* PHC ns per raw ns: 1 + the two oscillators' difference */
};

extern struct synsus_clock_model synsus_clock_cur;
extern uint32_t synsus_clock_seq;      /* odd while synsus_clock_cur is being written */
extern char synsus_clock_path[64];     /* /dev/ptpN */
extern double synsus_clock_rms_ns;     /* the fit's residual */
extern int synsus_clock_raw_ioctl;     /* 1: the 6.12+ raw-clock ioctl; 0: bridged through CLOCK_REALTIME */
extern uint64_t synsus_clock_dropped;  /* samples that failed or were dropped (CLOCK_REALTIME moved) */
/* Called by the clock thread with every accepted sample, BEFORE it enters the
 * fit: m (raw ns), p (PHC ns), w (the latch's bracket, ns). synsus_clock_cur is
 * still the model the readers used until now, so p - model(m) is the error
 * of what they read. NULL (the default) for everyone but selfint. */
extern void (*synsus_clock_hook)(uint64_t m, uint64_t p, int64_t w);

static inline uint64_t synsus_ts_ns(const struct timespec *t)
{
	return (uint64_t)t->tv_sec * 1000000000ULL + (uint64_t)t->tv_nsec;
}

/* The PHC's time now, ns. Inline: it is on every hot path of its users. */
static inline uint64_t synsus_clock_now(void)
{
	struct synsus_clock_model m;
	struct timespec ts;
	uint32_t s0, s1;

	do {
		s0 = __atomic_load_n(&synsus_clock_seq, __ATOMIC_ACQUIRE);
		m = synsus_clock_cur;
		clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
		__atomic_thread_fence(__ATOMIC_ACQUIRE);
		s1 = __atomic_load_n(&synsus_clock_seq, __ATOMIC_RELAXED);
	} while ((s0 & 1) || s0 != s1);
	{
		int64_t dt = (int64_t)(synsus_ts_ns(&ts) - m.m_ref);
		return m.p_ref + (uint64_t)(dt + (int64_t)((double)dt * (m.rate - 1.0)));
	}
}

/* Open the PHC behind a Synsus device (/dev/synsusN: the ptp clock on the same PCI
 * device) and take the first window. Exits on failure. */
void synsus_clock_open_for_synsus(const char *devpath);
/* The same for a PHC named directly (/dev/ptpN). */
void synsus_clock_open(const char *ptp_path);
/* Keeps the fit current until *stop (a volatile sig_atomic_t) is set. */
void *synsus_clock_thread(void *stop);

#endif
