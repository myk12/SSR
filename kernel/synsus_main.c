// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * synsus_main.c - mqnic_app_synsus.ko: the module and the auxiliary driver.
 *
 * mqnic creates one auxiliary device per NIC whose application block reports
 * APP_ID 0x53535201 (kept from the measured bitstream; README); this driver binds to it. Probe runs the bring-up
 * in the order the simulator's driver model does (tb/mqnic_core_pcie_us/
 * synsus_dataplane.py):
 *
 *   find the Synsus register block -> self test -> identity ->
 *   rings (synsus_rings.c) -> /dev/synsusN (synsus_datapath.c) -> sysfs (synsus_control.c)
 *
 * and leaves the core disabled. Nothing joins a cluster until user space
 * says so through SYNSUS_IOC_ACTIVATE. The driver does not own the protocol;
 * run ids and membership are the control plane's (control/).
 */

#include <linux/auxiliary_bus.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/slab.h>
#include <linux/sysfs.h>

#include "synsus_drv.h"

/* The payload ring, allocated once at probe: synsusd cuts it for the round length
 * (region size x rounds x N within it), so every round length keeps the same
 * memory; synsusd takes as many rounds as fit (at least 16): ~2 ms or more at N = 3,
 * less at N >= 5 with short rounds (docs/rev104.md 2). A larger size is a reload,
 * not a CONFIGURE. */
unsigned int synsus_pay_ring_mib = 48;
module_param_named(pay_ring_mib, synsus_pay_ring_mib, uint, 0444);
MODULE_PARM_DESC(pay_ring_mib, "payload ring, MiB of contiguous memory");

/* ---------------------------------------------- the bitstream, as found */

static int synsus_self_test(struct mqnic_app_synsus *synsus)
{
	u32 type = synsus_readl(synsus, SYNSUS_REG_TYPE);
	u32 version = synsus_readl(synsus, SYNSUS_REG_VERSION);
	u32 val;

	if (type != SYNSUS_RB_TYPE || version != SYNSUS_RB_VERSION) {
		dev_err(synsus->dev, "Synsus block type 0x%08x version 0x%08x, expected 0x%08x / 0x%08x\n",
			type, version, SYNSUS_RB_TYPE, SYNSUS_RB_VERSION);
		return -ENODEV;
	}
	synsus_writel(synsus, SYNSUS_REG_SCRATCH, 0xdeadbeef);
	val = synsus_readl(synsus, SYNSUS_REG_SCRATCH);
	if (val != 0xdeadbeef) {
		dev_err(synsus->dev, "scratch register: wrote 0xdeadbeef, read 0x%08x\n", val);
		return -EIO;
	}
	return 0;
}

/* Node id, cluster size, round length, D, O and the payload geometry are the
 * 0x040 block as it stands: the bitstream's defaults at probe, synsusd's numbers
 * after SYNSUS_IOC_CONFIGURE. The verdict ring depth and the BUILD / LIMITS
 * constants are the bitstream's. Caller
 * holds synsus->lock, or is probe. */
