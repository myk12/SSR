// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * synsus_control.c - the core's registers on behalf of user space.
 *
 *   ioctls   what a program does: configure the cluster and the round,
 *            enable / activate / disable / reboot the core, the watchdog,
 *            read the status and the counters, recover the proposal ring,
 *            delivery and read() / write() modes, the read() cursor (synsus_uapi.h)
 *   sysfs    what a person does at the shell: identity, core_status, fault,
 *            counters, scratch
 *
 * Nothing here decides anything. Run ids and membership come from the
 * control plane (control/); this file writes them into the registers.
 */

#include <linux/delay.h>
#include <linux/fs.h>
#include <linux/slab.h>
#include <linux/sysfs.h>
#include <linux/uaccess.h>

#include "synsus_drv.h"

/* ----------------------------------------------------------------- ioctls */

/* Enable the core without joining a run: the timing arms and CUR_ROUND starts
 * following the PHC. While the core is disabled CUR_ROUND reads 0
 * (synsus_core.v holds round_id_reg at 0 until i_enable), so anything that wants
 * "the current round" - an activation relative to now, the coordinator picking
 * an effective round for the cluster - has to go through here first.
 * Caller holds synsus->lock. -EIO if halted (REBOOT first), -ETIMEDOUT if the
 * timing does not arm; it normally does within a microsecond. */
static int synsus_core_arm(struct mqnic_app_synsus *synsus)
{
	unsigned long deadline = jiffies + HZ / 10;
	u32 st;

	synsus_writel(synsus, SYNSUS_REG_CORE_CONTROL, SYNSUS_CORE_CTRL_ENABLE);
	for (;;) {
		st = synsus_readl(synsus, SYNSUS_REG_CORE_STATUS);
		if (st & SYNSUS_CORE_STATUS_HALTED)
			return -EIO;
		if (st & SYNSUS_CORE_STATUS_TIMING_ARMED)
			return 0;
		if (time_after(jiffies, deadline))
			return -ETIMEDOUT;
		usleep_range(5, 20);
	}
}

/* Clear the enable and wait for the run to end. A running core leaves at the
 * next round boundary, not on the write (rtl/synsus_core.v, THE STOP: its round
 * finishes, so its peers see a clean leave), and until then it still DMAs
 * pages and records and synsus_csr refuses the 0x040 block. A round is at most
 * tens of microseconds; 10 ms means the core is not stopping. Caller holds
 * synsus->lock. */
int synsus_core_stop(struct mqnic_app_synsus *synsus)
{
	unsigned long deadline = jiffies + HZ / 100 + 1;

	synsus_writel(synsus, SYNSUS_REG_CORE_CONTROL, 0);
	while (synsus_readl(synsus, SYNSUS_REG_CORE_STATUS) & SYNSUS_CORE_STATUS_RUNNING) {
		if (time_after(jiffies, deadline)) {
			dev_warn(synsus->dev, "core still running 10 ms after the enable cleared\n");
			return -ETIMEDOUT;
		}
		usleep_range(5, 20);
	}
	return 0;
}

static int synsus_ioc_enable(struct mqnic_app_synsus *synsus)
{
	int ret;

	mutex_lock(&synsus->lock);
	ret = synsus_core_arm(synsus);
	mutex_unlock(&synsus->lock);
	return ret;
}

/* The cluster and the round, from synsusd, into the 0x040 block: the core is
 * disabled first because the block refuses writes otherwise. The rings were
 * allocated at their largest at probe; CONFIGURE only cuts them as synsusd's
 * geometry says (docs/rev104.md 2) and refuses a cut that does not fit.
 * Nothing is reallocated, so a process that has the rings mapped keeps valid
 * mappings (rev103 reallocated here when N changed, but compared a size
 * nothing recomputed, so the branch never ran - and had it run, it would have
 * freed pages still mapped). Held off proposing and reading meanwhile. */
