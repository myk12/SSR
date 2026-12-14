/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * synsus_drv.h - what the four files of mqnic_app_synsus.ko share.
 *
 *   synsus_main.c      the module and the auxiliary driver: probe, identity, remove
 *   synsus_rings.c     the three rings in host memory and the registers that point
 *                      the NIC at them
 *   synsus_datapath.c  /dev/synsusN: write() / read() / poll() / mmap(), the poller
 *   synsus_control.c   the ioctls and the sysfs attributes: the core's registers
 *                      on behalf of user space
 *
 * The device structure, the register accessors and the ring addressing live
 * here because every file needs them; nothing else does.
 */
#ifndef SYNSUS_DRV_H
#define SYNSUS_DRV_H

#include <linux/cdev.h>
#include <linux/device.h>
#include <linux/dma-mapping.h>
#include <linux/io.h>
#include <linux/kref.h>
#include <linux/mutex.h>
#include <linux/rwsem.h>
#include <linux/wait.h>
/* moved to linux/ in 6.12, and the asm/ one removed */
#if __has_include(<linux/unaligned.h>)
#include <linux/unaligned.h>
#else
#include <asm/unaligned.h>
#endif

#include "mqnic.h"
#include "synsus_regs.h"
#include "synsus_uapi.h"

#define DRV_NAME "mqnic_app_synsus"
#define SYNSUS_MAX_DEVICES 16

/* The proposal ring is allocated at its largest once (1024 x 1 KiB) and
 * CONFIGURE sets how much of it is in use: the NIC's slots, the D+1 rounds an
 * entry waits for its decision in (local delivery: it is the host's until
 * then) and two rounds of queue. 128 fragments a round at D = 3 is 800. */
#define SYNSUS_PROP_DEPTH_LOG2_MAX 10
/* MiB of contiguous memory for the payload ring, allocated at probe and cut
 * by every CONFIGURE (synsus_main.c's module parameter). */
extern unsigned int synsus_pay_ring_mib;

/* One ring in host memory: plain pages, mapped for DMA while the device is
 * there, mapped into processes by pfn (synsus_rings.c). */
struct synsus_ring {
	struct page *page;
	void *cpu;
	dma_addr_t dma;
	u64 bytes;
	bool contig;                /* from alloc_contig_range() rather than the buddy allocator */
	bool mapped;                /* dma is valid (until remove) */
};

/*
 * LIFETIME. The auxiliary device can be removed under an open /dev/synsusN at
 * any time: a hot reload of the bitstream removes and re-probes the NIC with
 * the control plane and applications still running. So:
 *   - the struct and the ring pages live until the last file closes (ref);
 *   - remove() marks the device dead, wakes every sleeper, waits for the
 *     file operations in flight (life), unmaps the register page from every
 *     process, takes the hardware and the DMA mappings away while the device
 *     is still there, and leaves the pages to the last put: a process with
 *     the rings mapped keeps reading memory that is still its own, and sees
 *     ENODEV on every call;
 *   - the cdev is allocated on its own (cdev_alloc), so the file's final
 *     cdev_put touches nothing of ours.
 */
struct mqnic_app_synsus {
	struct device *dev;
	struct mqnic_dev *mdev;
	struct device *dma_dev;
	struct kref ref;            /* the driver's own, plus one per open file */
	struct rw_semaphore life;   /* read: a file operation; write: remove() */
	bool dead;                  /* set by remove(); every file operation then fails ENODEV */

	void __iomem *app_hw_addr;
	resource_size_t app_hw_size;
	struct mqnic_reg_block *app_rb_list;
	struct mqnic_reg_block *synsus_rb;

	struct mutex lock;          /* the register page */

	/* identity and geometry, read from the bitstream (synsus_main.c) */
	struct synsus_info info;

	/* the rings (synsus_rings.c) */
	struct synsus_ring prop;
	struct synsus_ring pay;
	struct synsus_ring ver;
	/* the outcome ring (synsus_uapi.h): one page, host memory only, written by
	 * SYNSUS_IOC_POST_OUTCOME under lock */
	struct page *out_page;
	struct synsus_outcome *out_ring;
	u64 out_next;               /* the seq the next posted outcome gets */

	/* the character device and the kernel-mediated path (synsus_datapath.c) */
	int minor;
	struct cdev *cdev;          /* cdev_alloc(): freed by its own kobject, after the last close */
	struct device *cdev_dev;
	struct inode *inode;        /* every open file's f_mapping: remove() unmaps the register page through it */
	/* The writer's fields and the reader's / poller's fields on cache lines of
	 * their own: side by side, a spinning poller (poll_us = 0) keeps pulling
	 * the line write() takes its lock in and updates producer on. */
	struct mutex prop_lock ____cacheline_aligned_in_smp;     /* write(): one producer */
	u32 producer;               /* our copy of PROP_PRODUCER */
	bool producer_stale;        /* the proposal ring was mmap()ed: a zero-copy process may
	                             * have rung the doorbell, re-read PROP_PRODUCER once */
	u32 tx_mode;                /* SYNSUS_TX_MODE_*: SYNSUS_IOC_SET_TX_MODE, LAZY after probe */
	u32 rx_batch;               /* most rounds one read() returns: SYNSUS_IOC_SET_RX_BATCH; 0 (= 1) after probe */
	/* Local delivery: every entry below own_free is the writer's again - its
	 * round was decided and read() handed it over (or copied it into an
	 * event's delivery). Advanced by read(), read by write(): a line of its own. */
	u32 own_free ____cacheline_aligned_in_smp;
	struct mutex read_lock ____cacheline_aligned_in_smp;     /* read(): one cursor */
	u64 next_seq;               /* the record read() waits for */
	u64 out_read;               /* the outcome read() hands over next */
	u64 woken_seq;              /* the last seq the poller woke readers for */
	/* the last record read() handed over, for its torn-read check; 0 = none */
	u64 rd_last_round;
	u32 rd_last_run;
	u8 rd_last_kind;
	u32 rd_torn_streak;
	wait_queue_head_t wq;
	/* The poller runs only while someone waits on wq (read(), poll()/epoll)
	 * or was about to within POLLER_LINGER of poll_kick; otherwise it sleeps
	 * here (synsus_datapath.c, the poller). */
	wait_queue_head_t poller_wq ____cacheline_aligned_in_smp;
	unsigned long poll_kick;    /* jiffies: the last read()/poll() that may wait */
	struct task_struct *poller;
};

