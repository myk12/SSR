// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * nmhost - the measured flow through the whole host path (DESIGN.md section 11).
 *
 * An application sends nicmeas frames through the kernel's UDP stack out of one port of the card and
 * receives them on the other port of the same card, so that every stamp is on one host and one PHC.
 * The card (bitstream version 2) writes its stamps into a host frame (flags bit 4) and hands it on to
 * the host instead of taking it off at the if tap. Per frame:
 *
 *   t_app      the application, just before sendmsg()                       CLOCK_REALTIME
 *   t_sw_tx    the driver, skb_tx_timestamp() before the doorbell            CLOCK_REALTIME
 *   if_tx      the frame left the interface's transmit path (DMA read done)  card, relative clock (32 bit)
 *   sync_tx, direct_tx                                                       card, relative clock
 *   t_hw_tx    the CMAC's transmit stamp (Corundum's completion)             PHC (ToD)
 *   t_hw_rx    the CMAC's receive stamp (Corundum's completion)              PHC (ToD)
 *   direct_rx, sync_rx, if_rx (the frame reached the DMA engine)             card, relative clock
 *   t_sw_rx    the kernel, __netif_receive_skb (after the driver's NAPI)     CLOCK_REALTIME
 *   t_app_rx   the application, just after recvmsg()                         CLOCK_REALTIME
 *
 * The PHC is sampled against CLOCK_REALTIME (PTP_SYS_OFFSET_EXTENDED, every 10 ms) into CLK.csv, so the
 * analysis (nm_host_parts.py) can put every stamp on one time line. Nothing is computed here: the tool
 * sends, receives, matches by seq and writes one CSV row a received frame.
 *
 *   nmhost --tx-netns NS --tx-if IF --rx-netns NS --rx-if IF --dst-ip A --dst-mac M --bdf B
 *          [--len 1024] [--period-ns 20000] [--jitter-ns 2000] [--seconds 60] [--flow 0] [--threads 1]
 *          [--cpu-tx C,..] [--cpu-rx C,..] [--cpu-aux C,..] [--out FILE.csv]
 *
 * The host's load is this tool's own traffic (the author, 2026-11-14: no iperf, every frame carries the header
 * and is measured): --threads K senders, each with its own socket (source port 5000 + k) and its own seq space
 * (seq = k << 28 | i), each sending every --period-ns (+ jitter) on an absolute schedule, so K x 1e9 / period
 * frames a second in total; a sender behind its schedule sends back to back until it is on time again (open loop,
 * `late` in SUMMARY). Below 50 us a period is waited by spinning (clock_nanosleep's wake-up is that coarse). K
 * receiving sockets share the port (SO_REUSEPORT, the kernel spreads the flows), K error-queue readers. CPUs:
 * --cpu-tx and --cpu-rx one a thread, --cpu-aux the clock sampler then the K error-queue readers; a list shorter
 * than needed repeats its last entry.
 *
 * --mode tx | rx (2026-11-24, the cross-host runs of nicmeas/run_x.sh, DESIGN.md section 13): the two ends on two
 * hosts and two cards. tx: only the sending side (senders, error-queue readers, load senders), writes
 * seq,t_app,t_sw_tx,t_hw_tx; rx: only the receiving side (receivers, load receivers), listens --seconds and writes
 * seq,t_hw_rx,t_sw_rx,t_app_rx,valid and the slots. Each writes its own host's clock samples (<out>_clk.csv);
 * nm_join.py joins the two by seq into the CSV that --mode both writes. tx needs --tx-netns --tx-if --dst-ip
 * --dst-mac --bdf, rx --rx-netns --rx-if --bdf (--bdf = this host's card, whose PHC is sampled). rx's --seconds and
 * --period-ns size its records (the sender's frame count follows from them), --listen-s is how long it waits;
 * SIGINT / SIGTERM end it at once with its rows written.
 *
 * Root: setns(), SIOCSHWTSTAMP. The tool switches hardware timestamping on for both interfaces and
 * off again at the end; the neighbour entry for --dst-ip (the switch domain forwards unicast only, so
 * ARP cannot resolve it) is written into the transmit namespace.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <inttypes.h>
#include <linux/errqueue.h>
#include <linux/net_tstamp.h>
#include <linux/ptp_clock.h>
#include <linux/sockios.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "nm_regs.h"

#ifndef SO_NO_CHECK
#define SO_NO_CHECK 11
#endif

#define FLAG_HOST       0x10     /* flags bit 4: hand the frame back to the host */
#define PL(off)         ((off) - NM_TEMPLATE_LEN)   /* a frame offset within the UDP payload */
#define OFF_SEQ         54       /* the low 32 bits of seq (frame offset) */
#define SLOT_LO(k)      (64 + 6 * (k) + 2)
enum { S_SYNC_TX = 1, S_DIRECT_TX = 2, S_IF_TX_OLD = 3, S_IF_RX_OLD = 4, S_DIRECT_RX = 6, S_SYNC_RX = 7, S_IF_RX = 8,
       S_IF_TX = 9 };   /* 3, 4: version 3, if_tx / if_rx on mqnic's own core-clock copy (the A/B check) */

static volatile int stop;
static void on_signal(int s) { (void)s; stop = 1; }

static void die(const char *what)
{
	perror(what);
	exit(1);
}

static int64_t ts_ns(const struct timespec *t) { return (int64_t)t->tv_sec * 1000000000 + t->tv_nsec; }
static int64_t now_rt(void)
{
	struct timespec t;
	clock_gettime(CLOCK_REALTIME, &t);
	return ts_ns(&t);
}

static void pin(int cpu)
{
	if (cpu < 0)
		return;
	cpu_set_t s;
	CPU_ZERO(&s);
	CPU_SET(cpu, &s);
	if (pthread_setaffinity_np(pthread_self(), sizeof s, &s))
		fprintf(stderr, "warning: cannot pin to cpu %d\n", cpu);
}

static void enter_netns(const char *name)
{
	char p[256];
	snprintf(p, sizeof p, "/var/run/netns/%s", name);
	int fd = open(p, O_RDONLY);
	if (fd < 0)
		die(p);
	if (setns(fd, CLONE_NEWNET))
		die("setns");
	close(fd);
}

static void hwtstamp(int sock, const char *ifname, int on)
{
	struct hwtstamp_config cfg = {0};
	struct ifreq ifr = {0};
	cfg.tx_type = on ? HWTSTAMP_TX_ON : HWTSTAMP_TX_OFF;
	cfg.rx_filter = on ? HWTSTAMP_FILTER_ALL : HWTSTAMP_FILTER_NONE;
	snprintf(ifr.ifr_name, sizeof ifr.ifr_name, "%s", ifname);
	ifr.ifr_data = (void *)&cfg;
	if (ioctl(sock, SIOCSHWTSTAMP, &ifr))
		die("SIOCSHWTSTAMP");
}

/* one sent frame, filled by the sender (t_app) and the error-queue reader (t_sw_tx, t_hw_tx) */
struct txrec { int64_t t_app, t_sw_tx, t_hw_tx; };
/* one received frame */
struct rxrec {
	uint32_t seq;
	int64_t t_hw_rx, t_sw_rx, t_app_rx;
	uint32_t valid, slot[10];
	volatile int done;               /* the receiver finished filling it (rx_n counts slots taken) */
};

#define MAXT            16
#define SEQ_SHIFT       28       /* seq = sender << 28 | the sender's frame number */
struct sender_st {
	int k, tx_sock, rx_sock;
	int cpu_tx, cpu_rx, cpu_eq;
	struct txrec *tx;
	volatile size_t tx_sent;         /* frames sent (= the next frame number) */
	uint64_t tx_fail, late;
};
static struct sender_st st[MAXT];
static int nthreads = 1;
static size_t tx_cap;                    /* per sender */
static struct rxrec *rx;
static size_t rx_cap;
static volatile size_t rx_n;             /* shared by the receivers: a slot is taken with fetch_add */
static int64_t period_ns = 20000, jitter_ns = 2000, run_ns;
static size_t frame_len = 1024;
static unsigned flow;
static int cpu_clk = -1;
static int do_tx = 1, do_rx = 1;         /* --mode both | tx | rx */
static double listen_s;                  /* --mode rx: listen this long (default --seconds); SIGINT / SIGTERM end it
                                          * early: run_x.sh ends it after the sender, which may run past --seconds
                                          * when it falls behind its schedule (it still sends every scheduled frame) */

/* The host's load without its measurement (the author, 2026-11-16): --load-threads L more flows p1 -> p2, each a
 * sender and a receiver of its own on UDP port NM_UDP_PORT + 1, plain frames of the measured length with no
 * nicmeas header, no timestamps, no record. The measured flow then is the idle run's one flow (one sender, one
 * receiver, the same rate) on a busier host, so the two runs' tails compare frame for frame; with --threads K
 * every flow is measured and a stall of one receiver shows in 1/K of the frames only. */
struct load_st {
	int k, tx_sock, rx_sock, cpu_tx, cpu_rx;
	volatile size_t sent, got;
	uint64_t late;
};
static struct load_st ld[MAXT];
static int nload;
static int64_t load_period_ns = 8000;

static void *load_sender(void *arg)
{
	struct load_st *L = arg;
	pin(L->cpu_tx);
	uint8_t pl[9000];
	size_t n = frame_len - NM_TEMPLATE_LEN;
	memset(pl, 0, n);
	struct timespec now;
	clock_gettime(CLOCK_MONOTONIC, &now);
	int64_t sched = ts_ns(&now) + (int64_t)L->k * load_period_ns / nload, end = ts_ns(&now) + run_ns;
	unsigned rnd = 54321 + 104729 * L->k;
	while (!stop) {
		rnd = rnd * 1103515245u + 12345u;
		sched += load_period_ns + (int64_t)(rnd >> 8) % (load_period_ns / 10 + 1);
		if (sched >= end)
			break;
		clock_gettime(CLOCK_MONOTONIC, &now);
		if (ts_ns(&now) > sched + load_period_ns)
			L->late++;
		else
			while (ts_ns(&now) < sched)
				clock_gettime(CLOCK_MONOTONIC, &now);
		if (send(L->tx_sock, pl, n, 0) == (ssize_t)n)
			L->sent++;
	}
	return NULL;
}

static void *load_receiver(void *arg)
{
	struct load_st *L = arg;
	pin(L->cpu_rx);
	uint8_t buf[9000];
	while (!stop)
		if (recv(L->rx_sock, buf, sizeof buf, 0) > 0)
			L->got++;
	return NULL;
}

static void *sender(void *arg)
{
	struct sender_st *S = arg;
	pin(S->cpu_tx);
	struct txrec *tx = S->tx;
	uint8_t pl[9000];
	size_t n = frame_len - NM_TEMPLATE_LEN;
	memset(pl, 0, n);
	uint32_t magic = htonl(0x4E4D4531u);   /* "NME1" */
	memcpy(pl + PL(42), &magic, 4);
	pl[PL(46)] = 0, pl[PL(47)] = 1;                  /* ver 1 */
	pl[PL(48)] = 0, pl[PL(49)] = 86;                 /* hdr_len */
	pl[PL(58)] = 0, pl[PL(59)] = FLAG_HOST;          /* flags */
	pl[PL(60)] = flow >> 8, pl[PL(61)] = flow & 0xff;
	struct timespec next;
	clock_gettime(CLOCK_MONOTONIC, &next);
	/* the senders start apart by a fraction of a period, not all on one instant */
	int64_t sched = ts_ns(&next) + (int64_t)S->k * period_ns / nthreads, end = ts_ns(&next) + run_ns;
	unsigned rnd = 12345 + 7919 * S->k;
	int spin = period_ns < 50000;
	while (!stop && S->tx_sent < tx_cap) {
		rnd = rnd * 1103515245u + 12345u;
		sched += period_ns + (jitter_ns ? (int64_t)(rnd >> 8) % jitter_ns : 0);
		if (sched >= end)
			break;
		struct timespec now;
		clock_gettime(CLOCK_MONOTONIC, &now);
		if (ts_ns(&now) > sched + period_ns)
			S->late++;
		else if (spin)
			while (ts_ns(&now) < sched)
				clock_gettime(CLOCK_MONOTONIC, &now);
		else {
			next.tv_sec = sched / 1000000000, next.tv_nsec = sched % 1000000000;
			clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL);
		}
		uint32_t s = htonl((uint32_t)S->k << SEQ_SHIFT | (uint32_t)S->tx_sent);
		memcpy(pl + PL(OFF_SEQ), &s, 4);
		int64_t ta = now_rt();
		if (send(S->tx_sock, pl, n, 0) != (ssize_t)n) {
			S->tx_fail++;             /* the frame number is used again: the kernel's timestamp id did not advance */
			continue;
		}
		tx[S->tx_sent].t_app = ta;
		__atomic_store_n(&S->tx_sent, S->tx_sent + 1, __ATOMIC_RELEASE);
	}
	return NULL;
}

/* the transmit timestamps from the error queue: id = the datagram's number on this socket = seq */
static void *errq_reader(void *arg)
{
	struct sender_st *S = arg;
	int tx_sock = S->tx_sock;
	struct txrec *tx = S->tx;
	pin(S->cpu_eq);
	char ctrl[512], data[64];
	while (!stop) {
		struct pollfd p = {.fd = tx_sock, .events = POLLERR};
		if (poll(&p, 1, 100) <= 0)
			continue;
		for (;;) {
			struct iovec iov = {.iov_base = data, .iov_len = sizeof data};
			struct msghdr m = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = ctrl, .msg_controllen = sizeof ctrl};
			if (recvmsg(tx_sock, &m, MSG_ERRQUEUE | MSG_DONTWAIT) < 0)
				break;
			struct scm_timestamping *ts = NULL;
			struct sock_extended_err *ee = NULL;
			for (struct cmsghdr *c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c)) {
				if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_TIMESTAMPING)
					ts = (void *)CMSG_DATA(c);
				else if ((c->cmsg_level == SOL_IP && c->cmsg_type == IP_RECVERR))
					ee = (void *)CMSG_DATA(c);
			}
			if (!ts || !ee || ee->ee_origin != SO_EE_ORIGIN_TIMESTAMPING || ee->ee_data >= tx_cap)
				continue;
			if (ts->ts[2].tv_sec || ts->ts[2].tv_nsec)
				tx[ee->ee_data].t_hw_tx = ts_ns(&ts->ts[2]);
			else if (ts->ts[0].tv_sec || ts->ts[0].tv_nsec)
				tx[ee->ee_data].t_sw_tx = ts_ns(&ts->ts[0]);
		}
	}
	return NULL;
}

