/* xburst - bursty cross traffic for Synsus's network experiment (docs/xtraffic.md), from a ConnectX port.
 *
 *   xburst --ibdev mlx5_1 [--ibport 1] --dst-mac M[,M...] --src-mac M [--frame 4096]
 *          --burst-us B --gap-us G [--exp] [--seed S] --seconds S [--start-phc NS | --start-in-ms D]
 *          [--qps 2] [--cores c0,c1,..] [--rate-gbps 100] [--pace-us G] [--flows 256] --phc /dev/ptpN
 *          [--dur-cdf MS:P,...  --rate-cdf PER_S:P,...] [--burst-bytes B | --bytes-cdf BYTES:P,...]
 *          [--trace FILE [--trace-peak]]
 *   xburst --phc /dev/ptpN --print-phc        the PHC's time now, ns (for a common --start-phc)
 *
 * Sends Ethernet frames (IPv4/UDP to port 9, the discard port, --frame bytes on the wire minus FCS) to one
 * MAC as fast as the port takes them during each burst of --burst-us, and nothing between bursts. The gap
 * between the end of a burst and the start of the next is --gap-us, or exponential with that mean (--exp).
 * The schedule is a function of the start time and the seed only, in the port's PHC time (control/synsus_clock),
 * so several hosts given the same start and seed burst together: an incast onto the destination's switch
 * port, as in the production measurements the experiment takes its parameters from.
 *
 * A burst is a byte budget, not a posting window: --burst-us at --rate-gbps (default 100, the port's line
 * rate) is burst_us x rate / 8 bytes on the wire (frame + 24 B of FCS, preamble, gap), that many frames split over --qps queue pairs (one sending thread each,
 * pinned to --cores), handed to the NIC as fast as it takes them (chains of up to CHAIN work requests to the
 * same frame, one completion a chain), so the burst lasts as long on the wire as it should. (Posting until
 * the burst's time was up put ~2.6x the bytes into the send queues, and the burst lasted that much longer.)
 * Each burst is checked against its own scheduled end: how late its last frame completed (SUMMARY late_us mean / max).
 *
 * Random bursts (--dur-cdf and --rate-cdf, docs/xtraffic.md; then --burst-us / --gap-us / --exp are not used):
 * every second of the schedule draws a burst rate from the empirical CDF --rate-cdf (bursts per second :
 * cumulative probability, interpolated linearly), bursts arrive as a Poisson process at that rate (one that
 * would start inside the previous burst starts at its end), and each burst's duration comes from --dur-cdf
 * (ms : cumulative probability, as a CDF measured in 1-ms bins: a draw falling in the step at K ms after a
 * step at J ms lasts uniformly in (J + 0.5, K + 0.5] ms). The schedule depends on the seed and the start only,
 * so hosts given the same tables, seed and start burst together. A burst's bytes are its duration at
 * --rate-gbps, or with --burst-bytes a fixed number of wire bytes whatever its duration (the queue-filling
 * excess of docs/xtraffic.md, which fills the port's queue to the same peak in a short burst and a long one),
 * or with --bytes-cdf a number of wire bytes each burst draws from that CDF (interpolated linearly; from a
 * random stream of its own, so the schedule stays the one a host without --bytes-cdf draws).
 *
 * A trace (--trace FILE, 2026-10-25; scripts/xt_trace.py writes one): the bursts are the file's, one
 * `offset_ns duration_ns peak_bytes` line each, offsets from --start-phc, instead of being drawn here - one trace,
 * drawn once, replayed for every system compared, so the cross traffic is not a variable between them. A burst's
 * bytes are its duration at --rate-gbps, or with --trace-peak the line's peak_bytes (sender B's queue-filling
 * excess). --seconds still ends the run: the bursts after it are not sent. A fourth column (2026-10-26, xt_trace.py
 * --ports) names the burst's destination: an index into --dst-mac's list (several replicas' ports, one a burst,
 * so the incast meets whichever role each replica has at the time); without it every burst goes to the first.
 *
 * --pace-us G sends the burst's bytes evenly over its whole duration at --rate-gbps instead of as fast as the
 * port takes them: each queue pair posts chains of about G us of its share of the rate, each when the schedule
 * reaches it (the scaled incast of docs/xtraffic.md: sender A paced at the line rate minus Synsus's own rate to the
 * port, sender B at the small excess that fills the port's queue at an even pace).
 *
 * --ifname IF instead of --ibdev sends through the kernel, an AF_PACKET socket on IF (run it in IF's network
 * namespace), sendmmsg() a chain at a time with the qdisc bypassed: for a sender on a port without a
 * raw-packet QP (the FPGA cards' Corundum netdevs), at the few Gb/s of a queue-filling excess (Mu's runs,
 * docs/xtraffic.md, where Mu holds three of the four ConnectX ports). The schedule and the pacing are the same.
 *
 * The cross traffic is --flows flows (default 256): copies of the frame that differ in the UDP source
 * port only, sent in turn. Production incast is hundreds of flows (IMC'24: 200-500 at p99), and a single
 * 5-tuple would also be wrong for the receiver: its NIC hashes every frame of one flow to one RX queue,
 * one core, and the receive path backs up behind that core (2026-10-16: with one flow node 0's Corundum
 * took ~1/3 of the junk to the host and Synsus's frames waited behind the rest in the shared receive FIFO).
 *
 * The schedule is printed first, one `BURST on_ns off_ns frames dst` line a burst (PHC time of --phc), so a run can
 * place the bursts against another clock (bench/scripts/e14_common.py, with the PHC offsets the run sampled).
 *
 * Output: one line per second (frames, Gbit/s over the second, Gbit/s within bursts), and a SUMMARY.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <getopt.h>
#include <inttypes.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <net/if.h>
#include <linux/if_packet.h>
#include <linux/if_ether.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <infiniband/verbs.h>

#include "synsus_clock.h"

#define CHAIN   32
#define DEPTH   512             /* send-queue depth: work requests in flight per queue pair */
#define MAXQ    8
#define SLOT    4096            /* one frame copy per 4 KiB of the registered buffer */
#define MAXD    8               /* --dst-mac list */

