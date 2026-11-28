/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * nicmeas - drives the nicmeas bitstream (../DESIGN.md): the measured flow or a
 * load flow from one card, and the receiving card's records and counters.
 *
 *   nicmeas --if IFACE | --bdf BDF --dst-mac MAC [--role meas|load] [--port 0|1] [--flow F]
 *           [--len BYTES] [--period-ns NS | --gbps G] [--jitter-ns NS] [--burst N]
 *           [--count N | --seconds S] [--delay-s S] [--drain-ms MS]
 *           [--src-mac MAC] [--src-ip A] [--dst-ip A] [--rx-port P] [--sample-log2 K] [--out FILE.csv]
 *
 * IFACE names the card (any of its netdevs: the PCI function is found from
 * /sys/class/net/IFACE/device), or --bdf does when the netdevs sit in other
 * network namespaces; BAR 2 is mapped from sysfs (resource2), so no module is
 * needed beside mqnic, and root is.
 *
 * --role meas (the default): the measured flow, sent from --port to --dst-mac,
 *   which the switch delivers back to a port of the same card (--rx-port,
 *   default the other one), so every stamp is on one clock. The tool clears the
 *   card's counters and FIFO, prints READY, waits --delay-s (time for the load
 *   cards to start: they must start AFTER the clear, or their first frames
 *   would count as lost), sends for --seconds, waits --drain-ms for the last
 *   frames, and prints SUMMARY and one FLOW line for every flow seen on the
 *   receiving port. Every frame that comes back is a record of ten stamps;
 *   --out writes them raw (one CSV line a frame), and once a second the tool
 *   prints each segment's median, p99 and max.
 * --role load: a load flow from --port to --dst-mac at --gbps of wire rate
 *   (100 or more = back to back: the MAC's back-pressure sets line rate), or
 *   every --period-ns. No records; SUMMARY says what was sent.
 *
 * Loss, by where it happened (DESIGN.md section 5): in the switch SENT (the
 * sender's SUMMARY) - ARRIVED; in the receiving NIC ARRIVED - RECEIVED. LOST is
 * the sum of the receiver's seq gaps, which misses frames lost after the last
 * one received; SENT - RECEIVED does not.
 *
 * Reading a record is eleven register accesses (~1 us each through PCIe), so
 * the tool drains at most ~100k records/s; above that use --sample-log2 (the
 * card records one frame in 2^K) or the FIFO overflows (REC_DROP, printed).
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <inttypes.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "nm_regs.h"

static volatile uint32_t *bar;
static volatile sig_atomic_t stop;

static uint32_t rd(uint32_t a) { return bar[a / 4]; }
static void wr(uint32_t a, uint32_t v) { bar[a / 4] = v; }

static void on_signal(int s) { (void)s; stop = 1; }

static uint64_t mono_ns(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ull + ts.tv_nsec;
}

static void sleep_ns(uint64_t ns)
{
	struct timespec ts = { .tv_sec = ns / 1000000000ull, .tv_nsec = ns % 1000000000ull };

	while (nanosleep(&ts, &ts) && errno == EINTR && !stop)
		;
}

static int parse_mac(const char *s, uint8_t m[6])
{
	return sscanf(s, "%hhx:%hhx:%hhx:%hhx:%hhx:%hhx", &m[0], &m[1], &m[2], &m[3], &m[4], &m[5]) == 6 ? 0 : -1;
}

static int read_line(const char *path, char *buf, size_t n)
{
	FILE *f = fopen(path, "r");

	if (!f || !fgets(buf, n, f)) {
		if (f)
			fclose(f);
		return -1;
	}
	fclose(f);
	buf[strcspn(buf, "\n")] = 0;
	return 0;
}

/* ---- the frame template: Ethernet, IPv4 (checksum computed here), UDP with checksum 0 ---- */
static void build_template(uint8_t t[NM_TEMPLATE_LEN], const uint8_t dst[6], const uint8_t src[6],
			   struct in_addr sip, struct in_addr dip, unsigned flow, unsigned len)
{
	uint8_t *ip = t + 14, *udp = t + 34;
	uint32_t sum = 0;

	memset(t, 0, NM_TEMPLATE_LEN);
	memcpy(t, dst, 6);
	memcpy(t + 6, src, 6);
	t[12] = 0x08;
	t[13] = 0x00;
	ip[0] = 0x45;
	ip[2] = (len - 14) >> 8;
	ip[3] = (len - 14) & 0xff;
	ip[6] = 0x40;                       /* don't fragment */
	ip[8] = 64;
	ip[9] = 17;
	memcpy(ip + 12, &sip, 4);
	memcpy(ip + 16, &dip, 4);
	for (int k = 0; k < 20; k += 2)
		sum += (uint32_t)ip[k] << 8 | ip[k + 1];
	while (sum >> 16)
		sum = (sum & 0xffff) + (sum >> 16);
	sum = ~sum & 0xffff;
	ip[10] = sum >> 8;
	ip[11] = sum & 0xff;
	udp[0] = (5000 + flow) >> 8;        /* a source port a flow, for whoever looks at the frames */
	udp[1] = (5000 + flow) & 0xff;
	udp[2] = NM_UDP_PORT >> 8;
	udp[3] = NM_UDP_PORT & 0xff;
	udp[4] = (len - 34) >> 8;
	udp[5] = (len - 34) & 0xff;         /* checksum 0: the taps write into the payload on the way */
}

/* ---- the segments, between consecutive stamps of a record ---- */
static const char *seg_name[] = {
	"gen->sync_tx", "sync_tx->direct_tx", "direct_tx->mac_tx", "mac_tx->mac_rx",
	"mac_rx->direct_rx", "direct_rx->sync_rx", "sync_rx->if_rx", "total",
};
#define NSEG 8
#define WIN_MAX (1 << 20)
static int32_t *win[NSEG];
static size_t win_n;

static int cmp_i32(const void *a, const void *b)
{
	int32_t x = *(const int32_t *)a, y = *(const int32_t *)b;

	return (x > y) - (x < y);
}

static void report_meas(double t, unsigned rx_port, uint64_t no_tx)
{
	printf("[%7.1f s] sent %u rx %u records %zu rec_drop %u no_mac_tx %" PRIu64 "\n", t, rd(NM_SENT), rd(NM_RX),
	       win_n, rd(NM_REC_DROP), no_tx);
	for (unsigned f = 0; f < NM_FLOWS; f++) {
		uint32_t arr = rd(NM_FLOW_REG(rx_port, f, NM_FW_ARRIVED));
		if (arr)
			printf("    flow %2u  arrived %10u  received %10u  lost %10u  late %u\n", f, arr,
			       rd(NM_FLOW_REG(rx_port, f, NM_FW_RECEIVED)), rd(NM_FLOW_REG(rx_port, f, NM_FW_LOST)),
			       rd(NM_FLOW_REG(rx_port, f, NM_FW_LATE)));
	}
	if (win_n) {
		for (int s = 0; s < NSEG; s++) {
			qsort(win[s], win_n, sizeof(int32_t), cmp_i32);
			printf("    %-20s p50 %8d  p99 %8d  min %8d  max %8d ns\n", seg_name[s], win[s][win_n / 2],
			       win[s][(win_n * 99) / 100], win[s][0], win[s][win_n - 1]);
		}
	}
	fflush(stdout);
	win_n = 0;
}

static void usage(void)
{
	fprintf(stderr,
		"usage: nicmeas --if IFACE | --bdf BDF --dst-mac MAC [--role meas|load] [--port 0|1] [--flow F]\n"
		"               [--len BYTES] [--period-ns NS | --gbps G] [--jitter-ns NS] [--burst N]\n"
		"               [--count N | --seconds S] [--delay-s S] [--drain-ms MS]\n"
		"               [--src-mac MAC] [--src-ip A] [--dst-ip A] [--rx-port P] [--sample-log2 K] [--out FILE.csv]\n");
	exit(2);
}

int main(int argc, char **argv)
{
	const char *ifname = NULL, *bdf_s = NULL, *out_path = NULL, *dst_s = NULL, *src_s = NULL;
	const char *sip_s = "10.0.0.1", *dip_s = "10.0.0.2";
	unsigned port = 0, len = 1024, burst = 1, sample_log2 = 0, flow = 0, rx_port = UINT_MAX;
	int meas = 1;
	uint64_t period_ns = 10000, jitter_ns = 1000, count = 0, drain_ms = 10;
	double seconds = 10, gbps = 0, delay_s = 0;

	static const struct option opts[] = {
		{ "if", required_argument, 0, 'i' }, { "bdf", required_argument, 0, 'B' },
		{ "dst-mac", required_argument, 0, 'd' }, { "src-mac", required_argument, 0, 'S' },
		{ "src-ip", required_argument, 0, 'I' }, { "dst-ip", required_argument, 0, 'D' },
		{ "role", required_argument, 0, 'r' }, { "port", required_argument, 0, 'p' },
		{ "rx-port", required_argument, 0, 'R' }, { "flow", required_argument, 0, 'f' },
		{ "len", required_argument, 0, 'l' }, { "period-ns", required_argument, 0, 'P' },
		{ "gbps", required_argument, 0, 'g' }, { "jitter-ns", required_argument, 0, 'J' },
		{ "burst", required_argument, 0, 'b' }, { "count", required_argument, 0, 'c' },
		{ "seconds", required_argument, 0, 's' }, { "delay-s", required_argument, 0, 'w' },
		{ "drain-ms", required_argument, 0, 'm' }, { "sample-log2", required_argument, 0, 'k' },
		{ "out", required_argument, 0, 'o' }, { 0, 0, 0, 0 },
	};
	for (int c; (c = getopt_long(argc, argv, "", opts, NULL)) != -1;) {
		switch (c) {
		case 'i': ifname = optarg; break;
		case 'B': bdf_s = optarg; break;
		case 'd': dst_s = optarg; break;
		case 'S': src_s = optarg; break;
		case 'I': sip_s = optarg; break;
		case 'D': dip_s = optarg; break;
		case 'r': meas = !strcmp(optarg, "meas"); if (!meas && strcmp(optarg, "load")) usage(); break;
		case 'p': port = strtoul(optarg, NULL, 0); break;
		case 'R': rx_port = strtoul(optarg, NULL, 0); break;
		case 'f': flow = strtoul(optarg, NULL, 0); break;
		case 'l': len = strtoul(optarg, NULL, 0); break;
		case 'P': period_ns = strtoull(optarg, NULL, 0); break;
		case 'g': gbps = atof(optarg); break;
		case 'J': jitter_ns = strtoull(optarg, NULL, 0); break;
		case 'b': burst = strtoul(optarg, NULL, 0); break;
		case 'c': count = strtoull(optarg, NULL, 0); break;
		case 's': seconds = atof(optarg); break;
		case 'w': delay_s = atof(optarg); break;
		case 'm': drain_ms = strtoull(optarg, NULL, 0); break;
		case 'k': sample_log2 = strtoul(optarg, NULL, 0); break;
		case 'o': out_path = optarg; break;
		default: usage();
		}
	}
	if (rx_port == UINT_MAX)
		rx_port = 1 - port;
	if ((!ifname == !bdf_s) || !dst_s || port > 1 || rx_port > 1 || flow >= NM_FLOWS || len < NM_MIN_LEN ||
	    len > 9000 || burst < 1 || burst > 255 || sample_log2 > 31 || gbps < 0)
		usage();

	uint8_t dst[6], src[6], tpl[NM_TEMPLATE_LEN];
	struct in_addr sip, dip;
	char path[PATH_MAX], buf[PATH_MAX], bdf[64];
	if (parse_mac(dst_s, dst)) {
		fprintf(stderr, "bad --dst-mac %s\n", dst_s);
		return 2;
	}
	if (!src_s) {   /* the transmitting interface's own address is a good default; any will do */
		snprintf(path, sizeof path, "/sys/class/net/%s/address", ifname ? ifname : "");
		src_s = (!ifname || read_line(path, buf, sizeof buf)) ? "02:00:4e:4d:00:01" : buf;
	}
	if (parse_mac(src_s, src) || !inet_aton(sip_s, &sip) || !inet_aton(dip_s, &dip)) {
		fprintf(stderr, "bad --src-mac / --src-ip / --dst-ip\n");
		return 2;
	}

	/* the card: --bdf, or /sys/class/net/IF/device -> ../../../0000:ca:00.0 */
	if (bdf_s) {
		snprintf(bdf, sizeof bdf, "%.63s", bdf_s);
	} else {
		snprintf(path, sizeof path, "/sys/class/net/%s/device", ifname);
		ssize_t n = readlink(path, buf, sizeof buf - 1);
		if (n < 0) {
			fprintf(stderr, "%s: %s\n", path, strerror(errno));
			return 1;
		}
		buf[n] = 0;
		snprintf(bdf, sizeof bdf, "%.63s", strrchr(buf, '/') ? strrchr(buf, '/') + 1 : buf);
	}
	snprintf(path, sizeof path, "/sys/bus/pci/devices/%s/resource2", bdf);
	int fd = open(path, O_RDWR | O_SYNC);
	struct stat st;
	if (fd < 0 || fstat(fd, &st)) {
		fprintf(stderr, "%s: %s (root needed; a bitstream with BAR 2)\n", path, strerror(errno));
		return 1;
	}
	size_t map_len = 0x1000;   /* the registers end below 0x600 */
	bar = mmap(NULL, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (bar == MAP_FAILED) {
		fprintf(stderr, "mmap %s: %s\n", path, strerror(errno));
		return 1;
	}
	uint32_t id = rd(NM_ID);
	if (id != NM_ID_VALUE) {
		fprintf(stderr, "%s: BAR 2 id 0x%08x, not nicmeas (0x%08x): another bitstream?\n", bdf, id, NM_ID_VALUE);
		return 1;
	}
	if (meas && !(rd(NM_STATUS) & NM_STATUS_PTP_LOCKED)) {
		fprintf(stderr, "%s: the core's PTP clock is not locked (ptp_sync_locked = 0)\n", bdf);
		return 1;
	}
	if (meas && rd(NM_VERSION) >= 3 && !(rd(NM_STATUS) & NM_STATUS_CLEAN)) {
		fprintf(stderr, "%s: nm_clean_now has no clock yet (STATUS bit 1 = 0)\n", bdf);
		return 1;
	}
	uint32_t build = rd(NM_BUILD);
	printf("nicmeas on %s (%s): version %u, %u ports, %u interfaces, FIFO %u records\n", bdf, ifname ? ifname : "-",
	       rd(NM_VERSION), (build >> 16) & 0xff, (build >> 8) & 0xff, 1u << (build & 0xff));

	/* the rate: --gbps of the wire (the frame + FCS, preamble and gap), or --period-ns */
	uint32_t period = period_ns / NM_CORE_NS, jitter_mask = 0;
	if (gbps > 0)
		period = gbps >= 100 ? 0 : (uint32_t)((len + NM_WIRE_EXTRA) * 8.0 / gbps / NM_CORE_NS + 0.5);
	if (meas || gbps == 0)
		while (jitter_mask < jitter_ns / NM_CORE_NS && jitter_mask < 0x7fffffffu)
			jitter_mask = (jitter_mask << 1) | 1;

	FILE *out = NULL;
	if (out_path) {
		out = fopen(out_path, "w");
		if (!out) {
			perror(out_path);
			return 1;
		}
		fprintf(out, "# nicmeas %s role %s port %u rx_port %u flow %u len %u period_cycles %u jitter_mask %u"
			" burst %u sample_log2 %u dst %s\n", bdf, meas ? "meas" : "load", port, rx_port, flow, len, period,
			jitter_mask, burst, sample_log2, dst_s);
		fprintf(out, "seq,rx_if,flags,len,mac_tx_ok,bad,t_gen,t_sync_tx,t_direct_tx,t_mac_tx,t_mac_rx,"
			"t_direct_rx,t_sync_rx,t_if_rx\n");
	}
	for (int s = 0; s < NSEG; s++)
		win[s] = malloc(WIN_MAX * sizeof(int32_t));
	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);

	/* configure while off, clear, start */
	build_template(tpl, dst, src, sip, dip, flow, len);
	wr(NM_CTRL, 0);
	wr(NM_CTRL, NM_CTRL_CLEAR);
	for (int k = 0; k < 11; k++) {
		uint32_t v = 0;
		for (int b = 0; b < 4 && 4 * k + b < NM_TEMPLATE_LEN; b++)
			v |= (uint32_t)tpl[4 * k + b] << (8 * b);
		wr(NM_TEMPLATE(k), v);
	}
	wr(NM_PERIOD, period);
	wr(NM_JITTER, jitter_mask);
	wr(NM_BURST, burst);
	wr(NM_LEN, len);
	wr(NM_COUNT, (uint32_t)count);
	wr(NM_FLOW, flow);
	wr(NM_SAMPLE, sample_log2 ? (1u << sample_log2) - 1 : 0);
	printf("READY role %s flow %u\n", meas ? "meas" : "load", flow);
	fflush(stdout);
	if (delay_s > 0)
		sleep_ns((uint64_t)(delay_s * 1e9));
	uint32_t ctrl = NM_CTRL_ENABLE | (meas ? NM_CTRL_MEAS : 0) | port << NM_CTRL_PORT_SHIFT;
	wr(NM_CTRL, ctrl);
	if (period)
		printf("sending %u-B frames of flow %u from port %u to %s every %u ns (+0..%u ns), burst %u\n", len, flow,
		       port, dst_s, period * NM_CORE_NS, jitter_mask * NM_CORE_NS, burst);
	else
		printf("sending %u-B frames of flow %u from port %u to %s back to back\n", len, flow, port, dst_s);
	fflush(stdout);

	uint64_t t0 = mono_ns(), next_report = t0 + 1000000000ull, end = t0 + (uint64_t)(seconds * 1e9);
	uint64_t total = 0, no_tx = 0, stopped_at = 0;
	uint32_t w[NM_W_COUNT], last_sent = 0;
	for (;;) {
		uint64_t now = mono_ns();
		if (!stopped_at && (stop || (!count && now >= end) || (count && rd(NM_SENT) >= count))) {
			wr(NM_CTRL, ctrl & ~NM_CTRL_ENABLE);   /* the last frames are still on their way: drain */
			stopped_at = now;
		}
		if (stopped_at && now > stopped_at + drain_ms * 1000000ull)
			break;
		if (!meas) {
			if (now >= next_report) {
				uint32_t s = rd(NM_SENT);
				printf("[%7.1f s] sent %u (%.2f Gb/s of wire)\n", (now - t0) / 1e9, s,
				       (double)(uint32_t)(s - last_sent) * (len + NM_WIRE_EXTRA) * 8 / 1e9);
				fflush(stdout);
				last_sent = s;
				next_report += 1000000000ull;
			}
			sleep_ns(1000000);
			continue;
		}
		uint32_t level = rd(NM_REC_LEVEL);
		for (uint32_t r = 0; r < level; r++) {
			for (int k = 0; k < NM_W_COUNT; k++)
				w[k] = rd(NM_REC_W(k));
			wr(NM_REC_POP, 1);
			total++;
			if (out)
				fprintf(out, "%u,%u,%u,%u,%u,%u,%u,%u,%u,%u,%u,%u,%u,%u\n", w[NM_W_SEQ],
					NM_INFO_RX_IF(w[NM_W_INFO]), NM_INFO_FLAGS(w[NM_W_INFO]), NM_INFO_LEN(w[NM_W_INFO]),
					!!(w[NM_W_INFO] & NM_INFO_MAC_TX_OK), !!(w[NM_W_INFO] & NM_INFO_BAD),
					w[NM_W_GEN], w[NM_W_SYNC_TX], w[NM_W_DIRECT_TX], w[NM_W_MAC_TX], w[NM_W_MAC_RX],
					w[NM_W_DIRECT_RX], w[NM_W_SYNC_RX], w[NM_W_IF_RX]);
			if (!(w[NM_W_INFO] & NM_INFO_MAC_TX_OK)) {
				no_tx++;
				continue;
			}
			if (win_n < WIN_MAX) {
				for (int s = 0; s < NSEG - 1; s++)
					win[s][win_n] = (int32_t)(w[NM_W_GEN + s + 1] - w[NM_W_GEN + s]);
				win[NSEG - 1][win_n] = (int32_t)(w[NM_W_IF_RX] - w[NM_W_GEN]);
				win_n++;
			}
		}
		if (now >= next_report) {
			report_meas((now - t0) / 1e9, rx_port, no_tx);
			next_report += 1000000000ull;
		}
	}
	wr(NM_CTRL, 0);
	double el = (mono_ns() - t0) / 1e9;
	if (meas) {
		report_meas(el, rx_port, no_tx);
		printf("SUMMARY role=meas flow=%u sent=%u rx=%u records=%" PRIu64 " rec_drop=%u missed=%u cpl=%u"
		       " no_mac_tx=%" PRIu64 " seconds=%.3f\n", flow, rd(NM_SENT), rd(NM_RX), total, rd(NM_REC_DROP),
		       rd(NM_MISSED), rd(NM_CPL), no_tx, el);
		for (unsigned f = 0; f < NM_FLOWS; f++) {
			uint32_t c[4];
			for (int k = 0; k < 4; k++)
				c[k] = rd(NM_FLOW_REG(rx_port, f, k));
			if (c[0] | c[1] | c[2] | c[3])
				printf("FLOW port=%u flow=%u arrived=%u received=%u lost=%u late=%u\n", rx_port, f, c[0], c[1],
				       c[2], c[3]);
		}
	} else {
		printf("SUMMARY role=load flow=%u sent=%u missed=%u cpl=%u seconds=%.3f\n", flow, rd(NM_SENT),
		       rd(NM_MISSED), rd(NM_CPL), el);
	}
	if (out)
		fclose(out);
	return 0;
}