static uint32_t be32at(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }

static void *receiver(void *arg)
{
	struct sender_st *S = arg;
	int rx_sock = S->rx_sock;
	pin(S->cpu_rx);
	uint8_t buf[9000];
	char ctrl[512];
	while (!stop) {
		struct iovec iov = {.iov_base = buf, .iov_len = sizeof buf};
		struct msghdr m = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = ctrl, .msg_controllen = sizeof ctrl};
		ssize_t r = recvmsg(rx_sock, &m, 0);
		int64_t ta = now_rt();
		if (r < 0) {
			if (errno == EAGAIN || errno == EINTR)
				continue;
			die("recvmsg");
		}
		if ((size_t)r != frame_len - NM_TEMPLATE_LEN)
			continue;
		size_t slot = __atomic_fetch_add(&rx_n, 1, __ATOMIC_RELAXED);
		if (slot >= rx_cap)
			break;
		struct rxrec *x = &rx[slot];
		memset(x, 0, sizeof *x);
		x->t_app_rx = ta;
		for (struct cmsghdr *c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c))
			if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_TIMESTAMPING) {
				struct scm_timestamping *ts = (void *)CMSG_DATA(c);
				x->t_sw_rx = ts_ns(&ts->ts[0]);
				x->t_hw_rx = ts_ns(&ts->ts[2]);
			}
		x->seq = be32at(buf + PL(OFF_SEQ));
		x->valid = be32at(buf + PL(124));
		for (int k = 0; k < 10; k++)
			x->slot[k] = be32at(buf + PL(SLOT_LO(k)));
		x->done = 1;
	}
	return NULL;
}