static struct {
	const char *ibdev, *phc, *ifname;
	int ibport, frame, exp, qps, flows, cpu[MAXQ];
	uint64_t dst[MAXD], src, seed, start_phc;
	int ndst;
	double burst_us, gap_us, seconds, start_in_ms, rate_gbps, pace_us, burst_bytes;
	const char *dur_cdf, *rate_cdf, *bytes_cdf, *trace;
	int trace_peak;
} o = { .rate_gbps = 100, .ibport = 1, .frame = 4096, .qps = 2, .flows = 256, .seed = 1, .start_in_ms = 2000, .cpu = { -1, -1, -1, -1, -1, -1, -1, -1 } };

static struct ibv_context *ctx;
static struct ibv_pd *pd;
static struct ibv_mr *mr;
static uint8_t *frame;
static uint64_t t_start, t_end;
static volatile uint64_t sent_frames[MAXQ];
static uint64_t span_sum[MAXQ], span_max[MAXQ], span_n[MAXQ];
static uint64_t budget_sum;                   /* frames over all bursts, for the summary */

static void die(const char *m) { fprintf(stderr, "%s: %s\n", m, strerror(errno)); exit(1); }

static uint64_t mac(const char *s)
{
	unsigned b[6];
	if (sscanf(s, "%x:%x:%x:%x:%x:%x", &b[0], &b[1], &b[2], &b[3], &b[4], &b[5]) != 6) { fprintf(stderr, "bad MAC %s\n", s); exit(2); }
	uint64_t v = 0;
	for (int i = 0; i < 6; i++) v = v << 8 | b[i];
	return v;
}

/* burst k's start, PHC ns: the same sequence on every host with the same start and seed */
static uint64_t rng_state;
static double uni(void)                      /* (0, 1] */
{
	rng_state ^= rng_state << 13; rng_state ^= rng_state >> 7; rng_state ^= rng_state << 17;
	return ((rng_state >> 11) + 1) * (1.0 / 9007199254740993.0);
}
static double next_gap_ns(void)
{
	if (!o.exp) return o.gap_us * 1e3;
	return -log(uni()) * o.gap_us * 1e3;
}

