// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * synsus_rings.c - the three rings in host memory, and pointing the NIC at them.
 *
 *   proposal ring   host -> NIC   2^prop_depth_log2 entries of 1 KiB (256 allocated)
 *   payload ring    NIC -> host   2^pay_depth_log2 rounds x N nodes x 2^region_shift
 *   verdict ring    NIC -> host   2^ver_depth_log2 records of 64 B
 *
 * All three are plain pages with a streaming DMA mapping (x86 is coherent, so
 * the NIC writes them, the CPU reads them, nobody flushes anything); pages
 * because they have to outlive the device, see LIFETIME in synsus_drv.h. The verdict ring is primed with seq = ~0 in every
 * slot, so "the record with seq s has landed" is exactly "slot s holds seq s"
 * (docs/host_driver.md 2). The hardware consumes nothing; records age out.
 */

#include <linux/delay.h>
#include <linux/gfp.h>
#include <linux/mm.h>
#include <linux/mmzone.h>
#include <linux/nodemask.h>
#include <linux/slab.h>

#include "synsus_drv.h"

static void synsus_prime_verdict_ring(struct mqnic_app_synsus *synsus)
{
	u64 n = 1ULL << synsus->info.ver_depth_log2;
	u64 i;

	memset(synsus->ver_ring, 0, synsus->info.ver_ring_bytes);
	for (i = 0; i < n; i++)
		put_unaligned_be64(~0ULL, (u8 *)synsus->ver_ring + i * SYNSUS_VERDICT_RECORD_BYTES + SYNSUS_VERDICT_OFF_SEQ);
}

/* The outcome ring (synsus_uapi.h, local delivery): one page in host memory
 * only, every seq primed with ~0 like the verdict ring's. */
static void synsus_prime_outcome_ring(struct mqnic_app_synsus *synsus)
{
	u32 i;

	memset(synsus->out_ring, 0, PAGE_SIZE);
	for (i = 0; i < SYNSUS_OUTCOME_SLOTS; i++)
		synsus->out_ring[i].seq = ~0ULL;
	synsus->out_next = 0;
}

/* ---- the payload ring: pay_ring_mib (48 MiB), physically contiguous ----
 *
 * The buddy allocator stops at 4 MiB (MAX_ORDER), so dma_alloc_coherent() can
 * only give us this much from a CMA area or behind an IOMMU. The testbed's
 * kernel has neither (no CONFIG_DMA_CMA; the IOMMU is off, and the boot line
 * is managed by the lab). alloc_contig_range() is the tool the kernel itself
 * uses for huge pages: pick a range of movable memory, migrate whatever lives
 * there out of the way, hand it over. We scan ZONE_NORMAL for a candidate,
 * preferring the NIC's own NUMA node, and stop at the first range that works.
 * x86 DMA is cache-coherent, so the streaming mapping needs no sync calls;
 * dma_map_page() here is only about the bus address. */

/* One zone: 2 MiB steps, a range must lie inside the zone. */
static struct page *synsus_alloc_contig_in(struct device *dev, struct zone *zone, unsigned long nr_pages)
{
	unsigned long pfn, end = zone_end_pfn(zone);
	int tries = 0;

	if (!populated_zone(zone))
		return NULL;
	for (pfn = ALIGN(zone->zone_start_pfn, 512); pfn + nr_pages <= end && tries < 4096; pfn += 512) {
		struct page *first = pfn_to_online_page(pfn);

		if (!first || PageReserved(first))
			continue;
		tries++;
		/* NOWARN: a busy range is not an error, the next one is tried */
		/* the third argument was a migratetype until the acr_flags_t rework (6.16) */
#ifdef ACR_FLAGS_NONE
		if (alloc_contig_range(pfn, pfn + nr_pages, ACR_FLAGS_NONE, GFP_KERNEL | __GFP_NOWARN) == 0) {
#else
		if (alloc_contig_range(pfn, pfn + nr_pages, MIGRATE_MOVABLE, GFP_KERNEL | __GFP_NOWARN) == 0) {
#endif
			dev_info(dev, "payload ring: %lu pages at pfn 0x%lx (node %d, %d ranges tried)\n",
				 nr_pages, pfn, zone_to_nid(zone), tries);
			return first;
		}
	}
	return NULL;
}

/* The NIC's own NUMA node first, then the others. */
static struct page *synsus_alloc_contig(struct device *dev, unsigned long nr_pages)
{
	int nid = dev_to_node(dev), n;
	struct page *page;