static int synsus_ioc_configure(struct mqnic_app_synsus *synsus, void __user *uarg)
{
	struct synsus_info *inf = &synsus->info;
	struct synsus_config c;
	unsigned long deadline;
	u32 dlv;
	int ret = 0;

	if (copy_from_user(&c, uarg, sizeof(c)))
		return -EFAULT;
	if (c.node_count < 1 || c.node_count > inf->node_count_max ||
	    c.region_shift < SYNSUS_PAGE_SHIFT || c.region_shift > inf->region_shift_max ||
	    c.pay_depth_log2 > inf->pay_depth_log2_max ||
	    (((u64)c.node_count << c.region_shift) << c.pay_depth_log2) > inf->pay_ring_bytes ||
	    c.frags_per_round > (1u << (c.region_shift - SYNSUS_PAGE_SHIFT)) ||
	    c.prop_depth_log2 < 1 || c.prop_depth_log2 > inf->prop_depth_log2_max ||
	    c.pipe_depth < 1 || c.pipe_depth > inf->pipe_depth_max)
		return -EINVAL;

	mutex_lock(&synsus->prop_lock);
	mutex_lock(&synsus->read_lock);
	mutex_lock(&synsus->lock);
	synsus_core_stop(synsus);
	/* CFG_PAY_GEOMETRY moves every page's address: it takes a write only
	 * with payload delivery off. The core is off, so nothing is arriving. */
	dlv = synsus_readl(synsus, SYNSUS_REG_DLV_CONTROL);
	synsus_writel(synsus, SYNSUS_REG_DLV_CONTROL, 0);
	synsus_writel(synsus, SYNSUS_REG_CFG_NODE, (c.node_count << 8) | c.node_id);
	synsus_writel(synsus, SYNSUS_REG_CFG_QUORUM, c.quorum);
	synsus_writel(synsus, SYNSUS_REG_CFG_SRC_MAC_LO, get_unaligned_be32(c.src_mac + 2));
	synsus_writel(synsus, SYNSUS_REG_CFG_SRC_MAC_HI, get_unaligned_be16(c.src_mac));
	synsus_writel(synsus, SYNSUS_REG_CFG_ROUND_NS, c.round_ns);
	synsus_writel(synsus, SYNSUS_REG_CFG_ROUNDS_PER_SEC, c.rounds_per_sec);
	synsus_writel(synsus, SYNSUS_REG_CFG_TX_START_NS, c.tx_start_ns);
	synsus_writel(synsus, SYNSUS_REG_CFG_CTRL_DEADLINE_NS, c.ctrl_deadline_ns);
	synsus_writel(synsus, SYNSUS_REG_CFG_PAY_CUTOFF_NS, c.pay_cutoff_ns);
	synsus_writel(synsus, SYNSUS_REG_CFG_PACE_PERIOD, c.pace_period);
	synsus_writel(synsus, SYNSUS_REG_CFG_PAY_GAP, c.pay_gap);
	synsus_writel(synsus, SYNSUS_REG_CFG_FRAGS_PER_ROUND, c.frags_per_round);
	synsus_writel(synsus, SYNSUS_REG_CFG_PROBE, c.probe);
	synsus_writel(synsus, SYNSUS_REG_CFG_PIPE_DEPTH, c.pipe_depth);
	synsus_writel(synsus, SYNSUS_REG_CFG_PAY_PRE_END_NS, c.pay_pre_end_ns);
	synsus_writel(synsus, SYNSUS_REG_CFG_ROUND_OFFSET_LO, lower_32_bits(c.round_offset));
	synsus_writel(synsus, SYNSUS_REG_CFG_ROUND_OFFSET_HI, upper_32_bits(c.round_offset));
	synsus_writel(synsus, SYNSUS_REG_CFG_PAY_GEOMETRY, c.region_shift | (c.pay_depth_log2 << 8));

	/* The proposal ring's depth moves every entry's address too: empty it
	 * first (a flush: the consumer jumps to the producer), then the depth. */
	synsus_writel(synsus, SYNSUS_REG_PROP_CONTROL, SYNSUS_PROP_CTRL_ENABLE | SYNSUS_PROP_CTRL_FLUSH);
	deadline = jiffies + HZ;
	while (synsus_readl(synsus, SYNSUS_REG_PROP_STATUS) & SYNSUS_PROP_STATUS_PENDING) {
		if (time_after(jiffies, deadline)) {
			ret = -ETIMEDOUT;
			break;
		}
		usleep_range(5, 20);
	}
	if (!ret) {
		synsus_writel(synsus, SYNSUS_REG_PROP_DEPTH_LOG2, c.prop_depth_log2);
		inf->prop_depth_log2 = c.prop_depth_log2;
		synsus_datapath_follow_producer(synsus);
	}
	synsus_writel(synsus, SYNSUS_REG_DLV_CONTROL, dlv);
	if (!ret)
		ret = synsus_read_identity(synsus);
	if (!ret && inf->round_offset != c.round_offset) {
		dev_err(synsus->dev, "CFG_ROUND_OFFSET did not take: reads %llu\n", inf->round_offset);
		ret = -EIO;
	}
	if (!ret && (inf->region_shift != c.region_shift || inf->pay_depth_log2 != c.pay_depth_log2)) {
		dev_err(synsus->dev, "CFG_PAY_GEOMETRY did not take: GEOMETRY says 2^%u / 2^%u\n",
			inf->region_shift, inf->pay_depth_log2);
		ret = -EIO;
	}
	mutex_unlock(&synsus->lock);
	mutex_unlock(&synsus->read_lock);
	mutex_unlock(&synsus->prop_lock);
	if (!ret)
		dev_info(synsus->dev, "configured: node %u of %u, quorum %u, round %u ns, ctrl %u..%u ns, cutoff %u ns, %u frags, "
			 "region 2^%u x 2^%u rounds, proposal ring 2^%u, round offset %llu\n",
			 c.node_id, c.node_count, c.quorum, c.round_ns, c.tx_start_ns,
			 c.ctrl_deadline_ns, c.pay_cutoff_ns, c.frags_per_round,
			 c.region_shift, c.pay_depth_log2, c.prop_depth_log2, c.round_offset);
	return ret;
}

