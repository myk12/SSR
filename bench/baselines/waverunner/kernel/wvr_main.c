// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * wvr_main.c - mqnic_app_wvr.ko: the Waverunner baseline's driver.
 *
 * mqnic creates an auxiliary device for a NIC whose application block reports
 * APP_ID 0x57565201 ("WVR"); this binds to it, finds the register block,
 * allocates the three rings, programs their bases and depths, and creates
 * /dev/wvrN. That is all it does: user space maps the rings and the register
 * page (wvr_uapi.h) and runs the protocol's host side itself, as Synsus's
 * zero-copy path does - so both systems are measured through the same kind
 * of host interface.
 *
 * Rings are pages (alloc_pages + dma_map_page, as Synsus's synsus_rings.c, on the
 * NIC's NUMA node), not coherent allocations, so a ring can outlive the
 * device: remove() unmaps them from the device and the pages are freed at
 * the last close, after every user mapping is gone.
 */
#include <linux/auxiliary_bus.h>
#include <linux/dma-mapping.h>
#include <linux/fs.h>
#include <linux/idr.h>
#include <linux/kref.h>
#include <linux/miscdevice.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/rwsem.h>
#include <linux/slab.h>
#include <linux/uaccess.h>
#include <linux/version.h>

#include "mqnic.h"
#include "wvr_regs.h"
#include "wvr_uapi.h"

#define DRV_NAME "mqnic_app_wvr"

static unsigned int prop_depth_log2 = 8;      /* 256 entries: the log buffer's window */
module_param(prop_depth_log2, uint, 0444);
MODULE_PARM_DESC(prop_depth_log2, "proposal ring: 2^n entries of 2 KiB");
static unsigned int log_depth_log2 = 10;      /* 1024 messages, up to 2.1 MiB */
module_param(log_depth_log2, uint, 0444);
MODULE_PARM_DESC(log_depth_log2, "the user-space log: 2^n message slots of up to 2176 B (at most 10), or 11: 2048 "
		 "slots of up to 2048 B (an operation of up to 1856 B) in 4 MiB, the most one allocation gives");
static unsigned int cpl_depth_log2 = 12;      /* 4096 descriptors, 256 KiB */
module_param(cpl_depth_log2, uint, 0444);
MODULE_PARM_DESC(cpl_depth_log2, "the log's completion descriptors: 2^n of 64 B");

static DEFINE_IDA(wvr_ida);

struct wvr_ring {
	struct page *page;
	dma_addr_t dma;
	size_t bytes;
};

struct wvr {
	struct kref ref;
	struct rw_semaphore life;       /* read: a file operation; write: remove() */
	bool dead;
	struct device *dev;
	struct device *dma_dev;
	struct mqnic_dev *mdev;
	struct mqnic_reg_block *rb_list;
	u8 __iomem *regs;
	phys_addr_t regs_phys;
	struct wvr_ring prop, log, cpl;
	struct wvr_info info;
	struct miscdevice misc;
	char name[16];
	int id;
};

static u32 wvr_rd(struct wvr *w, u32 reg) { return ioread32(w->regs + reg); }
static void wvr_wr(struct wvr *w, u32 reg, u32 v) { iowrite32(v, w->regs + reg); }
static void wvr_wr64(struct wvr *w, u32 reg, u64 v)
{
	wvr_wr(w, reg, lower_32_bits(v));
	wvr_wr(w, reg + 4, upper_32_bits(v));
}

/* ------------------------------------------------------------------ rings */
static int wvr_ring_alloc(struct wvr *w, struct wvr_ring *r, size_t bytes)
{
	r->bytes = PAGE_ALIGN(bytes);
	r->page = alloc_pages_node(dev_to_node(w->dma_dev), GFP_KERNEL | __GFP_ZERO, get_order(r->bytes));
	if (!r->page)
		return -ENOMEM;
	r->dma = dma_map_page(w->dma_dev, r->page, 0, r->bytes, DMA_BIDIRECTIONAL);
	if (dma_mapping_error(w->dma_dev, r->dma)) {
		__free_pages(r->page, get_order(r->bytes));
		r->page = NULL;
		return -ENOMEM;
	}
	return 0;
}

static void wvr_ring_unmap(struct wvr *w, struct wvr_ring *r)
{
	if (r->page && r->dma) {
		dma_unmap_page(w->dma_dev, r->dma, r->bytes, DMA_BIDIRECTIONAL);
		r->dma = 0;
	}
}

static void wvr_ring_free(struct wvr_ring *r)
{
	if (r->page)
		__free_pages(r->page, get_order(r->bytes));
	r->page = NULL;
}

static void wvr_last_put(struct kref *ref)
{
	struct wvr *w = container_of(ref, struct wvr, ref);

	wvr_ring_free(&w->prop);
	wvr_ring_free(&w->log);
	wvr_ring_free(&w->cpl);
	kfree(w);
}

/* ------------------------------------------------------------ the device */
static int wvr_open(struct inode *inode, struct file *file)
{
	struct wvr *w = container_of(file->private_data, struct wvr, misc);
	int ret = 0;

	down_read(&w->life);
	if (w->dead)
		ret = -ENODEV;
	else
		kref_get(&w->ref);
	up_read(&w->life);
	if (!ret)
		file->private_data = w;
	return ret;
}

static int wvr_release(struct inode *inode, struct file *file)
{
	struct wvr *w = file->private_data;

	kref_put(&w->ref, wvr_last_put);
	return 0;
}

static int wvr_mmap_ring(struct vm_area_struct *vma, struct wvr_ring *r)
{
	if (vma->vm_end - vma->vm_start > r->bytes)
		return -EINVAL;
	return remap_pfn_range(vma, vma->vm_start, page_to_pfn(r->page), vma->vm_end - vma->vm_start,
			       vma->vm_page_prot);
}

static int wvr_mmap(struct file *file, struct vm_area_struct *vma)
{
	struct wvr *w = file->private_data;
	u64 off = (u64)vma->vm_pgoff << PAGE_SHIFT;
	int ret;

	down_read(&w->life);
	if (w->dead) {
		ret = -ENODEV;
		goto out;
	}
	switch (off) {
	case WVR_MMAP_PROP_RING:
		ret = wvr_mmap_ring(vma, &w->prop);
		break;
	case WVR_MMAP_LOG_RING:
		ret = wvr_mmap_ring(vma, &w->log);
		break;
	case WVR_MMAP_CPL_RING:
		ret = wvr_mmap_ring(vma, &w->cpl);
		break;
	case WVR_MMAP_REGS:
		if (vma->vm_end - vma->vm_start != PAGE_SIZE || (w->regs_phys & (PAGE_SIZE - 1))) {
			ret = -EINVAL;
			break;
		}
		vma->vm_page_prot = pgprot_noncached(vma->vm_page_prot);
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 3, 0)
		vma->vm_flags |= VM_IO | VM_DONTEXPAND | VM_DONTDUMP;
#else
		vm_flags_set(vma, VM_IO | VM_DONTEXPAND | VM_DONTDUMP);
#endif
		ret = io_remap_pfn_range(vma, vma->vm_start, w->regs_phys >> PAGE_SHIFT, PAGE_SIZE,
					 vma->vm_page_prot);
		break;
	default:
		ret = -EINVAL;
	}
out:
	up_read(&w->life);
	return ret;
}