	if (nid >= 0) {
		page = synsus_alloc_contig_in(dev, &NODE_DATA(nid)->node_zones[ZONE_NORMAL], nr_pages);
		if (page)
			return page;
	}
	for_each_online_node(n) {
		if (n == nid)
			continue;
		page = synsus_alloc_contig_in(dev, &NODE_DATA(n)->node_zones[ZONE_NORMAL], nr_pages);
		if (page)
			return page;
	}
	return NULL;
}

static void synsus_free_contig(struct page *page, unsigned long nr_pages)
{
	unsigned long i;

	/* alloc_contig_range() hands out nr_pages order-0 pages, one ref each */
	for (i = 0; i < nr_pages; i++)
		__free_page(page + i);
}

/* The largest block the buddy allocator hands out: order 10, 4 MiB on x86.
 * (The kernel's own name for it changed twice, MAX_ORDER then MAX_PAGE_ORDER.) */
#define SYNSUS_BUDDY_MAX_BYTES	(PAGE_SIZE << 10)

/* ---- one ring: pages, then a DMA mapping ----
 *
 * Every ring is plain pages rather than dma_alloc_coherent() memory, for
 * one reason: the pages must be able to outlive the device. A process that
 * has them mapped keeps them until it unmaps (see LIFETIME in synsus_drv.h),
 * while the DMA mapping has to go while the device is still there. Coherent
 * memory cannot be split that way; pages plus dma_map_page() can. x86 DMA is
 * cache-coherent, so the streaming mapping needs no sync calls. */
static struct page *synsus_ring_pages(struct mqnic_app_synsus *synsus, u64 bytes, bool *contig)
{
	unsigned long nr_pages = PAGE_ALIGN(bytes) >> PAGE_SHIFT;
	struct page *page;

