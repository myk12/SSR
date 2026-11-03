/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * ssr_drv.h - what the four files of mqnic_app_ssr.ko share.
 *
 *   ssr_main.c      the module and the auxiliary driver: probe, identity, remove
 *   ssr_rings.c     the three rings in host memory and the registers that point
 *                   the NIC at them
 *   ssr_datapath.c  /dev/ssrN: write() / read() / poll() / mmap(), the poller
 *   ssr_control.c   the ioctls and the sysfs attributes: the core's registers
 *                   on behalf of user space
 *
 * The device structure, the register accessors and the ring addressing live
 * here because every file needs them; nothing else does.
 */
#ifndef SSR_DRV_H
#define SSR_DRV_H

#include <linux/cdev.h>
#include <linux/device.h>
#include <linux/dma-mapping.h>
#include <linux/io.h>
#include <linux/mutex.h>
#include <linux/wait.h>
/* moved to linux/ in 6.12 (and the asm/ one removed); the GPU servers run 6.18 */
#if __has_include(<linux/unaligned.h>)
#include <linux/unaligned.h>
#else
#include <asm/unaligned.h>
#endif

#include "mqnic.h"
#include "ssr_regs.h"
#include <linux/kref.h>
#include <linux/rwsem.h>
#include "ssr_uapi.h"

#define DRV_NAME "mqnic_app_ssr"
#define SSR_MAX_DEVICES 16

/* The proposal ring is allocated at its largest once (1024 x 1 KiB) and
 * CONFIGURE sets how much of it is in use (ssrd): the NIC's 32 slots, the D+1
 * rounds an entry waits for its decision in (local delivery: it is the host's
 * until then, docs/local_delivery.md) and two rounds of queue. 128 fragments a
 * round at D = 3 is 800 (docs/rev104.md 2.3 had 256: two rounds plus the slots). */
#define SSR_PROP_DEPTH_LOG2_MAX 10
/* MiB of contiguous memory for the payload ring, allocated at probe and cut
 * by every CONFIGURE (ssr_main.c's module parameter). */
extern unsigned int ssr_pay_ring_mib;

/*
 * LIFETIME. The auxiliary device can be removed under an open /dev/ssrN at
 * any time: mqnic-fw -b (a hot reload of the bitstream) removes and re-probes
 * the NIC with ssrd and a bench still running. On 2026-10-04 that was a
 * general protection fault in the first close() after the reload (the cdev
 * and this struct had been freed under the file) and a host that had to be
 * rebooted. So:
 *   - the struct and the ring pages live until the last file closes (ref);
 *   - remove() marks the device dead, wakes every sleeper, waits for the
 *     file operations in flight (life), takes the hardware and the DMA
 *     mappings away while the device is still there, and leaves the pages
 *     to the last put: a process with the rings mapped keeps reading memory
 *     that is still its own, and sees ENODEV on every call;
 *   - the cdev is allocated on its own (cdev_alloc), so the file's final
 *     cdev_put touches nothing of ours.
 */
struct mqnic_app_ssr {
	struct device *dev;
	struct mqnic_dev *mdev;
	struct device *dma_dev;
	struct kref ref;            /* the driver's own, plus one per open file */
	struct rw_semaphore life;   /* read: a file operation; write: remove() */
	bool dead;                  /* set by remove(); every file operation then fails ENODEV */

	void __iomem *app_hw_addr;
	resource_size_t app_hw_size;
	struct mqnic_reg_block *app_rb_list;
	struct mqnic_reg_block *ssr_rb;

	struct mutex lock;          /* the register page */

	/* identity and geometry, read from the bitstream (ssr_main.c) */
	struct ssr_info info;

	/* the rings (ssr_rings.c): plain pages, mapped for DMA while the
	 * device is there, mapped into processes by pfn */
	void *prop_ring;
	dma_addr_t prop_dma;
	struct page *prop_page;
	void *pay_ring;
	dma_addr_t pay_dma;
	struct page *pay_page;
	bool pay_contig;            /* from alloc_contig_range() rather than the buddy allocator */
	void *ver_ring;
	dma_addr_t ver_dma;
	struct page *ver_page;
	/* the outcome ring (ssr_uapi.h): one page, host memory only, written by
	 * SSR_IOC_POST_OUTCOME under lock */
	struct page *out_page;
	struct ssr_outcome *out_ring;
	u64 out_next;               /* the seq the next posted outcome gets */
	bool rings_mapped;          /* the DMA mappings exist (dropped at remove) */