static long wvr_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct wvr *w = file->private_data;
	long ret = 0;

	down_read(&w->life);
	if (w->dead) {
		ret = -ENODEV;
		goto out;
	}
	switch (cmd) {
	case WVR_IOC_GET_INFO:
		if (copy_to_user((void __user *)arg, &w->info, sizeof(w->info)))
			ret = -EFAULT;
		break;
	default:
		ret = -ENOTTY;
	}
out:
	up_read(&w->life);
	return ret;
}

static const struct file_operations wvr_fops = {
	.owner = THIS_MODULE,
	.open = wvr_open,
	.release = wvr_release,
	.mmap = wvr_mmap,
	.unlocked_ioctl = wvr_ioctl,
};

/* ------------------------------------------------------------ probe/remove */
static void wvr_hw_rings(struct wvr *w)
{
	wvr_wr(w, WVR_REG_CONTROL, 0);
	wvr_wr64(w, WVR_REG_PROP_BASE, w->prop.dma);
	wvr_wr(w, WVR_REG_PROP_DEPTH, prop_depth_log2);
	wvr_wr64(w, WVR_REG_LOG_BASE, w->log.dma);
	wvr_wr(w, WVR_REG_LOG_DEPTH, log_depth_log2);
	wvr_wr64(w, WVR_REG_CPL_BASE, w->cpl.dma);
	wvr_wr(w, WVR_REG_CPL_DEPTH, cpl_depth_log2);
}