/* ---- registers. Callers hold synsus->lock unless they own the register. ---- */

static inline u32 synsus_readl(struct mqnic_app_synsus *synsus, u32 reg)
{
	return ioread32(synsus->synsus_rb->regs + reg);
}

static inline void synsus_writel(struct mqnic_app_synsus *synsus, u32 reg, u32 value)
{
	iowrite32(value, synsus->synsus_rb->regs + reg);
}

/* A 64-bit register as two 32-bit reads, with no latch in the hardware: a
 * counter whose low word wraps between the two reads would come out 2^32
 * off. The high word read on both sides of the low one settles it. */
static inline u64 synsus_readq_pair(struct mqnic_app_synsus *synsus, u32 lo_reg)
{
	u32 hi = synsus_readl(synsus, lo_reg + 4), lo, hi2;

	for (;;) {
		lo = synsus_readl(synsus, lo_reg);
		hi2 = synsus_readl(synsus, lo_reg + 4);
		if (hi2 == hi)
			return ((u64)hi << 32) | lo;
		hi = hi2;
	}
}

/* ---- ring addressing (rtl/synsus_verdict.vh, WHERE THE PAGES ARE): a record by seq, a page by (round, node, frag) ---- */

static inline u8 *synsus_record_ptr(struct mqnic_app_synsus *synsus, u64 seq)
{
	u64 mask = (1ULL << synsus->info.ver_depth_log2) - 1;
	return (u8 *)synsus->ver.cpu + (seq & mask) * SYNSUS_VERDICT_RECORD_BYTES;
}

static inline u8 *synsus_page_ptr(struct mqnic_app_synsus *synsus, u64 round_id, u32 node, u32 frag)
{
	u64 slot = round_id & ((1ULL << synsus->info.pay_depth_log2) - 1);
	u64 region = (slot * synsus->info.node_count + node) << synsus->info.region_shift;
	return (u8 *)synsus->pay.cpu + region + ((u64)frag << SYNSUS_PAGE_SHIFT);
}

static inline u8 *synsus_prop_entry(struct mqnic_app_synsus *synsus, u32 idx)
{
	return (u8 *)synsus->prop.cpu + (size_t)(idx & ((1u << synsus->info.prop_depth_log2) - 1)) * synsus->info.page_bytes;
}

static inline u64 synsus_record_seq(const u8 *rec)
{
	return get_unaligned_be64(rec + SYNSUS_VERDICT_OFF_SEQ);
}

/* ---- synsus_main.c ---- */
int synsus_read_identity(struct mqnic_app_synsus *synsus);
void synsus_last_put(struct kref *ref);

/* ---- synsus_rings.c ---- */
int synsus_rings_alloc(struct mqnic_app_synsus *synsus);
void synsus_rings_unmap(struct mqnic_app_synsus *synsus);       /* the DMA mappings; the device must still be there */
void synsus_rings_free_pages(struct mqnic_app_synsus *synsus);  /* the memory; nothing mapped may remain */
void synsus_rings_free(struct mqnic_app_synsus *synsus);        /* both, for a device that is still there */
void synsus_rings_hw_setup(struct mqnic_app_synsus *synsus);
int synsus_core_stop(struct mqnic_app_synsus *synsus);          /* enable off, wait for the run to end; synsus->lock held */
void synsus_rings_hw_teardown(struct mqnic_app_synsus *synsus);
bool synsus_record_ready(struct mqnic_app_synsus *synsus);
bool synsus_record_due(struct mqnic_app_synsus *synsus);    /* ready, or lapped */
bool synsus_outcome_due(struct mqnic_app_synsus *synsus);   /* read()'s next outcome is there (or lapped) */
int synsus_outcome_post(struct mqnic_app_synsus *synsus, const struct synsus_outcome *o);

/* ---- synsus_datapath.c ---- */
int synsus_datapath_module_init(void);
void synsus_datapath_module_exit(void);
int synsus_datapath_add(struct mqnic_app_synsus *synsus);
void synsus_datapath_remove(struct mqnic_app_synsus *synsus);
void synsus_datapath_free(struct mqnic_app_synsus *synsus);    /* at the last put: what open files used */
/* write()'s copy of the producer from the register (caller holds prop_lock + lock) */
void synsus_datapath_follow_producer(struct mqnic_app_synsus *synsus);
/* read() continues from the hardware's next seq */
void synsus_datapath_reset_cursor(struct mqnic_app_synsus *synsus);

/* ---- synsus_control.c ---- */
long synsus_ioctl(struct file *file, unsigned int cmd, unsigned long arg);
extern const struct attribute_group synsus_attr_group;

#endif /* SYNSUS_DRV_H */