int synsus_read_identity(struct mqnic_app_synsus *synsus)
{
	struct synsus_info *inf = &synsus->info;
	u32 node = synsus_readl(synsus, SYNSUS_REG_NODE);
	u32 geom = synsus_readl(synsus, SYNSUS_REG_GEOMETRY);
	u32 build = synsus_readl(synsus, SYNSUS_REG_BUILD);
	u32 lim = synsus_readl(synsus, SYNSUS_REG_LIMITS);
	u32 lim2 = synsus_readl(synsus, SYNSUS_REG_LIMITS2);

	inf->node_id = SYNSUS_NODE_ID(node);
	inf->node_count = SYNSUS_NODE_COUNT(node);
	inf->round_ns = synsus_readl(synsus, SYNSUS_REG_ROUND_NS);
	inf->page_bytes = synsus_readl(synsus, SYNSUS_REG_PAGE_BYTES);
	inf->region_shift = SYNSUS_GEOM_REGION_SHIFT(geom);
	inf->pay_depth_log2 = SYNSUS_GEOM_PAY_DEPTH_LOG2(geom);
	inf->ver_depth_log2 = SYNSUS_GEOM_VER_DEPTH_LOG2(geom);
	if (!inf->prop_depth_log2)          /* probe: 64 entries until synsusd configures */
		inf->prop_depth_log2 = 6;
	inf->prop_depth_log2_max = SYNSUS_PROP_DEPTH_LOG2_MAX;
	inf->region_shift_max = SYNSUS_LIMITS2_REGION_SHIFT_MAX(lim2);
	inf->pay_depth_log2_max = SYNSUS_LIMITS2_PAY_DEPTH_MAX(lim2);
	inf->pipe_depth_max = SYNSUS_LIMITS2_PIPE_MAX(lim2);
	inf->node_count_max = SYNSUS_LIMITS2_NODE_MAX(lim2);
	inf->pipe_depth = synsus_readl(synsus, SYNSUS_REG_CFG_PIPE_DEPTH);
	inf->round_offset = (u64)synsus_readl(synsus, SYNSUS_REG_CFG_ROUND_OFFSET_HI) << 32 |
			    synsus_readl(synsus, SYNSUS_REG_CFG_ROUND_OFFSET_LO);
	inf->regs_bytes = PAGE_SIZE;
	inf->settle_ns = SYNSUS_BUILD_SETTLE_NS(build);
	inf->eval_settle_cycles = SYNSUS_BUILD_EVAL_SETTLE_CYC(build);
	inf->clk_mhz = SYNSUS_BUILD_CLK_MHZ(build);
	inf->line_rate_gbps = SYNSUS_BUILD_LINE_RATE_GBPS(build);
	inf->stage_slots = SYNSUS_LIMITS_STAGE_SLOTS(lim);
	inf->region_pages = SYNSUS_LIMITS_MAX_FRAGS(lim);
	inf->prop_slots = SYNSUS_LIMITS_PROP_SLOTS(lim);

	if (inf->page_bytes != SYNSUS_PROPOSAL_ENTRY_BYTES || inf->node_count == 0 ||
	    inf->node_count > SYNSUS_VERDICT_MAX_NODES || inf->node_id >= inf->node_count ||
	    inf->region_shift < SYNSUS_PAGE_SHIFT || SYNSUS_GEOM_NODE_COUNT(geom) != inf->node_count) {
		dev_err(synsus->dev, "implausible identity: NODE 0x%08x GEOMETRY 0x%08x PAGE_BYTES %u\n",
			node, geom, inf->page_bytes);
		return -ENODEV;
	}
	dev_info(synsus->dev, "Synsus node %u of %u, round %u ns, region 2^%u, payload ring 2^%u rounds, verdict ring 2^%u\n",
		 inf->node_id, inf->node_count, inf->round_ns, inf->region_shift,
		 inf->pay_depth_log2, inf->ver_depth_log2);
	return 0;
}

/* ------------------------------------------------------------ probe/remove */

static int mqnic_app_synsus_probe(struct auxiliary_device *adev, const struct auxiliary_device_id *id)
{
	struct device *dev = &adev->dev;
	struct mqnic_dev *mdev = container_of(adev, struct mqnic_adev, adev)->mdev;
	struct mqnic_app_synsus *synsus;
	struct mqnic_reg_block *rb;
	int ret;

	if (!mdev->hw_addr || !mdev->app_hw_addr) {
		dev_err(dev, "required BAR regions not present\n");
		return -EIO;
	}

	/* not devm: the struct outlives the device when a file is open (LIFETIME, synsus_drv.h) */
	synsus = kzalloc(sizeof(*synsus), GFP_KERNEL);
	if (!synsus)
		return -ENOMEM;
	kref_init(&synsus->ref);
	init_rwsem(&synsus->life);
	synsus->dev = dev;
	synsus->mdev = mdev;
	synsus->dma_dev = mdev->dev;
	synsus->app_hw_addr = mdev->app_hw_addr;
	synsus->app_hw_size = mdev->app_hw_regs_size;

	/* The proposal reads must be issued as 512-byte requests. With the
	 * card's MaxReadReq at 4096 (the BIOS default after a host reboot; the
	 * hot-reload path leaves 512) every proposal left the NIC carrying the
	 * ring entry's PREVIOUS contents - the peers received stale payloads
	 * while every counter looked right (2026-10-04, node 0 after its
	 * reboot; nodes 1 and 2 at 512 were fine). Not understood in the DMA
	 * read path yet; pinned here so a reboot cannot bring it back. */
	pcie_set_readrq(mdev->pdev, 512);
	mutex_init(&synsus->lock);
	synsus->minor = -1;
	dev_set_drvdata(dev, synsus);

	synsus->app_rb_list = mqnic_enumerate_reg_block_list(synsus->app_hw_addr, 0, synsus->app_hw_size);
	if (!synsus->app_rb_list) {
		dev_err(dev, "failed to enumerate the application register blocks\n");
		ret = -EIO;
		goto fail_alloc;
	}
	for (rb = synsus->app_rb_list; rb->regs; rb++)
		dev_info(dev, "  register block type 0x%08x version 0x%08x\n", rb->type, rb->version);

	synsus->synsus_rb = mqnic_find_reg_block(synsus->app_rb_list, SYNSUS_RB_TYPE, SYNSUS_RB_VERSION, 0);
	if (!synsus->synsus_rb) {
		dev_err(dev, "no Synsus register block\n");
		ret = -EIO;
		goto fail_rb;
	}

	ret = synsus_self_test(synsus);
	if (ret)
		goto fail_rb;
	ret = synsus_read_identity(synsus);
	if (ret)
		goto fail_rb;

	// allocate the rings and map them for DMA
	ret = synsus_rings_alloc(synsus);
	if (ret) {
		dev_err(dev, "ring allocation failed (payload ring needs %llu KiB contiguous)\n",
			synsus->info.pay_ring_bytes >> 10);
		goto fail_rb;
	}
	synsus_rings_hw_setup(synsus);

	ret = synsus_datapath_add(synsus);
	if (ret)
		goto fail_rings;

	ret = sysfs_create_group(&dev->kobj, &synsus_attr_group);
	if (ret)
		goto fail_datapath;

	dev_info(dev, "/dev/synsus%d ready; core disabled until activated\n", synsus->minor);
	return 0;

fail_datapath:
	synsus_datapath_remove(synsus);
fail_rings:
	synsus_rings_hw_teardown(synsus);
	synsus_rings_free(synsus);
fail_rb:
	mqnic_free_reg_block_list(synsus->app_rb_list);
	synsus->app_rb_list = NULL;
fail_alloc:
	dev_set_drvdata(dev, NULL);
	kfree(synsus);
	return ret;
}