static int wvr_probe(struct auxiliary_device *adev, const struct auxiliary_device_id *id)
{
	struct device *dev = &adev->dev;
	struct mqnic_dev *mdev = container_of(adev, struct mqnic_adev, adev)->mdev;
	struct mqnic_reg_block *rb;
	struct wvr *w;
	int ret;

	if (!mdev->hw_addr || !mdev->app_hw_addr) {
		dev_err(dev, "required BAR regions not present\n");
		return -EIO;
	}
	if (prop_depth_log2 > 8 || log_depth_log2 > 11 || cpl_depth_log2 > 14) {
		dev_err(dev, "ring depths out of range\n");
		return -EINVAL;
	}
	w = kzalloc(sizeof(*w), GFP_KERNEL);
	if (!w)
		return -ENOMEM;
	kref_init(&w->ref);
	init_rwsem(&w->life);
	w->dev = dev;
	w->mdev = mdev;
	w->dma_dev = mdev->dev;
	w->id = -1;
	dev_set_drvdata(dev, w);

	/* the proposal reads as 512-byte requests: see synsus_main.c, MaxReadReq 4096 */
	pcie_set_readrq(mdev->pdev, 512);

	w->rb_list = mqnic_enumerate_reg_block_list(mdev->app_hw_addr, 0, mdev->app_hw_regs_size);
	if (!w->rb_list) {
		dev_err(dev, "failed to enumerate the application register blocks\n");
		ret = -EIO;
		goto fail;
	}
	rb = mqnic_find_reg_block(w->rb_list, WVR_RB_TYPE, WVR_RB_VERSION, 0);
	if (!rb) {
		dev_err(dev, "no Waverunner register block (type 0x%08x version 0x%08x)\n", WVR_RB_TYPE, WVR_RB_VERSION);
		ret = -EIO;
		goto fail;
	}
	w->regs = rb->regs;
	w->regs_phys = mdev->app_hw_regs_phys + (rb->regs - mdev->app_hw_addr);
	wvr_wr(w, WVR_REG_SCRATCH, 0x5a5aa5a5);
	if (wvr_rd(w, WVR_REG_SCRATCH) != 0x5a5aa5a5) {
		dev_err(dev, "scratch register does not hold its value\n");
		ret = -EIO;
		goto fail;
	}

	ret = wvr_ring_alloc(w, &w->prop, (size_t)WVR_PROP_SLOT_BYTES << prop_depth_log2);
	if (!ret)
		/* depth 11 (2026-10-14): 2048 slots of at most 2048 B = 4 MiB, the largest order alloc_pages
		 * gives; wvr-bench configure refuses an operation whose slot is larger. A deeper log keeps a
		 * consumer that fell behind by a few hundred messages out of the lines the NIC is writing:
		 * with 1024 slots one hiccup put it a whole ring behind, the NIC then wrote right behind its
		 * reads, and it never caught up (the 55-70 % slow mode of 2026-10-14) */
		ret = wvr_ring_alloc(w, &w->log, log_depth_log2 == 11 ? (size_t)2048 << 11
								       : (size_t)WVR_LOG_SLOT_MAX << log_depth_log2);
	if (!ret)
		ret = wvr_ring_alloc(w, &w->cpl, (size_t)WVR_CPL_BYTES << cpl_depth_log2);
	if (ret) {
		dev_err(dev, "ring allocation failed\n");
		goto fail;
	}
	wvr_hw_rings(w);

	w->info.rb_version = WVR_RB_VERSION;
	w->info.prop_depth_log2 = prop_depth_log2;
	w->info.log_depth_log2 = log_depth_log2;
	w->info.cpl_depth_log2 = cpl_depth_log2;
	w->info.prop_ring_bytes = w->prop.bytes;
	w->info.log_ring_bytes = w->log.bytes;
	w->info.cpl_ring_bytes = w->cpl.bytes;
	w->info.numa_node = dev_to_node(w->dma_dev);

	w->id = ida_alloc(&wvr_ida, GFP_KERNEL);
	if (w->id < 0) {
		ret = w->id;
		goto fail;
	}
	snprintf(w->name, sizeof(w->name), "wvr%d", w->id);
	w->misc.minor = MISC_DYNAMIC_MINOR;
	w->misc.name = w->name;
	w->misc.fops = &wvr_fops;
	w->misc.parent = dev;
	ret = misc_register(&w->misc);
	if (ret)
		goto fail;
	dev_info(dev, "/dev/%s: rings %u / %u / %u (2^n), NUMA node %d\n", w->name, prop_depth_log2,
		 log_depth_log2, cpl_depth_log2, w->info.numa_node);
	return 0;

fail:
	if (w->id >= 0)
		ida_free(&wvr_ida, w->id);
	if (w->regs)
		wvr_wr(w, WVR_REG_CONTROL, 0);
	wvr_ring_unmap(w, &w->prop);
	wvr_ring_unmap(w, &w->log);
	wvr_ring_unmap(w, &w->cpl);
	if (w->rb_list)
		mqnic_free_reg_block_list(w->rb_list);
	dev_set_drvdata(dev, NULL);
	kref_put(&w->ref, wvr_last_put);
	return ret;
}