static int synsus_ioc_activate(struct mqnic_app_synsus *synsus, void __user *uarg)
{
	struct synsus_activate a;
	u64 eff;
	int ret;

	if (copy_from_user(&a, uarg, sizeof(a)))
		return -EFAULT;
	mutex_lock(&synsus->lock);
	eff = a.effective_round;
	if (eff) {
		/* The D rounds before E are kept free of payload only if the activation
		 * is pending when the first of them opens; one more round of margin for
		 * the writes below (D = CFG_PIPE_DEPTH, docs/pipeline.md). A control plane whose commit arrived this late retries with
		 * a later E (count_ack.md 12). CUR_ROUND reads 0 while the core is
		 * disabled, which passes: nothing is on the wire then. */
		u64 cur = synsus_readq_pair(synsus, SYNSUS_REG_CUR_ROUND_LO);

		if (cur + synsus_readl(synsus, SYNSUS_REG_CFG_PIPE_DEPTH) + 2 > eff) {
			mutex_unlock(&synsus->lock);
			return -ETIME;
		}
	} else {
		ret = synsus_core_arm(synsus);
		if (ret) {
			mutex_unlock(&synsus->lock);
			return ret;
		}
		eff = synsus_readq_pair(synsus, SYNSUS_REG_CUR_ROUND_LO) + a.rounds_ahead;
	}
	synsus_writel(synsus, SYNSUS_REG_CFG_RUN_ID, a.run_id);
	synsus_writel(synsus, SYNSUS_REG_CFG_MEMBERSHIP, a.membership);
	synsus_writel(synsus, SYNSUS_REG_CFG_EFF_ROUND_LO, lower_32_bits(eff));
	synsus_writel(synsus, SYNSUS_REG_CFG_EFF_ROUND_HI, upper_32_bits(eff));
	synsus_writel(synsus, SYNSUS_REG_CORE_CONTROL, SYNSUS_CORE_CTRL_ENABLE | SYNSUS_CORE_CTRL_ACTIVATE);
	mutex_unlock(&synsus->lock);
	/* dev_dbg, not dev_info: the lab hosts have a 115200-baud serial console
	 * at loglevel 7, and an info line there is ~9 ms with this CPU stuck in
	 * it - on the recovery's critical path, and long enough to starve the
	 * watchdog's kick thread into a leave (2026-10-08) */
	dev_dbg(synsus->dev, "activate: run 0x%x membership 0x%02x at round %llu\n",
		a.run_id, a.membership, eff);
	return 0;
}

