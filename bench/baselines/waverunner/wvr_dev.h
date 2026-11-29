/* wvr_dev.h - user space's handle on /dev/wvrN (mqnic_app_wvr.ko).
 *
 * The device gives three rings and the register page by mmap()
 * (kernel/wvr_uapi.h); this is the thin layer every tool uses on top. The
 * leader proposes the way Synsus's zero-copy path does: an entry into the
 * proposal ring, the producer index to the doorbell register. Every node
 * reads its user-space log the way the paper's software reads the MCDMA's
 * (4.1, 4.3): a completion descriptor says how many more messages have
 * landed, then the messages are read in order from their slots.
 */
#ifndef WVR_DEV_H
#define WVR_DEV_H

#include <stdint.h>
#include <stddef.h>

#include "wvr_regs.h"
#include "wvr_uapi.h"

struct wvr_dev {
	int fd;
	char path[64];
	struct wvr_info info;
	volatile uint32_t *regs;
	uint8_t *prop;                  /* 2^prop_depth_log2 x 2 KiB */
	const volatile uint8_t *log;    /* 2^log_depth_log2 x msg_bytes */
	const volatile uint8_t *cpl;    /* 2^cpl_depth_log2 x 64 B */
	unsigned msg_bytes;             /* the run's message slot: wvr_msg_beats(op) x 64 */
	/* the consumer's cursors on a cache line of their own (2026-10-14): wvr-bench's producer reads
	 * prop / info on every post, and with these two in the same line every consumer poll took the
	 * line away from it (the bug synsus_dev.h had until 2026-10-12, ~250 ns a post) */
	uint64_t cpl_seq __attribute__((aligned(64)));  /* descriptors read */
	uint64_t msg_seq;               /* messages made available by them */
};

/* A log message, decoded (fpga/rtl/wvr_packet.vh). */
struct wvr_msg {
	uint8_t  type, src;
	uint32_t term;
	uint64_t index;                 /* ENTRY: prevLogIndex (the entry is index + 1) */
	uint64_t commit;                /* ENTRY: the leader's commitIndex; COMMIT: commitIndex */
	uint8_t  fault;
	const volatile uint8_t *op;     /* ENTRY: the operation, in the log slot */
};

int  wvr_open(struct wvr_dev *d, const char *path);
void wvr_close(struct wvr_dev *d);

static inline uint32_t wvr_rd(struct wvr_dev *d, uint32_t reg) { return d->regs[reg / 4]; }
static inline void wvr_wr(struct wvr_dev *d, uint32_t reg, uint32_t v) { d->regs[reg / 4] = v; }
/* the retransmission buffer's beats: a build option since 2026-11-07 (E14's buffer study); rev 4 reads 0 */
static inline unsigned wvr_retx_beats(struct wvr_dev *d) { uint32_t b = wvr_rd(d, WVR_REG_RETX_BEATS); return b ? b : WVR_RETX_BEATS; }
uint64_t wvr_rd64(struct wvr_dev *d, uint32_t reg);
void     wvr_wr64(struct wvr_dev *d, uint32_t reg, uint64_t v);

/* The PHC of the NIC behind the device (/dev/ptpN), found through sysfs. */
int wvr_phc_path(const char *dev_path, char *out, size_t n);

/* Take the next completion descriptor if it has landed: returns how many more
 * messages are readable (0: none yet). */
unsigned wvr_cpl_poll(struct wvr_dev *d);

/* Decode message k (0, 1, ...) of the log. */
void wvr_msg_get(struct wvr_dev *d, uint64_t k, struct wvr_msg *m);

static inline uint8_t *wvr_prop_entry(struct wvr_dev *d, uint32_t k)
{
	return d->prop + ((size_t)(k & ((1u << d->info.prop_depth_log2) - 1)) << 11);
}

#endif