/* an empirical CDF "x:p,x:p,...", p rising to 1 */
#define CDF_MAX 64
struct cdf { int n; double x[CDF_MAX], p[CDF_MAX]; };
static struct cdf dur_cdf, rate_cdf, bytes_cdf;
static void parse_cdf(const char *str, struct cdf *c)
{
	char *d = strdup(str), *tok, *save;
	for (tok = strtok_r(d, ",", &save); tok && c->n < CDF_MAX; tok = strtok_r(NULL, ",", &save))
		if (sscanf(tok, "%lf:%lf", &c->x[c->n], &c->p[c->n]) == 2) c->n++;
	free(d);
	if (c->n < 1 || c->p[c->n - 1] < 0.999) { fprintf(stderr, "bad CDF %s (x:p,... with p rising to 1)\n", str); exit(2); }
}
static double draw_lin(const struct cdf *c)   /* linear between the points */
{
	double u = uni();
	for (int i = 0; i < c->n; i++)
		if (u <= c->p[i]) {
			if (i == 0) return c->x[0];
			double f = (u - c->p[i - 1]) / (c->p[i] - c->p[i - 1]);
			return c->x[i - 1] + f * (c->x[i] - c->x[i - 1]);
		}
	return c->x[c->n - 1];
}
static double draw_rate(void) { return draw_lin(&rate_cdf); }   /* bursts per second */
static double draw_dur_ns(void)               /* 1-ms bins: uniform over the bins of the step drawn */
{
	double u = uni(), lo = 0.5;
	for (int i = 0; i < dur_cdf.n; i++) {
		if (u <= dur_cdf.p[i]) return (lo + uni() * (dur_cdf.x[i] + 0.5 - lo)) * 1e6;
		lo = dur_cdf.x[i] + 0.5;
	}
	return dur_cdf.x[dur_cdf.n - 1] * 1e6;
}

struct sched { uint64_t on, off, frames; int dst; };
static struct sched *bursts;
static size_t nbursts;

/* the kernel path (--ifname): one AF_PACKET socket a thread, the schedule and pacing of sender() */
static void *sender_packet(void *arg)
{
	int q = (int)(intptr_t)arg;
	if (o.cpu[q] >= 0) {
		cpu_set_t s;
		CPU_ZERO(&s); CPU_SET(o.cpu[q], &s);
		pthread_setaffinity_np(pthread_self(), sizeof s, &s);
	}
	int fd = socket(AF_PACKET, SOCK_RAW, htons(ETH_P_ALL)), one = 1;
	struct sockaddr_ll sll = { .sll_family = AF_PACKET, .sll_protocol = htons(ETH_P_ALL), .sll_ifindex = (int)if_nametoindex(o.ifname) };
	if (fd < 0 || !sll.sll_ifindex || bind(fd, (struct sockaddr *)&sll, sizeof sll)) die(o.ifname);
	setsockopt(fd, SOL_PACKET, PACKET_QDISC_BYPASS, &one, sizeof one);
	struct iovec iov[CHAIN];
	struct mmsghdr msg[CHAIN];
	memset(msg, 0, sizeof msg);
	uint64_t flow = (uint64_t)q * 7919, n = 0;
	for (size_t k = 0; k < nbursts; k++) {
		uint64_t mine = bursts[k].frames / o.qps + ((uint64_t)q < bursts[k].frames % o.qps);
		if (!mine) continue;
		double per_frame = (double)(bursts[k].off - bursts[k].on) / mine;          /* ns */
		int pchain = o.pace_us > 0 ? (int)(o.pace_us * 1e3 / per_frame + 0.5) : CHAIN;
		if (pchain < 1) pchain = 1;
		if (pchain > CHAIN) pchain = CHAIN;
		while (synsus_clock_now() < bursts[k].on) ;
		uint64_t left = mine;
		while (left) {
			if (o.pace_us > 0 && synsus_clock_now() < bursts[k].on + (uint64_t)((mine - left) * per_frame))
				continue;                          /* paced: not yet due */
			int c = left < (uint64_t)pchain ? (int)left : pchain;
			for (int i = 0; i < c; i++) {
				iov[i] = (struct iovec){ frame + ((uint64_t)bursts[k].dst * (uint64_t)o.flows + flow++ % (uint64_t)o.flows) * SLOT, (size_t)o.frame };
				msg[i].msg_hdr = (struct msghdr){ .msg_iov = &iov[i], .msg_iovlen = 1 };
			}
			int done = 0;
			while (done < c) {                     /* a full device queue: retry the rest */
				int r = sendmmsg(fd, msg + done, (unsigned)(c - done), 0);
				if (r > 0) done += r;
				else if (errno != ENOBUFS && errno != EAGAIN && errno != EINTR) die("sendmmsg");
			}
			left -= c;
			n += c;
		}
		uint64_t now = synsus_clock_now(), span = now > bursts[k].off ? now - bursts[k].off : 0;
		span_sum[q] += span; span_n[q]++;
		if (span > span_max[q]) span_max[q] = span;
		sent_frames[q] = n;
	}
	sent_frames[q] = n;
	return NULL;
}