static int synsus_ioc_get_status(struct mqnic_app_synsus *synsus, void __user *uarg)
{
	struct synsus_status s;
	int k;

	mutex_lock(&synsus->lock);
	s.core_status = synsus_readl(synsus, SYNSUS_REG_CORE_STATUS);
	s.cur_run_id = synsus_readl(synsus, SYNSUS_REG_CUR_RUN_ID);
	s.sound_set = synsus_readl(synsus, SYNSUS_REG_CUR_SOUND_SET) & 0xff;
	s.membership = synsus_readl(synsus, SYNSUS_REG_CUR_MEMBERSHIP) & 0xff;
	s.cur_round = synsus_readq_pair(synsus, SYNSUS_REG_CUR_ROUND_LO);
	s.round_count = synsus_readq_pair(synsus, SYNSUS_REG_ROUND_COUNT_LO);
	s.commit_count = synsus_readq_pair(synsus, SYNSUS_REG_COMMIT_COUNT_LO);
	s.halt_count = synsus_readl(synsus, SYNSUS_REG_HALT_COUNT);
	s.halt_reason = synsus_readl(synsus, SYNSUS_REG_HALT_REASON);
	s.halt_round = synsus_readq_pair(synsus, SYNSUS_REG_HALT_ROUND_LO);
	s.halt_witness = synsus_readl(synsus, SYNSUS_REG_HALT_WITNESS) & 0xff;
	s.halt_membership = synsus_readl(synsus, SYNSUS_REG_HALT_MEMBERSHIP) & 0xff;
	s.halt_sound_set = synsus_readl(synsus, SYNSUS_REG_HALT_SOUND_SET) & 0xffff;
	s.halt_self_ack = synsus_readq_pair(synsus, SYNSUS_REG_HALT_SELF_ACK_LO);
	s.fault = synsus_readl(synsus, SYNSUS_REG_FAULT);
	s.prop_status = synsus_readl(synsus, SYNSUS_REG_PROP_STATUS);
	s.prop_producer = synsus_readl(synsus, SYNSUS_REG_PROP_PRODUCER);
	s.prop_consumer = synsus_readl(synsus, SYNSUS_REG_PROP_CONSUMER);
	s.dlv_status = synsus_readl(synsus, SYNSUS_REG_DLV_STATUS);
	s.seq = synsus_readq_pair(synsus, SYNSUS_REG_SEQ_LO);
	/* the probes are ns only since RB 0xA00 (no HI word): sec reads as 0 */
	s.tx_ctrl_tod = synsus_readl(synsus, SYNSUS_REG_TX_CTRL_TOD_LO);
	s.tx_mac_tod = synsus_readl(synsus, SYNSUS_REG_TX_MAC_TOD_LO);
	for (k = 0; k < 8; k++) {
		s.rx_mac_tod[k] = synsus_readl(synsus, SYNSUS_REG_RX_MAC_TOD_LO(k));
		s.rx_ladder_tod[k] = synsus_readl(synsus, SYNSUS_REG_RX_LADDER_TOD_LO(k));
	}
	mutex_unlock(&synsus->lock);
	return copy_to_user(uarg, &s, sizeof(s)) ? -EFAULT : 0;
}

static int synsus_ioc_get_counters(struct mqnic_app_synsus *synsus, void __user *uarg)
{
	struct synsus_counters *c;
	int i, ret;

	c = kmalloc(sizeof(*c), GFP_KERNEL);
	if (!c)
		return -ENOMEM;
	mutex_lock(&synsus->lock);
	for (i = 0; i < SYNSUS_COUNTERS_WORDS; i++)
		c->w[i] = synsus_readl(synsus, SYNSUS_COUNTERS_BASE + 4 * i);
	mutex_unlock(&synsus->lock);
	ret = copy_to_user(uarg, c, sizeof(*c)) ? -EFAULT : 0;
	kfree(c);
	return ret;
}

/* FLUSH drops every entry not yet on the wire; CLEAR_ERROR re-reads from the
 * failed entry. Both pulse a bit and wait for the engine to settle. */
