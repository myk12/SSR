/* wvr_dev.c - user space's handle on /dev/wvrN (wvr_dev.h). */
#define _GNU_SOURCE
#include "wvr_dev.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

static void *map(int fd, size_t bytes, uint64_t off)
{
	void *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, (off_t)off);
	return p == MAP_FAILED ? NULL : p;
}

int wvr_open(struct wvr_dev *d, const char *path)
{
	memset(d, 0, sizeof(*d));
	snprintf(d->path, sizeof(d->path), "%s", path);
	d->fd = open(path, O_RDWR);
	if (d->fd < 0)
		return -errno;
	if (ioctl(d->fd, WVR_IOC_GET_INFO, &d->info) < 0)
		return -errno;
	d->regs = map(d->fd, 4096, WVR_MMAP_REGS);
	d->prop = map(d->fd, d->info.prop_ring_bytes, WVR_MMAP_PROP_RING);
	d->log  = map(d->fd, d->info.log_ring_bytes, WVR_MMAP_LOG_RING);
	d->cpl  = map(d->fd, d->info.cpl_ring_bytes, WVR_MMAP_CPL_RING);
	if (!d->regs || !d->prop || !d->log || !d->cpl)
		return -ENOMEM;
	if (wvr_rd(d, WVR_REG_TYPE) != WVR_RB_TYPE || wvr_rd(d, WVR_REG_VERSION) != WVR_RB_VERSION)
		return -ENODEV;
	d->msg_bytes = 64 * wvr_msg_beats(wvr_rd(d, WVR_REG_OP_BYTES));
	return 0;
}

void wvr_close(struct wvr_dev *d)
{
	if (d->regs) munmap((void *)d->regs, 4096);
	if (d->prop) munmap(d->prop, d->info.prop_ring_bytes);
	if (d->log)  munmap((void *)d->log, d->info.log_ring_bytes);
	if (d->cpl)  munmap((void *)d->cpl, d->info.cpl_ring_bytes);
	if (d->fd >= 0) close(d->fd);
	memset(d, 0, sizeof(*d));
	d->fd = -1;
}

uint64_t wvr_rd64(struct wvr_dev *d, uint32_t reg)
{
	uint32_t lo = wvr_rd(d, reg);
	return lo | ((uint64_t)wvr_rd(d, reg + 4) << 32);
}

void wvr_wr64(struct wvr_dev *d, uint32_t reg, uint64_t v)
{
	wvr_wr(d, reg, (uint32_t)v);
	wvr_wr(d, reg + 4, (uint32_t)(v >> 32));
}

/* /dev/wvrN -> /sys/class/misc/wvrN/device (the auxiliary device) -> its
 * parent, the PCI device -> ptp/ptpM -> /dev/ptpM */
int wvr_phc_path(const char *dev_path, char *out, size_t n)
{
	const char *name = strrchr(dev_path, '/');
	char p[PATH_MAX], real[PATH_MAX - 8];
	DIR *dir;
	struct dirent *e;

	snprintf(p, sizeof(p), "/sys/class/misc/%s/device/..", name ? name + 1 : dev_path);
	if (!realpath(p, real))
		return -errno;
	snprintf(p, sizeof(p), "%s/ptp", real);
	dir = opendir(p);
	if (!dir)
		return -errno;
	while ((e = readdir(dir)))
		if (!strncmp(e->d_name, "ptp", 3)) {
			snprintf(out, n, "/dev/%s", e->d_name);
			closedir(dir);
			return 0;
		}
	closedir(dir);
	return -ENOENT;
}

unsigned wvr_cpl_poll(struct wvr_dev *d)
{
	const volatile uint8_t *c = d->cpl + ((size_t)(d->cpl_seq & ((1u << d->info.cpl_depth_log2) - 1)) << 6);
	uint64_t seq = *(const volatile uint64_t *)(c + 8);
	uint32_t magic = *(const volatile uint32_t *)c;
	uint16_t count = *(const volatile uint16_t *)(c + 4);

	/* the descriptor is written after its messages have landed, in one write. Its seq is the
	 * MCDMA's 32-bit message counter (wvr_mcdma: {32'd0, seq_reg + n}): compare the low 32 bits
	 * and count on in 64. Comparing all 64 (until 2026-10-15) stopped the consumer for good at
	 * 2^32 messages - ten minutes at 95 % load (7.2 M messages/s): the host log filled, the
	 * leader's NIC stopped appending, and every later request was rejected */
	if (magic != WVR_CPL_MAGIC || count == 0 || (uint32_t)seq != (uint32_t)(d->msg_seq + count))
		return 0;
	__atomic_thread_fence(__ATOMIC_ACQUIRE);
	d->cpl_seq++;
	d->msg_seq += count;
	return count;
}

void wvr_msg_get(struct wvr_dev *d, uint64_t k, struct wvr_msg *m)
{
	const volatile uint8_t *s = d->log + (size_t)(k & ((1u << d->info.log_depth_log2) - 1)) * d->msg_bytes;
	uint64_t v = 0;

	m->type = s[WVR_OFF_TYPE];
	m->src = s[WVR_OFF_SRC];
	m->term = *(const volatile uint32_t *)(s + WVR_OFF_TERM);
	memcpy(&v, (const void *)(s + WVR_OFF_INDEX), 6);
	m->index = v;
	v = 0;
	memcpy(&v, (const void *)(s + WVR_OFF_COMMIT), 6);
	m->commit = v;
	m->fault = s[WVR_OFF_FAULT];
	m->op = s + WVR_HDR_BYTES;
}
