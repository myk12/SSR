/* scar_dev.h - user space's handle on /dev/scarN (mqnic_app_scar.ko).
 *
 * The device gives three rings and the register page by mmap()
 * (kernel/scar_uapi.h); this is the thin layer every tool uses on top. A
 * process proposes the way Synsus's zero-copy path does: an entry into the
 * proposal ring, the producer index to the doorbell register. Decisions are
 * read the way the Waverunner baseline reads its log: a completion
 * descriptor says one more record has landed, then the record is read from
 * its slot (fpga/rtl/scar_packet.vh).
 */
#ifndef SCAR_DEV_H
#define SCAR_DEV_H

#include <stdint.h>
#include <stddef.h>

#include "scar_regs.h"
#include "scar_uapi.h"

struct scar_dev {
	int fd;
	char path[64];
	struct scar_info info;
	volatile uint32_t *regs;
	uint8_t *prop;                  /* 2^prop_depth_log2 x 2 KiB */
	const volatile uint8_t *rec;    /* the record ring: 2^rec_depth_log2 slots of rec_bytes */
	const volatile uint8_t *cpl;    /* 2^cpl_depth_log2 x 64 B */
	unsigned n, value_bytes, rec_bytes, rec_depth_log2;   /* the run's, from the registers */
	uint64_t cpl_seq;               /* descriptors read = records read */
};

/* A record, decoded. */
struct scar_rec {
	uint8_t  kind, node, n, round;
	uint64_t inst;
	uint8_t  values, hb, locked, suspect, reason, group;
	uint32_t decide_ns, prop_ns;    /* PHC, ns field */
	const volatile uint8_t *slot0;  /* value slot k at slot0 + k * value-beats * 64 */
};

int  scar_open(struct scar_dev *d, const char *path);
void scar_close(struct scar_dev *d);
/* the run's sizes, after configure (or for a device configured by someone else) */
void scar_load_geometry(struct scar_dev *d);

static inline uint32_t scar_rd(struct scar_dev *d, uint32_t reg) { return d->regs[reg / 4]; }
static inline void scar_wr(struct scar_dev *d, uint32_t reg, uint32_t v) { d->regs[reg / 4] = v; }
uint64_t scar_rd64(struct scar_dev *d, uint32_t reg);
void     scar_wr64(struct scar_dev *d, uint32_t reg, uint64_t v);

/* The record ring's depth for a run of n processes and value_bytes: the
 * largest power of two of record slots that fits the driver's ring. */
unsigned scar_rec_depth_log2(const struct scar_dev *d, unsigned n, unsigned value_bytes);

/* Take the next record if it has landed: 1 and *r filled, else 0. */
int scar_rec_poll(struct scar_dev *d, struct scar_rec *r);

static inline const volatile uint8_t *scar_rec_value(const struct scar_dev *d, const struct scar_rec *r, unsigned k)
{
	return r->slot0 + (size_t)k * scar_vbeats(d->value_bytes) * 64;
}

static inline uint8_t *scar_prop_entry(struct scar_dev *d, uint32_t k)
{
	return d->prop + ((size_t)(k & ((1u << d->info.prop_depth_log2) - 1)) << 11);
}

#endif