static int synsus_ioc_prop_recover(struct mqnic_app_synsus *synsus, u32 bit)
{
	unsigned long deadline = jiffies + HZ;
	int ret = 0;

	mutex_lock(&synsus->prop_lock);
	mutex_lock(&synsus->lock);
	synsus_writel(synsus, SYNSUS_REG_PROP_CONTROL, SYNSUS_PROP_CTRL_ENABLE | bit);
	while (synsus_readl(synsus, SYNSUS_REG_PROP_STATUS) & SYNSUS_PROP_STATUS_PENDING) {
		if (time_after(jiffies, deadline)) {
			ret = -ETIMEDOUT;
			goto out;
		}
		usleep_range(5, 20);
	}
	synsus_datapath_follow_producer(synsus);
out:
	mutex_unlock(&synsus->lock);
	mutex_unlock(&synsus->prop_lock);
	return ret;
}

static int synsus_ioc_set_delivery(struct mqnic_app_synsus *synsus, void __user *uarg)
{
	u32 v;

	if (copy_from_user(&v, uarg, sizeof(v)))
		return -EFAULT;
	mutex_lock(&synsus->lock);
	synsus_writel(synsus, SYNSUS_REG_DLV_CONTROL, v & (SYNSUS_DLV_CTRL_PAYLOAD | SYNSUS_DLV_CTRL_VERDICT));
	mutex_unlock(&synsus->lock);
	return 0;
}

static void synsus_core_control_reg(struct mqnic_app_synsus *synsus, u32 reg, u32 value)
{
	mutex_lock(&synsus->lock);
	synsus_writel(synsus, reg, value);
	mutex_unlock(&synsus->lock);
}

static void synsus_core_control(struct mqnic_app_synsus *synsus, u32 value)
{
	synsus_core_control_reg(synsus, SYNSUS_REG_CORE_CONTROL, value);
}

long synsus_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct mqnic_app_synsus *synsus = file->private_data;
	void __user *uarg = (void __user *)arg;

	switch (cmd) {
	case SYNSUS_IOC_GET_INFO:
		return copy_to_user(uarg, &synsus->info, sizeof(synsus->info)) ? -EFAULT : 0;
	case SYNSUS_IOC_ACTIVATE:
		return synsus_ioc_activate(synsus, uarg);
	case SYNSUS_IOC_REBOOT:
		synsus_core_control(synsus, SYNSUS_CORE_CTRL_ENABLE | SYNSUS_CORE_CTRL_REBOOT);
		return 0;
	case SYNSUS_IOC_SET_WATCHDOG: {
		u32 v;

		if (get_user(v, (u32 __user *)uarg))
			return -EFAULT;
		synsus_core_control_reg(synsus, SYNSUS_REG_CORE_WATCHDOG, v & 0xffffff);
		return 0;
	}
	case SYNSUS_IOC_KICK:
		synsus_writel(synsus, SYNSUS_REG_CORE_KICK, 1);     /* one posted write: no lock, no read */
		return 0;
	case SYNSUS_IOC_DISABLE: {
		int ret;

		mutex_lock(&synsus->lock);
		ret = synsus_core_stop(synsus);
		mutex_unlock(&synsus->lock);
		return ret;
	}
	case SYNSUS_IOC_GET_STATUS:
		return synsus_ioc_get_status(synsus, uarg);
	case SYNSUS_IOC_GET_COUNTERS:
		return synsus_ioc_get_counters(synsus, uarg);
	case SYNSUS_IOC_PROP_FLUSH:
		return synsus_ioc_prop_recover(synsus, SYNSUS_PROP_CTRL_FLUSH);
	case SYNSUS_IOC_PROP_CLEAR_ERR:
		return synsus_ioc_prop_recover(synsus, SYNSUS_PROP_CTRL_CLEAR_ERROR);
	case SYNSUS_IOC_SET_DELIVERY:
		return synsus_ioc_set_delivery(synsus, uarg);
	case SYNSUS_IOC_RESET_CURSOR:
		synsus_datapath_reset_cursor(synsus);
		return 0;
	case SYNSUS_IOC_ENABLE:
		return synsus_ioc_enable(synsus);
	case SYNSUS_IOC_CONFIGURE:
		return synsus_ioc_configure(synsus, uarg);
	case SYNSUS_IOC_SET_TX_MODE: {
		u32 mode;

		if (get_user(mode, (u32 __user *)uarg))
			return -EFAULT;
		if (mode != SYNSUS_TX_MODE_LAZY && mode != SYNSUS_TX_MODE_REG_READS)
			return -EINVAL;
		mutex_lock(&synsus->prop_lock);
		synsus->tx_mode = mode;
		WRITE_ONCE(synsus->producer_stale, true);      /* LAZY resumes from the registers */
		mutex_unlock(&synsus->prop_lock);
		return 0;
	}
	case SYNSUS_IOC_POST_OUTCOME: {
		struct synsus_outcome o;
		int ret;

		if (copy_from_user(&o, uarg, sizeof(o)))
			return -EFAULT;
		mutex_lock(&synsus->lock);
		ret = synsus_outcome_post(synsus, &o);
		mutex_unlock(&synsus->lock);
		return ret;
	}
	case SYNSUS_IOC_SET_RX_BATCH: {
		u32 n;

		if (get_user(n, (u32 __user *)uarg))
			return -EFAULT;
		if (n < 1 || n > 64)
			return -EINVAL;
		mutex_lock(&synsus->read_lock);
		synsus->rx_batch = n;
		mutex_unlock(&synsus->read_lock);
		return 0;
	}
	default:
		return -ENOTTY;
	}
}