	if (bytes <= SYNSUS_BUDDY_MAX_BYTES) {
		*contig = false;
		return alloc_pages_node(dev_to_node(synsus->dma_dev), GFP_KERNEL | __GFP_ZERO, get_order(bytes));
	}
	*contig = true;
	page = synsus_alloc_contig(synsus->dma_dev, nr_pages);
	if (page)
		memset(page_address(page), 0, nr_pages << PAGE_SHIFT);
	return page;
}

static void synsus_ring_pages_free(struct page *page, u64 bytes, bool contig)
{
	if (!page)
		return;
	if (contig)
		synsus_free_contig(page, PAGE_ALIGN(bytes) >> PAGE_SHIFT);
	else
		__free_pages(page, get_order(bytes));
}

static int synsus_ring_map(struct mqnic_app_synsus *synsus, struct page *page, u64 bytes, dma_addr_t *dma)
{
	*dma = dma_map_page(synsus->dma_dev, page, 0, PAGE_ALIGN(bytes), DMA_BIDIRECTIONAL);
	return dma_mapping_error(synsus->dma_dev, *dma) ? -ENOMEM : 0;
}

/* ---- all three ---- */
int synsus_rings_alloc(struct mqnic_app_synsus *synsus)
{
	struct synsus_info *inf = &synsus->info;
	bool small;

	/* Both at their largest, once: CONFIGURE only cuts them (docs/rev104.md 2). */
	inf->prop_ring_bytes = (u64)inf->page_bytes << inf->prop_depth_log2_max;
	inf->pay_ring_bytes = (u64)synsus_pay_ring_mib << 20;
	if ((((u64)inf->node_count << inf->region_shift) << inf->pay_depth_log2) > inf->pay_ring_bytes) {
		dev_err(synsus->dev, "the bitstream's reset geometry (2^%u regions x %u x 2^%u) exceeds pay_ring_mib %u\n",
			inf->region_shift, inf->node_count, inf->pay_depth_log2, synsus_pay_ring_mib);
		return -EINVAL;
	}
	inf->ver_ring_bytes = (u64)SYNSUS_VERDICT_RECORD_BYTES << inf->ver_depth_log2;

	// apply for the pages
	synsus->prop_page = synsus_ring_pages(synsus, inf->prop_ring_bytes, &small);
	synsus->pay_page = synsus_ring_pages(synsus, inf->pay_ring_bytes, &synsus->pay_contig);
	synsus->ver_page = synsus_ring_pages(synsus, inf->ver_ring_bytes, &small);
	synsus->out_page = alloc_page(GFP_KERNEL | __GFP_ZERO);
	if (!synsus->prop_page || !synsus->pay_page || !synsus->ver_page || !synsus->out_page) {
		if (!synsus->pay_page)
			dev_err(synsus->dev, "no %llu contiguous pages for the payload ring\n",
				PAGE_ALIGN(inf->pay_ring_bytes) >> PAGE_SHIFT);
		goto fail_pages;
	}

	// map them for DMA
	if (synsus_ring_map(synsus, synsus->prop_page, inf->prop_ring_bytes, &synsus->prop_dma) ||
	    synsus_ring_map(synsus, synsus->pay_page, inf->pay_ring_bytes, &synsus->pay_dma) ||
	    synsus_ring_map(synsus, synsus->ver_page, inf->ver_ring_bytes, &synsus->ver_dma)) {
		dev_err(synsus->dev, "cannot map the rings for DMA\n");
		goto fail_map;
	}
	/* The NIC forms a record's address as the base's high bits next to the
	 * record index, no adder (synsus_verdict_dma_writer, rev111): the ring must be
	 * aligned to its size. A buddy block of order k is aligned to 2^k pages,
	 * and with no IOMMU the bus address is the physical one. */
	if (synsus->ver_dma & (inf->ver_ring_bytes - 1)) {
		dev_err(synsus->dev, "the verdict ring at %pad is not aligned to its %llu bytes\n",
			&synsus->ver_dma, inf->ver_ring_bytes);
		goto fail_map;
	}
	synsus->rings_mapped = true;

	// get the CPU pointers to the pages
	synsus->prop_ring = page_address(synsus->prop_page);
	synsus->pay_ring = page_address(synsus->pay_page);
	synsus->ver_ring = page_address(synsus->ver_page);
	synsus->out_ring = page_address(synsus->out_page);
	synsus_prime_verdict_ring(synsus);
	synsus_prime_outcome_ring(synsus);

	dev_info(synsus->dev, "rings: proposal %llu KiB @ %pad, payload %llu KiB @ %pad, verdict %llu KiB @ %pad\n",
		 inf->prop_ring_bytes >> 10, &synsus->prop_dma,
		 inf->pay_ring_bytes >> 10, &synsus->pay_dma,
		 inf->ver_ring_bytes >> 10, &synsus->ver_dma);
	return 0;

fail_map:
	/* a mapping that succeeded before the one that failed */
	if (synsus->prop_dma && !dma_mapping_error(synsus->dma_dev, synsus->prop_dma))
		dma_unmap_page(synsus->dma_dev, synsus->prop_dma, PAGE_ALIGN(inf->prop_ring_bytes), DMA_BIDIRECTIONAL);
	if (synsus->pay_dma && !dma_mapping_error(synsus->dma_dev, synsus->pay_dma))
		dma_unmap_page(synsus->dma_dev, synsus->pay_dma, PAGE_ALIGN(inf->pay_ring_bytes), DMA_BIDIRECTIONAL);
	if (synsus->ver_dma && !dma_mapping_error(synsus->dma_dev, synsus->ver_dma))
		dma_unmap_page(synsus->dma_dev, synsus->ver_dma, PAGE_ALIGN(inf->ver_ring_bytes), DMA_BIDIRECTIONAL);
	synsus->prop_dma = synsus->pay_dma = synsus->ver_dma = 0;
fail_pages:
	/* free the pages */
	synsus_rings_free_pages(synsus);
	return -ENOMEM;
}

/* The DMA mappings go while the device is still there (remove(), or a
 * failed probe). */
void synsus_rings_unmap(struct mqnic_app_synsus *synsus)
{
	struct synsus_info *inf = &synsus->info;

	if (!synsus->rings_mapped)
		return;
	dma_unmap_page(synsus->dma_dev, synsus->prop_dma, PAGE_ALIGN(inf->prop_ring_bytes), DMA_BIDIRECTIONAL);
	dma_unmap_page(synsus->dma_dev, synsus->pay_dma, PAGE_ALIGN(inf->pay_ring_bytes), DMA_BIDIRECTIONAL);
	dma_unmap_page(synsus->dma_dev, synsus->ver_dma, PAGE_ALIGN(inf->ver_ring_bytes), DMA_BIDIRECTIONAL);
	synsus->rings_mapped = false;
}

/* The pages go last: after the last file that could have them mapped has
 * closed. Touches no device. */
void synsus_rings_free_pages(struct mqnic_app_synsus *synsus)
{
	struct synsus_info *inf = &synsus->info;

	synsus_ring_pages_free(synsus->prop_page, inf->prop_ring_bytes, false);
	synsus_ring_pages_free(synsus->pay_page, inf->pay_ring_bytes, synsus->pay_contig);
	synsus_ring_pages_free(synsus->ver_page, inf->ver_ring_bytes, false);
	if (synsus->out_page)
		__free_page(synsus->out_page);
	synsus->prop_page = synsus->pay_page = synsus->ver_page = synsus->out_page = NULL;
	synsus->prop_ring = synsus->pay_ring = synsus->ver_ring = NULL;
	synsus->out_ring = NULL;
}

void synsus_rings_free(struct mqnic_app_synsus *synsus)
{
	synsus_rings_unmap(synsus);
	synsus_rings_free_pages(synsus);
}

/* Program the bases and turn the DMA paths on. The core stays disabled: a
 * node whose host is not taking pages stops calling its peers present and
 * halts, so the rings must be live before the node ever joins. */
void synsus_rings_hw_setup(struct mqnic_app_synsus *synsus)
{
	mutex_lock(&synsus->lock);
	synsus_core_stop(synsus);
	synsus_writel(synsus, SYNSUS_REG_DLV_CONTROL, 0);
	synsus_writel(synsus, SYNSUS_REG_PROP_CONTROL, 0);

	synsus_writel(synsus, SYNSUS_REG_PAY_BASE_LO, lower_32_bits(synsus->pay_dma));
	synsus_writel(synsus, SYNSUS_REG_PAY_BASE_HI, upper_32_bits(synsus->pay_dma));
	synsus_writel(synsus, SYNSUS_REG_VER_BASE_LO, lower_32_bits(synsus->ver_dma));
	synsus_writel(synsus, SYNSUS_REG_VER_BASE_HI, upper_32_bits(synsus->ver_dma));

	synsus_writel(synsus, SYNSUS_REG_PROP_BASE_LO, lower_32_bits(synsus->prop_dma));
	synsus_writel(synsus, SYNSUS_REG_PROP_BASE_HI, upper_32_bits(synsus->prop_dma));
	synsus_writel(synsus, SYNSUS_REG_PROP_DEPTH_LOG2, synsus->info.prop_depth_log2);
	/* Start from wherever the NIC is: after a reset both indices are 0. */
	synsus->producer = synsus_readl(synsus, SYNSUS_REG_PROP_CONSUMER);
	synsus->own_free = synsus->producer;      /* nothing of ours is on its way */
	synsus->producer_stale = false;
	synsus_writel(synsus, SYNSUS_REG_PROP_PRODUCER, synsus->producer);
	synsus_writel(synsus, SYNSUS_REG_PROP_CONTROL, SYNSUS_PROP_CTRL_ENABLE);

	synsus->next_seq = synsus_readq_pair(synsus, SYNSUS_REG_SEQ_LO);
	synsus->woken_seq = synsus->next_seq - 1;
	synsus->out_read = synsus->out_next;
	synsus_writel(synsus, SYNSUS_REG_DLV_CONTROL, SYNSUS_DLV_CTRL_PAYLOAD | SYNSUS_DLV_CTRL_VERDICT);
	mutex_unlock(&synsus->lock);
}

void synsus_rings_hw_teardown(struct mqnic_app_synsus *synsus)
{
	mutex_lock(&synsus->lock);
	synsus_core_stop(synsus);
	synsus_writel(synsus, SYNSUS_REG_PROP_CONTROL, 0);
	synsus_writel(synsus, SYNSUS_REG_DLV_CONTROL, 0);
	mutex_unlock(&synsus->lock);
	/* let any descriptor already handed to the DMA engine complete */
	msleep(20);
}

/* The record read() is waiting for has landed. seq never repeats, and every
 * slot is primed with ~0, so equality is the whole freshness test. */
bool synsus_record_ready(struct mqnic_app_synsus *synsus)
{
	u64 seq = READ_ONCE(synsus->next_seq);
	const u8 *rec = synsus_record_ptr(synsus, seq);
	bool ready = synsus_record_seq(rec) == seq;

	if (ready)
		smp_rmb();  /* the seq field, then the rest of the record */
	return ready;
}

/* The record read() is waiting for has landed, or has already been
 * overwritten by a later one (the slot holds a larger seq): either way the
 * reader must run. Waiting on synsus_record_ready alone hung read() for good
 * (S4, 2026-10-06, twice): the poller woke the reader for seq S, the reader
 * did not get a CPU for > 2 ms, S was overwritten, the wait's condition was
 * false again and the poller, having woken S once, never woke it again. */
bool synsus_record_due(struct mqnic_app_synsus *synsus)
{
	u64 seq = READ_ONCE(synsus->next_seq);
	u64 have = synsus_record_seq(synsus_record_ptr(synsus, seq));

	return have != ~0ULL && (s64)(have - seq) >= 0;
}

/* read()'s next outcome has been posted, or lapped (it skips ahead): for the
 * wait and poll(), so it changes nothing. */
bool synsus_outcome_due(struct mqnic_app_synsus *synsus)
{
	u64 want = READ_ONCE(synsus->out_read);
	u64 have = READ_ONCE(synsus->out_ring[want % SYNSUS_OUTCOME_SLOTS].seq);

	return have != ~0ULL && (s64)(have - want) >= 0;
}

/* The control plane settled a round (SYNSUS_IOC_POST_OUTCOME): the next slot,
 * its body first and the seq last, then the readers. Caller holds synsus->lock. */
int synsus_outcome_post(struct mqnic_app_synsus *synsus, const struct synsus_outcome *o)
{
	struct synsus_outcome *slot = &synsus->out_ring[synsus->out_next % SYNSUS_OUTCOME_SLOTS];

	if (o->outcome < SYNSUS_OUTCOME_COMMITTED || o->outcome > SYNSUS_OUTCOME_UNKNOWN || o->committed > o->sent)
		return -EINVAL;
	WRITE_ONCE(slot->seq, ~0ULL);       /* a reader polling this slot sees no half entry */
	smp_wmb();
	*slot = *o;
	slot->seq = ~0ULL;
	smp_wmb();
	WRITE_ONCE(slot->seq, synsus->out_next);
	synsus->out_next++;
	wake_up_interruptible(&synsus->wq);
	return 0;
}