/* PHC against CLOCK_REALTIME every 10 ms: the sample with the narrowest bracket of five */
static int phc_fd = -1;
static FILE *clk_out;
static void *clock_sampler(void *arg)
{
	(void)arg;
	pin(cpu_clk);
	while (!stop) {
		struct ptp_sys_offset_extended e = {.n_samples = 5};
		if (ioctl(phc_fd, PTP_SYS_OFFSET_EXTENDED, &e) == 0) {
			int best = 0;
			int64_t bw = INT64_MAX;
			for (unsigned k = 0; k < e.n_samples; k++) {
				int64_t w = (int64_t)(e.ts[k][2].sec - e.ts[k][0].sec) * 1000000000 + (e.ts[k][2].nsec - e.ts[k][0].nsec);
				if (w < bw)
					bw = w, best = k;
			}
			fprintf(clk_out, "%" PRId64 ",%" PRId64 ",%" PRId64 "\n",
				(int64_t)e.ts[best][0].sec * 1000000000 + e.ts[best][0].nsec,
				(int64_t)e.ts[best][1].sec * 1000000000 + e.ts[best][1].nsec,
				(int64_t)e.ts[best][2].sec * 1000000000 + e.ts[best][2].nsec);
		}
		usleep(10000);
	}
	return NULL;
}