	/* the character device and the kernel-mediated path (ssr_datapath.c) */
	int minor;
	struct cdev *cdev;          /* cdev_alloc(): freed by its own kobject, after the last close */
	struct device *cdev_dev;
	/* The writer's fields and the reader's / poller's fields on cache lines of
	 * their own: side by side, the spinning poller (poll_us = 0) kept pulling
	 * the line write() takes the lock in and updates producer on, and write()
	 * cost 0.56 us instead of 0.47 (p50), enough to saturate the single writer
	 * at 70 % of 8000/16 instead of 80 % (2026-10-07). */
	struct mutex prop_lock ____cacheline_aligned_in_smp;     /* write(): one producer */
	u32 producer;               /* our copy of PROP_PRODUCER */
	bool producer_stale;        /* the proposal ring was mmap()ed: a zero-copy process may
	                             * have rung the doorbell, re-read PROP_PRODUCER once */
	u32 tx_mode;                /* SSR_TX_MODE_*: SSR_IOC_SET_TX_MODE, LAZY after probe */
	u32 rx_batch;               /* most rounds one read() returns: SSR_IOC_SET_RX_BATCH; 0 (= 1) after probe */
	/* Local delivery: every entry below own_free is the writer's again - its
	 * round was decided and read() handed it over (or copied it into an
	 * event's delivery). Advanced by read(), read by write(): a line of its own. */
	u32 own_free ____cacheline_aligned_in_smp;
	struct mutex read_lock ____cacheline_aligned_in_smp;     /* read(): one cursor */
	u64 next_seq;               /* the record read() waits for */
	u64 out_read;               /* the outcome read() hands over next */
	u64 woken_seq;              /* the last seq the poller woke readers for */
	wait_queue_head_t wq;
	/* The poller runs only while someone waits on wq (read(), poll()/epoll)
	 * or was about to within POLLER_LINGER of poll_kick; otherwise it sleeps
	 * here (ssr_datapath.c, the poller). */
	wait_queue_head_t poller_wq ____cacheline_aligned_in_smp;
	unsigned long poll_kick;    /* jiffies: the last read()/poll() that may wait */
	struct task_struct *poller;
};

/* ---- registers. Callers hold ssr->lock unless they own the register. ---- */

static inline u32 ssr_readl(struct mqnic_app_ssr *ssr, u32 reg)
{
	return ioread32(ssr->ssr_rb->regs + reg);
}

static inline void ssr_writel(struct mqnic_app_ssr *ssr, u32 reg, u32 value)
{
	iowrite32(value, ssr->ssr_rb->regs + reg);
}

static inline u64 ssr_readq_pair(struct mqnic_app_ssr *ssr, u32 lo_reg)
{
	u32 lo = ssr_readl(ssr, lo_reg);
	u32 hi = ssr_readl(ssr, lo_reg + 4);
	return ((u64)hi << 32) | lo;
}

/* ---- ring addressing (rtl/ssr_verdict.vh, WHERE THE PAGES ARE): a record by seq, a page by (round, node, frag) ---- */

static inline u8 *ssr_record_ptr(struct mqnic_app_ssr *ssr, u64 seq)
{
	u64 mask = (1ULL << ssr->info.ver_depth_log2) - 1;
	return (u8 *)ssr->ver_ring + (seq & mask) * SSR_VERDICT_RECORD_BYTES;
}

static inline u8 *ssr_page_ptr(struct mqnic_app_ssr *ssr, u64 round_id, u32 node, u32 frag)
{
	u64 slot = round_id & ((1ULL << ssr->info.pay_depth_log2) - 1);
	u64 region = (slot * ssr->info.node_count + node) << ssr->info.region_shift;
	return (u8 *)ssr->pay_ring + region + ((u64)frag << SSR_PAGE_SHIFT);
}

static inline u8 *ssr_prop_entry(struct mqnic_app_ssr *ssr, u32 idx)
{
	return (u8 *)ssr->prop_ring + (size_t)(idx & ((1u << ssr->info.prop_depth_log2) - 1)) * ssr->info.page_bytes;
}
static inline u64 ssr_record_seq(const u8 *rec)
{
	return get_unaligned_be64(rec + SSR_VERDICT_OFF_SEQ);
}

/* ---- ssr_main.c ---- */
int ssr_read_identity(struct mqnic_app_ssr *ssr);

/* ---- ssr_rings.c ---- */
int ssr_rings_alloc(struct mqnic_app_ssr *ssr);
void ssr_rings_unmap(struct mqnic_app_ssr *ssr);       /* the DMA mappings; the device must still be there */
void ssr_rings_free_pages(struct mqnic_app_ssr *ssr);  /* the memory; nothing mapped may remain */
void ssr_rings_free(struct mqnic_app_ssr *ssr);        /* both, for a device that is still there */
void ssr_last_put(struct kref *ref);
void ssr_rings_hw_setup(struct mqnic_app_ssr *ssr);
int ssr_core_stop(struct mqnic_app_ssr *ssr);          /* enable off, wait for the run to end; ssr->lock held */
void ssr_rings_hw_teardown(struct mqnic_app_ssr *ssr);
bool ssr_record_ready(struct mqnic_app_ssr *ssr);
bool ssr_record_due(struct mqnic_app_ssr *ssr);    /* ready, or lapped */
bool ssr_outcome_due(struct mqnic_app_ssr *ssr);   /* read()'s next outcome is there (or lapped) */
int ssr_outcome_post(struct mqnic_app_ssr *ssr, const struct ssr_outcome *o);

/* ---- ssr_datapath.c ---- */
int ssr_datapath_module_init(void);
void ssr_datapath_module_exit(void);
int ssr_datapath_add(struct mqnic_app_ssr *ssr);
void ssr_datapath_remove(struct mqnic_app_ssr *ssr);
/* after a flush the NIC's indices jumped; follow them (caller holds prop_lock + lock) */
void ssr_datapath_follow_producer(struct mqnic_app_ssr *ssr);
/* read() continues from the hardware's next seq */
void ssr_datapath_reset_cursor(struct mqnic_app_ssr *ssr);

/* ---- ssr_control.c ---- */
long ssr_ioctl(struct file *file, unsigned int cmd, unsigned long arg);
extern const struct attribute_group ssr_attr_group;

#endif /* SSR_DRV_H */