/* The last reference is gone: the driver's own at remove(), or the last
 * open file's, which may be long after the device. No device access here. */
void synsus_last_put(struct kref *ref)
{
	struct mqnic_app_synsus *synsus = container_of(ref, struct mqnic_app_synsus, ref);

	synsus_rings_free_pages(synsus);
	kfree(synsus);
}

static void mqnic_app_synsus_remove(struct auxiliary_device *adev)
{
	struct device *dev = &adev->dev;
	struct mqnic_app_synsus *synsus = dev_get_drvdata(dev);
	unsigned int open_files;

	if (!synsus)
		return;

	sysfs_remove_group(&dev->kobj, &synsus_attr_group);

	/* Nobody new gets in, every sleeper gets out, and once we hold life
	 * for writing nothing of ours is executing (LIFETIME, synsus_drv.h). */
	WRITE_ONCE(synsus->dead, true);
	wake_up_interruptible_all(&synsus->wq);
	down_write(&synsus->life);
	synsus_datapath_remove(synsus);
	synsus_rings_hw_teardown(synsus);
	synsus_rings_unmap(synsus);
	mqnic_free_reg_block_list(synsus->app_rb_list);
	synsus->app_rb_list = NULL;
	synsus->synsus_rb = NULL;
	up_write(&synsus->life);

	dev_set_drvdata(dev, NULL);
	open_files = kref_read(&synsus->ref) - 1;
	if (open_files)
		dev_info(dev, "removed with %u file(s) open: they get ENODEV, the rings' pages stay until they close\n",
			 open_files);
	else
		dev_info(dev, "removed\n");
	kref_put(&synsus->ref, synsus_last_put);
}

/* ------------------------------------------------------------- the module */

static const struct auxiliary_device_id mqnic_app_synsus_id_table[] = {
	{ .name = SYNSUS_AUXILIARY_NAME },
	{ },
};
MODULE_DEVICE_TABLE(auxiliary, mqnic_app_synsus_id_table);

static struct auxiliary_driver mqnic_app_synsus_driver = {
	.name = DRV_NAME,
	.id_table = mqnic_app_synsus_id_table,
	.probe = mqnic_app_synsus_probe,
	.remove = mqnic_app_synsus_remove,
};

static int __init mqnic_app_synsus_init(void)
{
	int ret;

	ret = synsus_datapath_module_init();
	if (ret)
		return ret;
	ret = auxiliary_driver_register(&mqnic_app_synsus_driver);
	if (ret)
		synsus_datapath_module_exit();
	return ret;
}

static void __exit mqnic_app_synsus_exit(void)
{
	auxiliary_driver_unregister(&mqnic_app_synsus_driver);
	synsus_datapath_module_exit();
}

module_init(mqnic_app_synsus_init);
module_exit(mqnic_app_synsus_exit);

MODULE_DESCRIPTION("mqnic Synsus application driver");
MODULE_AUTHOR("Anonymous");
MODULE_LICENSE("Dual BSD/GPL");
MODULE_VERSION("0.2");