static void *sender(void *arg)
{
	int q = (int)(intptr_t)arg;
	if (o.cpu[q] >= 0) {
		cpu_set_t s;
		CPU_ZERO(&s); CPU_SET(o.cpu[q], &s);
		pthread_setaffinity_np(pthread_self(), sizeof s, &s);
	}
	struct ibv_cq *cq = ibv_create_cq(ctx, DEPTH, NULL, NULL, 0);
	struct ibv_qp_init_attr qa = { .send_cq = cq, .recv_cq = cq, .qp_type = IBV_QPT_RAW_PACKET, .sq_sig_all = 0,
				       .cap = { .max_send_wr = DEPTH, .max_recv_wr = 1, .max_send_sge = 1, .max_recv_sge = 1 } };
	struct ibv_qp *qp = cq ? ibv_create_qp(pd, &qa) : NULL;
	if (!qp) die("ibv_create_qp (raw packet: root / CAP_NET_RAW)");
	struct ibv_qp_attr a = { .qp_state = IBV_QPS_INIT, .port_num = o.ibport };
	if (ibv_modify_qp(qp, &a, IBV_QP_STATE | IBV_QP_PORT)) die("QP INIT");
	a.qp_state = IBV_QPS_RTR;
	if (ibv_modify_qp(qp, &a, IBV_QP_STATE)) die("QP RTR");
	a.qp_state = IBV_QPS_RTS;
	if (ibv_modify_qp(qp, &a, IBV_QP_STATE)) die("QP RTS");

	struct ibv_sge sg[CHAIN];
	struct ibv_send_wr wr[CHAIN], *bad;
	uint64_t flow = (uint64_t)q * 7919;          /* the next flow's copy; queue pairs start apart */
	for (int c = 0; c < CHAIN; c++) {
		sg[c] = (struct ibv_sge){ (uintptr_t)frame, (uint32_t)o.frame, mr->lkey };
		wr[c] = (struct ibv_send_wr){ .wr_id = c == CHAIN - 1 ? CHAIN : c, .sg_list = &sg[c], .num_sge = 1, .opcode = IBV_WR_SEND,
					      .send_flags = c == CHAIN - 1 ? IBV_SEND_SIGNALED : 0, .next = c < CHAIN - 1 ? &wr[c + 1] : NULL };
	}
	uint64_t n = 0;
	struct ibv_wc wc[16];
	for (size_t k = 0; k < nbursts; k++) {
		uint64_t mine = bursts[k].frames / o.qps + ((uint64_t)q < bursts[k].frames % o.qps);
		if (!mine) continue;
		/* paced: this queue pair's share spread evenly over the burst, in chains of about --pace-us */
		double per_frame = (double)(bursts[k].off - bursts[k].on) / mine;          /* ns */
		int pchain = o.pace_us > 0 ? (int)(o.pace_us * 1e3 / per_frame + 0.5) : CHAIN;
		if (pchain < 1) pchain = 1;
		if (pchain > CHAIN) pchain = CHAIN;
		while (synsus_clock_now() < bursts[k].on) ;
		uint64_t left = mine, outstanding = 0;       /* frames not yet posted / posted, not completed */
		while (left || outstanding) {
			if (left && o.pace_us > 0 && synsus_clock_now() < bursts[k].on + (uint64_t)((mine - left) * per_frame))
				;                                    /* paced: not yet due */
			else if (left && outstanding + CHAIN <= DEPTH) {
				int c = left < (uint64_t)pchain ? (int)left : pchain;
				for (int i = 0; i < c; i++)
					sg[i].addr = (uintptr_t)(frame + ((uint64_t)bursts[k].dst * (uint64_t)o.flows + flow++ % (uint64_t)o.flows) * SLOT);
				wr[c - 1].send_flags = IBV_SEND_SIGNALED;
				wr[c - 1].next = NULL;
				wr[c - 1].wr_id = (uint64_t)c;
				if (ibv_post_send(qp, wr, &bad)) die("ibv_post_send");
				wr[c - 1].send_flags = c == CHAIN ? IBV_SEND_SIGNALED : 0;
				wr[c - 1].next = c < CHAIN ? &wr[c] : NULL;
				wr[c - 1].wr_id = (uint64_t)(c - 1);
				left -= c;
				outstanding += c;
				n += c;
			}
			int got = ibv_poll_cq(cq, 16, wc);
			for (int i = 0; i < got; i++) {
				if (wc[i].status != IBV_WC_SUCCESS) { fprintf(stderr, "send: %s\n", ibv_wc_status_str(wc[i].status)); exit(1); }
				outstanding -= wc[i].wr_id ? wc[i].wr_id : CHAIN;
			}
		}
		/* how much later than its scheduled end the burst's last frame completed */
		uint64_t now = synsus_clock_now(), span = now > bursts[k].off ? now - bursts[k].off : 0;
		span_sum[q] += span; span_n[q]++;
		if (span > span_max[q]) span_max[q] = span;
		sent_frames[q] = n;
	}
	sent_frames[q] = n;
	return NULL;
}

