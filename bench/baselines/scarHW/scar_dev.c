/* scar_dev.c - user space's handle on /dev/scarN (scar_dev.h). */
#define _GNU_SOURCE
#include "scar_dev.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

static void *map(int fd, size_t bytes, uint64_t off)
{
	void *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, (off_t)off);
	return p == MAP_FAILED ? NULL : p;
}

int scar_open(struct scar_dev *d, const char *path)
{
	memset(d, 0, sizeof(*d));
	snprintf(d->path, sizeof(d->path), "%s", path);
	d->fd = open(path, O_RDWR);
	if (d->fd < 0)
		return -errno;
	if (ioctl(d->fd, SCAR_IOC_GET_INFO, &d->info) < 0)
		return -errno;
	d->regs = map(d->fd, 4096, SCAR_MMAP_REGS);
	d->prop = map(d->fd, d->info.prop_ring_bytes, SCAR_MMAP_PROP_RING);
	d->rec  = map(d->fd, d->info.rec_ring_bytes, SCAR_MMAP_REC_RING);
	d->cpl  = map(d->fd, d->info.cpl_ring_bytes, SCAR_MMAP_CPL_RING);
	if (!d->regs || !d->prop || !d->rec || !d->cpl)
		return -ENOMEM;
	if (scar_rd(d, SCAR_REG_TYPE) != SCAR_RB_TYPE || scar_rd(d, SCAR_REG_VERSION) != SCAR_RB_VERSION)
		return -ENODEV;
	scar_load_geometry(d);
	return 0;
}

void scar_close(struct scar_dev *d)
{
	if (d->regs) munmap((void *)d->regs, 4096);
	if (d->prop) munmap(d->prop, d->info.prop_ring_bytes);
	if (d->rec)  munmap((void *)d->rec, d->info.rec_ring_bytes);
	if (d->cpl)  munmap((void *)d->cpl, d->info.cpl_ring_bytes);
	if (d->fd >= 0) close(d->fd);
	memset(d, 0, sizeof(*d));
	d->fd = -1;
}

void scar_load_geometry(struct scar_dev *d)
{
	d->n = (scar_rd(d, SCAR_REG_NODE) >> 8) & 0xff;
	d->value_bytes = scar_rd(d, SCAR_REG_VALUE_BYTES);
	d->rec_bytes = 64 * scar_rec_beats(d->n, d->value_bytes);
	d->rec_depth_log2 = scar_rd(d, SCAR_REG_REC_DEPTH);
}

uint64_t scar_rd64(struct scar_dev *d, uint32_t reg)
{
	uint32_t lo = scar_rd(d, reg);
	return lo | ((uint64_t)scar_rd(d, reg + 4) << 32);
}

void scar_wr64(struct scar_dev *d, uint32_t reg, uint64_t v)
{
	scar_wr(d, reg, (uint32_t)v);
	scar_wr(d, reg + 4, (uint32_t)(v >> 32));
}

unsigned scar_rec_depth_log2(const struct scar_dev *d, unsigned n, unsigned value_bytes)
{
	uint64_t slots = d->info.rec_ring_bytes / (64 * scar_rec_beats(n, value_bytes));
	unsigned k = 0;
	while ((2ull << k) <= slots && k < 20)
		k++;
	return k;
}

int scar_rec_poll(struct scar_dev *d, struct scar_rec *r)
{
	const volatile uint8_t *c = d->cpl + ((size_t)(d->cpl_seq & ((1u << d->info.cpl_depth_log2) - 1)) << 6);
	uint64_t seq = *(const volatile uint64_t *)(c + 8);
	uint32_t magic = *(const volatile uint32_t *)c;

	/* the descriptor is written after its record has landed, in one write */
	if (magic != SCAR_CPL_MAGIC || seq != d->cpl_seq + 1)
		return 0;
	__atomic_thread_fence(__ATOMIC_ACQUIRE);
	const volatile uint8_t *s = d->rec + (size_t)(d->cpl_seq & ((1u << d->rec_depth_log2) - 1)) * d->rec_bytes;
	r->kind = s[4];
	r->node = s[5];
	r->n = s[6];
	r->round = s[7];
	r->inst = *(const volatile uint64_t *)(s + 8);
	r->values = s[16];
	r->hb = s[17];
	r->locked = s[18];
	r->suspect = s[19];
	r->reason = s[20];
	r->group = s[22];
	r->decide_ns = *(const volatile uint32_t *)(s + 24);
	r->prop_ns = *(const volatile uint32_t *)(s + 32);
	r->slot0 = s + 64;
	d->cpl_seq++;
	return 1;
}