static void wvr_remove(struct auxiliary_device *adev)
{
	struct wvr *w = dev_get_drvdata(&adev->dev);

	if (!w)
		return;
	down_write(&w->life);
	w->dead = true;
	misc_deregister(&w->misc);
	wvr_wr(w, WVR_REG_CONTROL, 0);
	wvr_ring_unmap(w, &w->prop);
	wvr_ring_unmap(w, &w->log);
	wvr_ring_unmap(w, &w->cpl);
	mqnic_free_reg_block_list(w->rb_list);
	w->rb_list = NULL;
	w->regs = NULL;
	up_write(&w->life);
	ida_free(&wvr_ida, w->id);
	dev_set_drvdata(&adev->dev, NULL);
	kref_put(&w->ref, wvr_last_put);
}

static const struct auxiliary_device_id wvr_id_table[] = {
	{ .name = "mqnic.app_57565201" },
	{ },
};
MODULE_DEVICE_TABLE(auxiliary, wvr_id_table);

static struct auxiliary_driver wvr_driver = {
	.name = DRV_NAME,
	.id_table = wvr_id_table,
	.probe = wvr_probe,
	.remove = wvr_remove,
};

module_auxiliary_driver(wvr_driver);

MODULE_DESCRIPTION("Waverunner baseline on mqnic: rings and register mapping");
MODULE_AUTHOR("Synsus prototype");
MODULE_LICENSE("Dual BSD/GPL");