int main(int argc, char **argv)
{
	static const struct option lo[] = {
		{ "ibdev", 1, 0, 'd' }, { "ibport", 1, 0, 'p' }, { "dst-mac", 1, 0, 'D' }, { "src-mac", 1, 0, 'S' },
		{ "frame", 1, 0, 'f' }, { "burst-us", 1, 0, 'b' }, { "gap-us", 1, 0, 'g' }, { "exp", 0, 0, 'e' },
		{ "seed", 1, 0, 'r' }, { "seconds", 1, 0, 's' }, { "start-phc", 1, 0, 'A' }, { "start-in-ms", 1, 0, 'a' },
		{ "flows", 1, 0, 'F' }, { "pace-us", 1, 0, 'G' }, { "ifname", 1, 0, 'N' }, { "dur-cdf", 1, 0, 'U' }, { "rate-cdf", 1, 0, 'V' },
		{ "burst-bytes", 1, 0, 'B' }, { "bytes-cdf", 1, 0, 'Y' }, { "qps", 1, 0, 'q' }, { "cores", 1, 0, 'c' }, { "phc", 1, 0, 'P' }, { "rate-gbps", 1, 0, 'R' }, { "print-phc", 0, 0, 'T' },
		{ "trace", 1, 0, 'X' }, { "trace-peak", 0, 0, 'K' }, { 0 } };
	int c, print_phc = 0;
	char *tok;
	while ((c = getopt_long(argc, argv, "", lo, NULL)) != -1) {
		switch (c) {
		case 'd': o.ibdev = optarg; break;
		case 'p': o.ibport = atoi(optarg); break;
		case 'D': for (tok = strtok(optarg, ","); tok && o.ndst < MAXD; tok = strtok(NULL, ",")) o.dst[o.ndst++] = mac(tok); break;
		case 'S': o.src = mac(optarg); break;
		case 'f': o.frame = atoi(optarg); break;
		case 'b': o.burst_us = atof(optarg); break;
		case 'g': o.gap_us = atof(optarg); break;
		case 'e': o.exp = 1; break;
		case 'r': o.seed = strtoull(optarg, NULL, 0); break;
		case 's': o.seconds = atof(optarg); break;
		case 'A': o.start_phc = strtoull(optarg, NULL, 0); break;
		case 'a': o.start_in_ms = atof(optarg); break;
		case 'q': o.qps = atoi(optarg); break;
		case 'F': o.flows = atoi(optarg); break;
		case 'G': o.pace_us = atof(optarg); break;
		case 'N': o.ifname = optarg; break;
		case 'U': o.dur_cdf = optarg; break;
		case 'V': o.rate_cdf = optarg; break;
		case 'B': o.burst_bytes = atof(optarg); break;
		case 'Y': o.bytes_cdf = optarg; break;
		case 'c': { int i = 0; for (tok = strtok(optarg, ","); tok && i < MAXQ; tok = strtok(NULL, ",")) o.cpu[i++] = atoi(tok); break; }
		case 'P': o.phc = optarg; break;
		case 'R': o.rate_gbps = atof(optarg); break;
		case 'T': print_phc = 1; break;
		case 'X': o.trace = optarg; break;
		case 'K': o.trace_peak = 1; break;
		default: fprintf(stderr, "see the header of xburst.c\n"); return 2;
		}
	}
	if (print_phc && o.phc) {
		synsus_clock_open(o.phc);
		printf("%" PRIu64 "\n", synsus_clock_now());
		return 0;
	}
	if (!o.ibdev == !o.ifname || !o.ndst || !o.src || (!o.dur_cdf && !o.trace && o.burst_us <= 0) || o.gap_us < 0 || !o.dur_cdf != !o.rate_cdf || o.seconds <= 0 || o.qps < 1 || o.qps > MAXQ || o.flows < 1 || o.flows > 4096 ||
	    o.frame < 64 || o.frame > 4096 || !o.phc) {
		fprintf(stderr, "needs --ibdev or --ifname, --dst-mac --src-mac --burst-us --gap-us --seconds --phc; 64 <= --frame <= 4096\n");
		return 2;
	}
	synsus_clock_open(o.phc);
	static volatile sig_atomic_t stop;
	pthread_t clk;
	pthread_create(&clk, NULL, synsus_clock_thread, (void *)&stop);

	size_t fbytes = (size_t)o.ndst * (size_t)o.flows * SLOT;     /* --flows copies a destination */
	frame = mmap(NULL, fbytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (o.ibdev) {
		struct ibv_device **l = ibv_get_device_list(NULL);
		for (int i = 0; l && l[i]; i++)
			if (!strcmp(ibv_get_device_name(l[i]), o.ibdev)) ctx = ibv_open_device(l[i]);
		if (!ctx) die(o.ibdev);
		pd = ibv_alloc_pd(ctx);
		mr = ibv_reg_mr(pd, frame, fbytes, IBV_ACCESS_LOCAL_WRITE);
		if (!pd || !mr) die("ibv_reg_mr");
	}
	/* Ethernet, IPv4 (no options), UDP to port 9: a frame no host keeps */
	for (int i = 0; i < 6; i++) { frame[i] = (uint8_t)(o.dst[0] >> (40 - 8 * i)); frame[6 + i] = (uint8_t)(o.src >> (40 - 8 * i)); }
	frame[12] = 0x08; frame[13] = 0x00;
	uint16_t iplen = (uint16_t)(o.frame - 14), udplen = (uint16_t)(o.frame - 34);
	uint8_t *ip = frame + 14;
	ip[0] = 0x45; ip[2] = iplen >> 8; ip[3] = iplen & 0xff; ip[6] = 0x40; ip[8] = 64; ip[9] = 17;
	ip[12] = 10; ip[13] = 99; ip[15] = 1; ip[16] = 10; ip[17] = 99; ip[19] = 2;
	uint32_t sum = 0;
	for (int i = 0; i < 20; i += 2) sum += (uint32_t)(ip[i] << 8 | ip[i + 1]);
	while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
	ip[10] = (uint8_t)(~sum >> 8); ip[11] = (uint8_t)~sum;
	uint8_t *udp = ip + 20;
	udp[0] = 0x27; udp[1] = 0x0f; udp[2] = 0x00; udp[3] = 0x09; udp[4] = udplen >> 8; udp[5] = udplen & 0xff;
	/* the flows: source ports 10000.. (UDP checksum 0 = none, so nothing else changes) */
	for (int f = 0; f < o.flows; f++) {
		uint8_t *c = frame + (size_t)f * SLOT;
		if (f) memcpy(c, frame, (size_t)o.frame);
		c[34] = (uint8_t)((10000 + f) >> 8); c[35] = (uint8_t)(10000 + f);
	}
	for (int d = 1; d < o.ndst; d++)          /* the other destinations: the same flows, another MAC */
		for (int f = 0; f < o.flows; f++) {
			uint8_t *c = frame + ((size_t)d * (size_t)o.flows + (size_t)f) * SLOT;
			memcpy(c, frame + (size_t)f * SLOT, (size_t)o.frame);
			for (int i = 0; i < 6; i++) c[i] = (uint8_t)(o.dst[d] >> (40 - 8 * i));
		}

	t_start = o.start_phc ? o.start_phc : synsus_clock_now() + (uint64_t)(o.start_in_ms * 1e6);
	t_end = t_start + (uint64_t)(o.seconds * 1e9);
	rng_state = 0x9e3779b97f4a7c15ull ^ o.seed;
	size_t cap = o.trace ? (size_t)(o.seconds * 2000 + 1024) : o.dur_cdf ? (size_t)(o.seconds * 2000 + 1024)
	                       : (size_t)(o.seconds * 1e6 / (o.burst_us + (o.exp ? o.gap_us / 8 : o.gap_us)) + 1024);
	bursts = calloc(cap, sizeof *bursts);
	double t = (double)t_start, on_ns = 0;
	double *peak = NULL;
	if (o.trace) {
		FILE *tf = fopen(o.trace, "r");
		if (!tf) { perror(o.trace); return 1; }
		peak = calloc(cap, sizeof *peak);
		char line[256];
		while (fgets(line, sizeof line, tf) && nbursts < cap) {
			uint64_t off, dur, pb;
			int port = 0;
			if (line[0] == '#' || sscanf(line, "%" SCNu64 " %" SCNu64 " %" SCNu64 " %d", &off, &dur, &pb, &port) < 3) continue;
			if (t_start + off >= t_end) break;
			bursts[nbursts].on = t_start + off;
			bursts[nbursts].off = t_start + off + dur;
			peak[nbursts] = (double)pb;
			bursts[nbursts].dst = port % o.ndst;
			on_ns += dur;
			nbursts++;
		}
		fclose(tf);
	} else if (o.dur_cdf) {
		parse_cdf(o.dur_cdf, &dur_cdf);
		parse_cdf(o.rate_cdf, &rate_cdf);
		double sec_end = (double)t_start, rate = 0, free_at = (double)t_start;
		t = (double)t_start;
		while (nbursts < cap) {
			if (t >= sec_end) { t = sec_end; rate = draw_rate(); sec_end += 1e9; }  /* a new second, a new rate */
			double next = t + (rate > 0 ? -log(uni()) / rate * 1e9 : 2e9);
			if (next >= sec_end) { t = sec_end; continue; }    /* memoryless: restart at the boundary */
			t = next;
			if (t >= (double)t_end) break;
			double on = t > free_at ? t : free_at, d = draw_dur_ns();
			if (on >= (double)t_end) break;
			bursts[nbursts].on = (uint64_t)on;
			bursts[nbursts].off = (uint64_t)(on + d);
			free_at = on + d;
			on_ns += d;
			nbursts++;
		}
	} else {
		while (t < (double)t_end && nbursts < cap) {
			bursts[nbursts].on = (uint64_t)t;
			bursts[nbursts].off = (uint64_t)(t + o.burst_us * 1e3);
			t += o.burst_us * 1e3 + next_gap_ns();
			on_ns += o.burst_us * 1e3;
			nbursts++;
		}
	}
	double on_s = on_ns / 1e9;
	/* a burst's frames: its wire bytes (the frame + FCS 4 + preamble/SFD 8 + inter-frame gap 12) */
	if (o.bytes_cdf) {
		parse_cdf(o.bytes_cdf, &bytes_cdf);
		rng_state = 0x2545f4914f6cdd1dull ^ o.seed;          /* the byte draws' own stream */
	}
	for (size_t k = 0; k < nbursts; k++) {
		double bytes = o.trace && o.trace_peak ? peak[k] : o.bytes_cdf ? draw_lin(&bytes_cdf) : o.burst_bytes > 0 ? o.burst_bytes
		             : (bursts[k].off - bursts[k].on) * o.rate_gbps / 8;
		bursts[k].frames = (uint64_t)(bytes / (o.frame + 24) + 0.5);
		if (!bursts[k].frames) bursts[k].frames = 1;
		budget_sum += bursts[k].frames;
	}
	fprintf(stderr, "xburst: %zu bursts (%s), %.2f %% of the time, %d-B frames to %012" PRIx64 "%s, start PHC %" PRIu64 " (%.3f s from now), %d queue pairs\n",
		nbursts, o.trace ? o.trace : o.dur_cdf ? "random: --rate-cdf / --dur-cdf" : o.exp ? "exponential gaps" : "periodic", 100 * on_s / o.seconds,
		o.frame, o.dst[0], o.ndst > 1 ? " and more (one a burst, by the trace)" : "", t_start, (t_start - synsus_clock_now()) / 1e9, o.qps);
	for (size_t k = 0; k < nbursts; k++)
		printf("BURST %" PRIu64 " %" PRIu64 " %" PRIu64 " %d\n", bursts[k].on, bursts[k].off, bursts[k].frames, bursts[k].dst);
	fflush(stdout);
	pthread_t th[MAXQ];
	for (int q = 0; q < o.qps; q++) pthread_create(&th[q], NULL, o.ifname ? sender_packet : sender, (void *)(intptr_t)q);
	uint64_t last = 0;
	for (uint64_t s = t_start + 1000000000ull; s <= t_end + 1000000000ull; s += 1000000000ull) {
		while (synsus_clock_now() < s) usleep(1000);
		uint64_t n = 0;
		for (int q = 0; q < o.qps; q++) n += sent_frames[q];
		printf("SEC %.0f frames=%" PRIu64 " gbps=%.2f\n", (s - t_start) / 1e9, n - last, (n - last) * o.frame * 8 / 1e9);
		fflush(stdout);
		last = n;
	}
	uint64_t n = 0;
	for (int q = 0; q < o.qps; q++) { pthread_join(th[q], NULL); n += sent_frames[q]; }
	uint64_t ss = 0, sn = 0, sm = 0;
	for (int q = 0; q < o.qps; q++) { ss += span_sum[q]; sn += span_n[q]; if (span_max[q] > sm) sm = span_max[q]; }
	printf("SUMMARY bursts=%zu burst_us_mean=%.1f gap_us=%.1f exp=%d frame=%d frames_per_burst_mean=%.0f frames=%" PRIu64
	       " gbit=%.2f mean_gbps=%.3f duty=%.4f late_us_mean=%.1f late_us_max=%.1f\n",
	       nbursts, nbursts ? on_s * 1e6 / nbursts : 0, o.gap_us, o.exp, o.frame, nbursts ? (double)budget_sum / nbursts : 0, n, n * o.frame * 8 / 1e9, n * o.frame * 8 / 1e9 / o.seconds,
	       on_s / o.seconds, sn ? ss / 1e3 / sn : 0, sm / 1e3);
	stop = 1;
	return 0;
}