static void usage(void)
{
	fprintf(stderr, "usage: nmhost --tx-netns NS --tx-if IF --rx-netns NS --rx-if IF --dst-ip A --dst-mac M --bdf B\n"
			"              [--len 1024] [--period-ns 20000] [--jitter-ns 2000] [--seconds 60] [--flow 0] [--threads 1]\n"
			"              [--load-threads 0] [--load-period-ns 8000] [--mode both|tx|rx]\n"
			"              [--cpu-tx C,..] [--cpu-rx C,..] [--cpu-aux C,..] [--out FILE.csv]\n");
	exit(2);
}

/* a comma list of cpus into v[0..n-1]; a list shorter than n repeats its last entry */
static void cpu_list(const char *s, int *v, int n)
{
	int k = 0, last = -1;
	for (const char *p = s; p && *p && k < n; k++) {
		last = atoi(p);
		v[k] = last;
		p = strchr(p, ',');
		p = p ? p + 1 : NULL;
	}
	for (; k < n; k++)
		v[k] = last;
}

/* write one byte a page so that the kernel allocates every page now (see the allocation in main) */
static void prefault(void *p, size_t n)
{
	for (size_t o = 0; o < n; o += 4096)
		((volatile char *)p)[o] = 0;
}

int main(int argc, char **argv)
{
	const char *tx_ns = NULL, *tx_if = NULL, *rx_ns = NULL, *rx_if = NULL, *dst_ip = NULL, *dst_mac = NULL;
	const char *bdf = NULL, *out = "nmhost.csv", *cpus_tx = NULL, *cpus_rx = NULL, *cpus_aux = NULL;
	double seconds = 60;
	static struct option opts[] = {
		{"tx-netns", 1, 0, 1}, {"tx-if", 1, 0, 2}, {"rx-netns", 1, 0, 3}, {"rx-if", 1, 0, 4},
		{"dst-ip", 1, 0, 5}, {"dst-mac", 1, 0, 6}, {"bdf", 1, 0, 7}, {"len", 1, 0, 8},
		{"period-ns", 1, 0, 9}, {"jitter-ns", 1, 0, 10}, {"seconds", 1, 0, 11}, {"flow", 1, 0, 12},
		{"cpu-tx", 1, 0, 13}, {"cpu-rx", 1, 0, 14}, {"cpu-aux", 1, 0, 15}, {"out", 1, 0, 16}, {"threads", 1, 0, 17},
		{"load-threads", 1, 0, 18}, {"load-period-ns", 1, 0, 19}, {"mode", 1, 0, 20}, {"listen-s", 1, 0, 21},
		{0, 0, 0, 0}};
	for (int c; (c = getopt_long(argc, argv, "", opts, NULL)) != -1;) {
		switch (c) {
		case 1: tx_ns = optarg; break;
		case 2: tx_if = optarg; break;
		case 3: rx_ns = optarg; break;
		case 4: rx_if = optarg; break;
		case 5: dst_ip = optarg; break;
		case 6: dst_mac = optarg; break;
		case 7: bdf = optarg; break;
		case 8: frame_len = strtoul(optarg, NULL, 0); break;
		case 9: period_ns = strtoll(optarg, NULL, 0); break;
		case 10: jitter_ns = strtoll(optarg, NULL, 0); break;
		case 11: seconds = atof(optarg); break;
		case 12: flow = strtoul(optarg, NULL, 0); break;
		case 13: cpus_tx = optarg; break;
		case 14: cpus_rx = optarg; break;
		case 15: cpus_aux = optarg; break;
		case 16: out = optarg; break;
		case 17: nthreads = atoi(optarg); break;
		case 18: nload = atoi(optarg); break;
		case 19: load_period_ns = strtoll(optarg, NULL, 0); break;
		case 20:
			if (!strcmp(optarg, "tx"))
				do_rx = 0;
			else if (!strcmp(optarg, "rx"))
				do_tx = 0;
			else if (strcmp(optarg, "both"))
				usage();
			break;
		case 21: listen_s = atof(optarg); break;
		default: usage();
		}
	}
	if ((do_tx && (!tx_ns || !tx_if || !dst_ip || !dst_mac)) || (do_rx && (!rx_ns || !rx_if)) || !bdf ||
	    frame_len < NM_MIN_LEN ||
	    frame_len > 1500 + 14 || nthreads < 1 || nload < 0 || nthreads + nload > MAXT ||
	    load_period_ns < 1000)
		usage();
	run_ns = (int64_t)(seconds * 1e9);
	tx_cap = (size_t)(run_ns / period_ns) + 16;
	if (tx_cap >= 1u << SEQ_SHIFT)
		usage();
	rx_cap = tx_cap * nthreads;
	/* Every page of the records is written here, before the run. Left to fault in during the run, the receiving
	 * thread refilled its per-cpu page list from the zone, 2016 pages (8 MB = ~100k records) at once under the zone
	 * lock, every ~2.2 s: a 150-400 us stall that set Host's p99.99 on gpu-01 (2026-11-25, seen with ftrace).
	 * A plain memset after calloc / malloc does not help: GCC folds malloc + memset(0) into calloc. */
	rx = do_rx ? calloc(rx_cap, sizeof *rx) : NULL;   /* each end allocates only its own side's records */
	if (rx)
		prefault(rx, rx_cap * sizeof *rx);
	int ctx[MAXT], crx[MAXT], caux[MAXT + 1];
	cpu_list(cpus_tx, ctx, nthreads + nload);        /* the load flows take the cores after the measured ones' */
	cpu_list(cpus_rx, crx, nthreads + nload);
	for (int k = 0; k < nload; k++)
		ld[k].k = k, ld[k].cpu_tx = ctx[nthreads + k], ld[k].cpu_rx = crx[nthreads + k];
	cpu_list(cpus_aux, caux, nthreads + 1);
	cpu_clk = caux[0];
	for (int k = 0; k < nthreads; k++) {
		st[k].k = k, st[k].cpu_tx = ctx[k], st[k].cpu_rx = crx[k], st[k].cpu_eq = caux[k + 1];
		st[k].tx = do_tx ? calloc(tx_cap, sizeof *st[k].tx) : NULL;
		if (st[k].tx)
			prefault(st[k].tx, tx_cap * sizeof *st[k].tx);
		if (do_tx && !st[k].tx)
			die("calloc");
	}
	if (do_rx && !rx)
		die("calloc");

	/* the PHC of the card */
	char p[512];
	snprintf(p, sizeof p, "/sys/bus/pci/devices/%s/ptp", bdf);
	DIR *d = opendir(p);
	if (!d)
		die(p);
	for (struct dirent *e; (e = readdir(d));)
		if (!strncmp(e->d_name, "ptp", 3)) {
			snprintf(p, sizeof p, "/dev/%s", e->d_name);
			phc_fd = open(p, O_RDONLY);
		}
	closedir(d);
	if (phc_fd < 0)
		die("the card's PHC");

	/* the receiving sockets, in the receiving port's namespace */
	int v;
	struct sockaddr_in a;
	if (do_rx) {
	enter_netns(rx_ns);
	for (int k = 0; k < nthreads; k++) {
	int rx_sock = st[k].rx_sock = socket(AF_INET, SOCK_DGRAM, 0);
	if (rx_sock < 0)
		die("socket");
	if (k == 0)
		hwtstamp(rx_sock, rx_if, 1);
	v = 1;
	setsockopt(rx_sock, SOL_SOCKET, SO_REUSEPORT, &v, sizeof v);
	v = 64 << 20;
	setsockopt(rx_sock, SOL_SOCKET, SO_RCVBUFFORCE, &v, sizeof v);
	v = SOF_TIMESTAMPING_RX_SOFTWARE | SOF_TIMESTAMPING_RX_HARDWARE | SOF_TIMESTAMPING_SOFTWARE |
	    SOF_TIMESTAMPING_RAW_HARDWARE;
	if (setsockopt(rx_sock, SOL_SOCKET, SO_TIMESTAMPING, &v, sizeof v))
		die("SO_TIMESTAMPING rx");
	if (setsockopt(rx_sock, SOL_SOCKET, SO_BINDTODEVICE, rx_if, strlen(rx_if)))
		die("SO_BINDTODEVICE rx");
	struct timeval tv = {.tv_sec = 0, .tv_usec = 200000};
	setsockopt(rx_sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
	a = (struct sockaddr_in){.sin_family = AF_INET, .sin_port = htons(NM_UDP_PORT)};
	if (bind(rx_sock, (void *)&a, sizeof a))
		die("bind rx");
	}
	for (int k = 0; k < nload; k++) {
		int s = ld[k].rx_sock = socket(AF_INET, SOCK_DGRAM, 0);
		if (s < 0)
			die("socket");
		v = 1;
		setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &v, sizeof v);
		v = 64 << 20;
		setsockopt(s, SOL_SOCKET, SO_RCVBUFFORCE, &v, sizeof v);
		if (setsockopt(s, SOL_SOCKET, SO_BINDTODEVICE, rx_if, strlen(rx_if)))
			die("SO_BINDTODEVICE load rx");
		struct timeval tv = {.tv_sec = 0, .tv_usec = 200000};
		setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
		a = (struct sockaddr_in){.sin_family = AF_INET, .sin_port = htons(NM_UDP_PORT + 1)};
		if (bind(s, (void *)&a, sizeof a))
			die("bind load rx");
	}
	}

	/* the sending socket, in the sending port's namespace: UDP checksum 0 (SO_NO_CHECK), because the
	 * card writes its stamps into the payload; the neighbour entry, since nothing answers ARP there */
	if (do_tx) {
	enter_netns(tx_ns);
	snprintf(p, sizeof p, "ip neigh replace %s lladdr %s dev %s nud permanent", dst_ip, dst_mac, tx_if);
	if (system(p))
		fprintf(stderr, "warning: '%s' failed\n", p);
	for (int k = 0; k < nthreads; k++) {
	int tx_sock = st[k].tx_sock = socket(AF_INET, SOCK_DGRAM, 0);
	if (tx_sock < 0)
		die("socket");
	if (k == 0)
		hwtstamp(tx_sock, tx_if, 1);
	/* the error queue (both stamps of every frame) is charged to the receive buffer: the default (~200 KiB)
	 * dropped 80 % of the stamps once the reader lost its core to the host load's softirqs for a while */
	v = 64 << 20;
	setsockopt(tx_sock, SOL_SOCKET, SO_RCVBUFFORCE, &v, sizeof v);
	v = 1;
	if (setsockopt(tx_sock, SOL_SOCKET, SO_NO_CHECK, &v, sizeof v))
		die("SO_NO_CHECK");
	v = SOF_TIMESTAMPING_TX_SOFTWARE | SOF_TIMESTAMPING_TX_HARDWARE | SOF_TIMESTAMPING_SOFTWARE |
	    SOF_TIMESTAMPING_RAW_HARDWARE | SOF_TIMESTAMPING_OPT_ID | SOF_TIMESTAMPING_OPT_TSONLY |
	    SOF_TIMESTAMPING_OPT_TX_SWHW;   /* without it the kernel drops the software stamp while the hardware one is pending */
	if (setsockopt(tx_sock, SOL_SOCKET, SO_TIMESTAMPING, &v, sizeof v))
		die("SO_TIMESTAMPING tx");
	if (setsockopt(tx_sock, SOL_SOCKET, SO_BINDTODEVICE, tx_if, strlen(tx_if)))
		die("SO_BINDTODEVICE tx");
	a = (struct sockaddr_in){.sin_family = AF_INET, .sin_port = htons(5000 + k)};
	if (bind(tx_sock, (void *)&a, sizeof a))
		die("bind tx");
	a.sin_port = htons(NM_UDP_PORT);
	inet_pton(AF_INET, dst_ip, &a.sin_addr);
	if (connect(tx_sock, (void *)&a, sizeof a))
		die("connect");
	}
	for (int k = 0; k < nload; k++) {
		int s = ld[k].tx_sock = socket(AF_INET, SOCK_DGRAM, 0);
		if (s < 0)
			die("socket");
		if (setsockopt(s, SOL_SOCKET, SO_BINDTODEVICE, tx_if, strlen(tx_if)))
			die("SO_BINDTODEVICE load tx");
		a = (struct sockaddr_in){.sin_family = AF_INET, .sin_port = htons(6000 + k)};
		if (bind(s, (void *)&a, sizeof a))
			die("bind load tx");
		a.sin_port = htons(NM_UDP_PORT + 1);
		inet_pton(AF_INET, dst_ip, &a.sin_addr);
		if (connect(s, (void *)&a, sizeof a))
			die("connect load");
	}
	}

	char clkpath[600];
	snprintf(clkpath, sizeof clkpath, "%.*s_clk.csv", (int)(strlen(out) > 4 ? strlen(out) - 4 : strlen(out)), out);
	clk_out = fopen(clkpath, "w");
	if (!clk_out)
		die(clkpath);
	fprintf(clk_out, "# PHC against CLOCK_REALTIME (PTP_SYS_OFFSET_EXTENDED, the narrowest of 5)\nsys_before,phc,sys_after\n");

	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	pthread_t th_tx[MAXT], th_rx[MAXT], th_eq[MAXT], th_clk, th_ltx[MAXT], th_lrx[MAXT];
	for (int k = 0; do_rx && k < nload; k++)
		pthread_create(&th_lrx[k], NULL, load_receiver, &ld[k]);
	pthread_create(&th_clk, NULL, clock_sampler, NULL);
	for (int k = 0; k < nthreads; k++) {
		if (do_rx)
			pthread_create(&th_rx[k], NULL, receiver, &st[k]);
		if (do_tx)
			pthread_create(&th_eq[k], NULL, errq_reader, &st[k]);
	}
	usleep(100000);
	printf("READY host flow %u, %d senders, %zu-B frames each every %" PRId64 " ns (+0..%" PRId64 "), %.0f s\n", flow,
	       nthreads, frame_len, period_ns, jitter_ns, seconds);
	fflush(stdout);
	for (int k = 0; do_tx && k < nload; k++)
		pthread_create(&th_ltx[k], NULL, load_sender, &ld[k]);
	for (int k = 0; do_tx && k < nthreads; k++)
		pthread_create(&th_tx[k], NULL, sender, &st[k]);
	size_t sent = 0;
	uint64_t tx_fail = 0, late = 0;
	int joined[MAXT] = {0};
	for (int s = 1; !stop; s++) {
		sleep(1);
		sent = 0, tx_fail = 0, late = 0;
		int done = 1;
		for (int k = 0; k < nthreads; k++) {
			sent += st[k].tx_sent, tx_fail += st[k].tx_fail, late += st[k].late;
			if (do_tx && !joined[k] && pthread_tryjoin_np(th_tx[k], NULL) == 0)
				joined[k] = 1;
			done &= joined[k];
		}
		if (!do_tx)      /* the receiving end alone: it listens --seconds */
			done = s >= (listen_s > 0 ? listen_s : seconds);
		printf("[%5d s] sent %zu received %zu send_fail %" PRIu64 " late %" PRIu64 "\n", s, sent,
		       rx_n < rx_cap ? (size_t)rx_n : rx_cap, tx_fail, late);
		fflush(stdout);
		if (done) {
			if (do_tx)
				usleep(500000);  /* the last frames and their timestamps */
			break;
		}
	}
	stop = 1;
	for (int k = 0; k < nthreads; k++) {
		if (do_tx && !joined[k])
			pthread_join(th_tx[k], NULL);
		if (do_rx)
			pthread_join(th_rx[k], NULL);
		if (do_tx)
			pthread_join(th_eq[k], NULL);
	}
	size_t lsent = 0, lgot = 0;
	uint64_t llate = 0;
	for (int k = 0; k < nload; k++) {
		if (do_tx)
			pthread_join(th_ltx[k], NULL);
		if (do_rx)
			pthread_join(th_lrx[k], NULL);
		lsent += ld[k].sent, lgot += ld[k].got, llate += ld[k].late;
	}
	pthread_join(th_clk, NULL);
	fclose(clk_out);
	sent = 0, tx_fail = 0, late = 0;
	for (int k = 0; k < nthreads; k++)
		sent += st[k].tx_sent, tx_fail += st[k].tx_fail, late += st[k].late;
	size_t got = rx_n < rx_cap ? (size_t)rx_n : rx_cap;

	/* hardware timestamping off again (the interfaces' state before the run) */
	if (do_tx) {
		enter_netns(tx_ns);
		hwtstamp(st[0].tx_sock, tx_if, 0);
	}
	if (do_rx) {
		enter_netns(rx_ns);
		hwtstamp(st[0].rx_sock, rx_if, 0);
	}

	if (!do_rx || !do_tx) {     /* one end of a cross-host run: its half of the rows, joined by nm_join.py */
		FILE *f = fopen(out, "w");
		if (!f)
			die(out);
		if (do_tx) {
			fprintf(f, "# nmhost --mode tx %s, len %zu, %d senders each every %" PRId64 " ns + jitter %" PRId64
				   ", flow %u; REALTIME: t_app t_sw_tx; PHC: t_hw_tx\nseq,t_app,t_sw_tx,t_hw_tx\n",
				tx_if, frame_len, nthreads, period_ns, jitter_ns, flow);
			for (int k = 0; k < nthreads; k++)
				for (size_t j = 0; j < st[k].tx_sent; j++)
					fprintf(f, "%u,%" PRId64 ",%" PRId64 ",%" PRId64 "\n", (unsigned)k << SEQ_SHIFT | (unsigned)j,
						st[k].tx[j].t_app, st[k].tx[j].t_sw_tx, st[k].tx[j].t_hw_tx);
			size_t no_sw = 0, no_hw = 0;
			for (int k = 0; k < nthreads; k++)
				for (size_t i = 0; i < st[k].tx_sent; i++)
					no_sw += !st[k].tx[i].t_sw_tx, no_hw += !st[k].tx[i].t_hw_tx;
			printf("SUMMARY role=host_tx flow=%u senders=%d sent=%zu send_fail=%" PRIu64 " late=%" PRIu64
			       " no_sw_tx=%zu no_hw_tx=%zu load_senders=%d load_sent=%zu load_late=%" PRIu64 "\n",
			       flow, nthreads, sent, tx_fail, late, no_sw, no_hw, nload, lsent, llate);
		} else {
			fprintf(f, "# nmhost --mode rx %s, len %zu; REALTIME: t_sw_rx t_app_rx; PHC: t_hw_rx; card relative "
				   "clock (32 bit): the slots\nseq,t_hw_rx,t_sw_rx,t_app_rx,valid,if_tx,sync_tx,direct_tx,"
				   "direct_rx,sync_rx,if_rx,if_tx_old,if_rx_old\n", rx_if, frame_len);
			size_t bad = 0;
			for (size_t i = 0; i < got; i++) {
				struct rxrec *x = &rx[i];
				if (!x->done || (x->seq >> SEQ_SHIFT) >= (unsigned)nthreads) {
					bad++;
					continue;
				}
				fprintf(f, "%u,%" PRId64 ",%" PRId64 ",%" PRId64 ",%u,%u,%u,%u,%u,%u,%u,%u,%u\n", x->seq,
					x->t_hw_rx, x->t_sw_rx, x->t_app_rx, x->valid, x->slot[S_IF_TX], x->slot[S_SYNC_TX],
					x->slot[S_DIRECT_TX], x->slot[S_DIRECT_RX], x->slot[S_SYNC_RX], x->slot[S_IF_RX],
					x->slot[S_IF_TX_OLD], x->slot[S_IF_RX_OLD]);
			}
			printf("SUMMARY role=host_rx flow=%u received=%zu bad_seq=%zu load_received=%zu\n", flow, got, bad, lgot);
		}
		fclose(f);
		return 0;
	}

	FILE *f = fopen(out, "w");
	if (!f)
		die(out);
	fprintf(f, "# nmhost %s -> %s, len %zu, %d senders each every %" PRId64 " ns + jitter %" PRId64 ", flow %u; REALTIME: "
		   "t_app t_sw_tx t_sw_rx t_app_rx; PHC: t_hw_tx t_hw_rx; card relative clock (32 bit): the slots; "
		   "seq = sender << %d | frame number\n",
		tx_if, rx_if, frame_len, nthreads, period_ns, jitter_ns, flow, SEQ_SHIFT);
	fprintf(f, "seq,t_app,t_sw_tx,t_hw_tx,t_hw_rx,t_sw_rx,t_app_rx,valid,if_tx,sync_tx,direct_tx,direct_rx,sync_rx,if_rx,"
		   "if_tx_old,if_rx_old\n");
	size_t bad = 0;
	for (size_t i = 0; i < got; i++) {
		struct rxrec *x = &rx[i];
		unsigned k = x->seq >> SEQ_SHIFT, j = x->seq & ((1u << SEQ_SHIFT) - 1);
		if (!x->done || k >= (unsigned)nthreads || j >= st[k].tx_sent) {
			bad++;
			continue;
		}
		struct txrec *t = &st[k].tx[j];
		fprintf(f, "%u,%" PRId64 ",%" PRId64 ",%" PRId64 ",%" PRId64 ",%" PRId64 ",%" PRId64 ",%u,%u,%u,%u,%u,%u,%u,%u,%u\n",
			x->seq, t->t_app, t->t_sw_tx, t->t_hw_tx, x->t_hw_rx, x->t_sw_rx, x->t_app_rx, x->valid,
			x->slot[S_IF_TX], x->slot[S_SYNC_TX], x->slot[S_DIRECT_TX], x->slot[S_DIRECT_RX],
			x->slot[S_SYNC_RX], x->slot[S_IF_RX], x->slot[S_IF_TX_OLD], x->slot[S_IF_RX_OLD]);
	}
	fclose(f);
	size_t no_sw = 0, no_hw = 0;
	for (int k = 0; k < nthreads; k++)
		for (size_t i = 0; i < st[k].tx_sent; i++)
			no_sw += !st[k].tx[i].t_sw_tx, no_hw += !st[k].tx[i].t_hw_tx;
	printf("SUMMARY role=host flow=%u senders=%d sent=%zu received=%zu lost=%zd send_fail=%" PRIu64 " late=%" PRIu64
	       " no_sw_tx=%zu no_hw_tx=%zu bad_seq=%zu rate_pps=%.0f load_senders=%d load_sent=%zu load_received=%zu"
	       " load_late=%" PRIu64 " load_pps=%.0f\n", flow, nthreads, sent, got, (ssize_t)(sent - got),
	       tx_fail, late, no_sw, no_hw, bad, nthreads * 1e9 / (period_ns + jitter_ns / 2.0), nload, lsent, lgot, llate,
	       lsent / seconds);
	return 0;
}