/* ------------------------------------------------------------------ sysfs */

static ssize_t identity_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct mqnic_app_synsus *synsus = dev_get_drvdata(dev);
	struct synsus_info *i = &synsus->info;

	return sysfs_emit(buf, "node %u of %u, round %u ns, page %u, region 2^%u, rings 2^%u/2^%u/2^%u, /dev/synsus%d\n",
			  i->node_id, i->node_count, i->round_ns, i->page_bytes, i->region_shift,
			  i->prop_depth_log2, i->pay_depth_log2, i->ver_depth_log2, synsus->minor);
}
static DEVICE_ATTR_RO(identity);

static ssize_t core_status_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct mqnic_app_synsus *synsus = dev_get_drvdata(dev);
	u32 st, run, sound;
	u64 round, commits;

	mutex_lock(&synsus->lock);
	st = synsus_readl(synsus, SYNSUS_REG_CORE_STATUS);
	run = synsus_readl(synsus, SYNSUS_REG_CUR_RUN_ID);
	sound = synsus_readl(synsus, SYNSUS_REG_CUR_SOUND_SET);
	round = synsus_readq_pair(synsus, SYNSUS_REG_CUR_ROUND_LO);
	commits = synsus_readq_pair(synsus, SYNSUS_REG_COMMIT_COUNT_LO);
	mutex_unlock(&synsus->lock);
	return sysfs_emit(buf, "status 0x%02x run 0x%x sound 0x%02x round %llu commits %llu\n",
			  st, run, sound & 0xff, round, commits);
}
static DEVICE_ATTR_RO(core_status);

static ssize_t fault_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct mqnic_app_synsus *synsus = dev_get_drvdata(dev);
	u32 val;

	mutex_lock(&synsus->lock);
	val = synsus_readl(synsus, SYNSUS_REG_FAULT);
	mutex_unlock(&synsus->lock);
	return sysfs_emit(buf, "0x%08x\n", val);
}
static DEVICE_ATTR_RO(fault);

static ssize_t counters_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	static const struct { u32 reg; const char *name; } tbl[] = {
		{ SYNSUS_REG_ROUND_COUNT_LO, "rounds" }, { SYNSUS_REG_COMMIT_COUNT_LO, "commits" },
		{ SYNSUS_REG_HALT_COUNT, "halts" }, { SYNSUS_REG_TIME_FAULT_COUNT, "time_faults" },
		{ SYNSUS_REG_TX_CTRL_FRAMES, "tx_ctrl" }, { SYNSUS_REG_TX_PAY_FRAMES, "tx_pay" },
		{ SYNSUS_REG_TX_EMPTY, "tx_empty" }, { SYNSUS_REG_TX_OVERRUN, "tx_overrun" },
		{ SYNSUS_REG_TX_MISSED, "tx_missed" }, { SYNSUS_REG_TX_HOST_FRAMES, "tx_host" },
		{ SYNSUS_REG_RX_FRAMES, "rx_frames" }, { SYNSUS_REG_RX_ACCEPT, "rx_accept" },
		{ SYNSUS_REG_RX_CTRL, "rx_ctrl" }, { SYNSUS_REG_RX_MALFORMED, "rx_malformed" },
		{ SYNSUS_REG_RX_CTRL_LATE, "rx_ctrl_late" }, { SYNSUS_REG_RX_WINDOW_DROP, "rx_window_drop" },
		{ SYNSUS_REG_RX_MEMBER_DROP, "rx_member_drop" }, { SYNSUS_REG_RX_SOUND_DROP, "rx_sound_drop" },
		{ SYNSUS_REG_RX_RUN_DROP, "rx_run_drop" }, { SYNSUS_REG_RX_ROUND_DROP, "rx_round_drop" },
		{ SYNSUS_REG_RX_ACK_DISAGREE, "rx_ack_disagree" }, { SYNSUS_REG_RX_HOST_FRAMES, "rx_host" },
		{ SYNSUS_REG_PROP_READS, "prop_reads" }, { SYNSUS_REG_PROP_READ_ERRORS, "prop_read_errors" },
		{ SYNSUS_REG_STAGE_PUSH, "stage_push" }, { SYNSUS_REG_STAGE_FULL, "stage_full" },
		{ SYNSUS_REG_PAY_DESC, "pay_desc" }, { SYNSUS_REG_PAY_CPL, "pay_cpl" },
		{ SYNSUS_REG_PAY_ERR, "pay_err" }, { SYNSUS_REG_PAY_STARVE, "pay_starve" },
		{ SYNSUS_REG_PRES_LATE, "pres_late" }, { SYNSUS_REG_PRES_ERR, "pres_err" },
		{ SYNSUS_REG_VERDICT_RECORDS, "verdict_records" }, { SYNSUS_REG_VERDICT_ERR, "verdict_err" },
		{ SYNSUS_REG_VERDICT_OVERFLOW, "verdict_overflow" }, { SYNSUS_REG_VERDICT_STALE, "verdict_stale" },
	};
	struct mqnic_app_synsus *synsus = dev_get_drvdata(dev);
	ssize_t n = 0;
	int i;

	mutex_lock(&synsus->lock);
	for (i = 0; i < ARRAY_SIZE(tbl); i++)
		n += sysfs_emit_at(buf, n, "%s %u\n", tbl[i].name, synsus_readl(synsus, tbl[i].reg));
	mutex_unlock(&synsus->lock);
	return n;
}
static DEVICE_ATTR_RO(counters);

static ssize_t scratch_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct mqnic_app_synsus *synsus = dev_get_drvdata(dev);
	u32 val;

	mutex_lock(&synsus->lock);
	val = synsus_readl(synsus, SYNSUS_REG_SCRATCH);
	mutex_unlock(&synsus->lock);
	return sysfs_emit(buf, "0x%08x\n", val);
}
static ssize_t scratch_store(struct device *dev, struct device_attribute *attr, const char *buf, size_t count)
{
	struct mqnic_app_synsus *synsus = dev_get_drvdata(dev);
	u32 val;
	int ret;

	ret = kstrtou32(buf, 0, &val);
	if (ret)
		return ret;
	mutex_lock(&synsus->lock);
	synsus_writel(synsus, SYNSUS_REG_SCRATCH, val);
	mutex_unlock(&synsus->lock);
	return count;
}
static DEVICE_ATTR_RW(scratch);

static struct attribute *synsus_attrs[] = {
	&dev_attr_identity.attr,
	&dev_attr_core_status.attr,
	&dev_attr_fault.attr,
	&dev_attr_counters.attr,
	&dev_attr_scratch.attr,
	NULL,
};

const struct attribute_group synsus_attr_group = {
	.attrs = synsus_attrs,
};
