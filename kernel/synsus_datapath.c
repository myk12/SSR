// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * synsus_datapath.c - /dev/synsusN: the rings handed to user space, two ways.
 *
 *   THE KERNEL-MEDIATED PATH
 *     write()   one proposal piece, or a batch of k whole pieces, -> ring entries
 *               -> one doorbell
 *     read()    the next decided round: struct synsus_delivery + the payload of
 *               every committed peer, copied out of the payload ring
 *     poll()    POLLIN when read() would not block
 *     A kernel thread polls the verdict ring every poll_us while a read() or
 *     poll() waits (and POLLER_LINGER after it, or always with poll_always) and
 *     wakes readers; the app block has no interrupt.
 *
 *   THE ZERO-COPY PATH
 *     mmap()    the three rings and the register page, at the offsets of
 *               synsus_uapi.h. The process does the rest itself.
 *
 * This file also owns the character device itself: the class and the device
 * numbers (module init/exit) and one cdev + poller per NIC (add/remove).
 */

#include <linux/delay.h>
#include <linux/fs.h>
#include <linux/idr.h>
#include <linux/kthread.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/poll.h>
#include <linux/slab.h>
#include <linux/uaccess.h>
#include <linux/version.h>

#include "synsus_drv.h"

static unsigned int poll_us = 5;
module_param(poll_us, uint, 0644);
MODULE_PARM_DESC(poll_us, "verdict poller period in microseconds for the read() path (0 = busy)");

static dev_t synsus_devt_base;
static struct class *synsus_class;
static DEFINE_IDA(synsus_minor_ida);

/* open() finds the device by minor here, not through the cdev (which is
 * allocated on its own and tells nothing about us); remove() clears the slot
 * before deleting the cdev, so an open racing a removal gets ENODEV. */
static DEFINE_MUTEX(synsus_table_lock);
static struct mqnic_app_synsus *synsus_by_minor[SYNSUS_MAX_DEVICES];

/* Every file operation runs under synsus->life for reading; remove() takes it
 * for writing once it has marked the device dead and woken the sleepers,
 * so when it has the lock nothing of ours is executing. */
#define SYNSUS_FOP_ENTER(synsus)						\
	do {								\
		down_read(&(synsus)->life);				\
		if (READ_ONCE((synsus)->dead)) {				\
			up_read(&(synsus)->life);				\
			return -ENODEV;					\
		}							\
	} while (0)
#define SYNSUS_FOP_EXIT(synsus)	up_read(&(synsus)->life)

/* ------------------------------------------------------------- the poller */

/* The poller is for the read() path only, and it polls only while that path
 * is in use: while someone sleeps on wq (a blocked read(), a poll() or epoll
 * registration) or for POLLER_LINGER after a read()/poll() kicked it (which
 * covers the moment between the kick and the sleeper's enqueue, and the gap
 * between back-to-back reads). Until 2026-10-07 it polled from probe to remove:
 * a wake-up every 5-10 us, ~20 % of a core and ~60k timer interrupts a second
 * on every host, with nobody reading (the zero-copy bench never does), on a
 * core the scheduler picks - noise for exactly the measurements that ask for
 * none. */
#define POLLER_LINGER	(msecs_to_jiffies(10) + 1)

/* poll_always=1: the poller as it was until 2026-10-07, polling from probe to remove whether anyone reads or
 * not (the host-path experiment, E3; the author: the hosts' natural noise, our own included). Read at least every 100 ms by a sleeping
 * poller, so it can be switched at run time. */
static bool poll_always;
module_param(poll_always, bool, 0644);
MODULE_PARM_DESC(poll_always, "poll the verdict ring all the time, as before 2026-10-07 (default: only while the read() path is used)");

static bool synsus_poller_wanted(struct mqnic_app_synsus *synsus)
{
	return READ_ONCE(poll_always) || waitqueue_active(&synsus->wq) ||
	       time_before(jiffies, READ_ONCE(synsus->poll_kick) + POLLER_LINGER);
}

static void synsus_poller_kick(struct mqnic_app_synsus *synsus)
{
	WRITE_ONCE(synsus->poll_kick, jiffies);
	wake_up(&synsus->poller_wq);
}

static int synsus_poller_fn(void *arg)
{
	struct mqnic_app_synsus *synsus = arg;

	while (!kthread_should_stop()) {
		u64 seq = READ_ONCE(synsus->next_seq);

		if (!synsus_poller_wanted(synsus)) {
			wait_event_interruptible_timeout(synsus->poller_wq, synsus_poller_wanted(synsus) || kthread_should_stop(),
							 msecs_to_jiffies(100));
			continue;
		}

		if (seq != synsus->woken_seq && synsus_record_due(synsus)) {
			synsus->woken_seq = seq;
			wake_up_interruptible(&synsus->wq);
		}
		if (poll_us)
			usleep_range(poll_us, poll_us * 2);
		else
			cond_resched();
	}
	return 0;
}

/* ------------------------------------------------- write(): one piece in */

/* write() costs a syscall, a copy of up to 960 B and a posted doorbell write - and
 * nothing else in the common case. Until 2026-10-06 it also READ three
 * registers on every call (PROP_PRODUCER, PROP_CONSUMER, PROP_STATUS): each
 * a non-posted PCIe round trip, together ~2.5 of its 3.2 us, which capped a
 * single writer at ~290k pieces/s, a third of the NIC's 875k at 8 us / 7.
 * That write() is kept as SYNSUS_TX_MODE_REG_READS (SYNSUS_IOC_SET_TX_MODE), so the
 * two kernel paths can be compared; the default, SYNSUS_TX_MODE_LAZY:
 *   producer   our own copy is the truth while nobody else rings the doorbell;
 *              an mmap() of the proposal ring marks it stale and the next
 *              write() reads the register once (two proposers on one card are
 *              forbidden anyway: their counters fight, see host_driver.md).
 *   room       from own_free, which read() advances as it hands decided
 *              rounds over (local delivery, docs/local_delivery.md): no
 *              register at all. PROP_STATUS is read only while the ring is full. */
/* write(): one piece of 1..SYNSUS_PROPOSAL_PIECE_BYTES, or a BATCH of k whole
 * pieces (n = k x SYNSUS_PROPOSAL_PIECE_BYTES, k > 1): k ring entries for one
 * system call, one lock and one doorbell. At 2 us rounds a node commits up to
 * 4.5 M requests/s, and one write() a request (~0.5 us: the syscall, the lock,
 * the copy, the uncached doorbell) held a producer thread to ~1.7 M/s
 * (2026-10-13); the batch pays the fixed part once. A batch takes what fits:
 * it waits (or EAGAINs) only while the ring has no room at all, then writes
 * min(k, room) entries and returns their bytes, a short write like a pipe's. */
static ssize_t synsus_write_locked(struct mqnic_app_synsus *synsus, struct file *file, const char __user *buf, size_t n)
{
	u32 depth = 1u << synsus->info.prop_depth_log2;
	unsigned long deadline;
	u8 *entry;
	u32 status, want, room, i;
	int ret;

	if (n < 1 || (n > SYNSUS_PROPOSAL_PIECE_BYTES && n % SYNSUS_PROPOSAL_PIECE_BYTES))
		return -EINVAL;
	want = n > SYNSUS_PROPOSAL_PIECE_BYTES ? n / SYNSUS_PROPOSAL_PIECE_BYTES : 1;
	if (want > 1 && synsus->tx_mode == SYNSUS_TX_MODE_REG_READS)
		return -EINVAL;                 /* the naive path stays one piece a call */

	ret = mutex_lock_interruptible(&synsus->prop_lock);
	if (ret)
		return ret;

	if (synsus->tx_mode == SYNSUS_TX_MODE_REG_READS) {
		/* The write() of 2026-09 to 2026-10-06, kept as the naive kernel
		 * path for the comparison: three registers read on every call. The
		 * consumer no longer decides the room (local delivery: an entry is
		 * ours until its round is decided, own_free); it is read for the
		 * cost the comparison measures. */
		synsus->producer = synsus_readl(synsus, SYNSUS_REG_PROP_PRODUCER);
		(void)synsus_readl(synsus, SYNSUS_REG_PROP_CONSUMER);
		status = synsus_readl(synsus, SYNSUS_REG_PROP_STATUS);
		if (status & SYNSUS_PROP_STATUS_ERROR) {
			ret = -EIO;
			goto out;
		}
	} else if (READ_ONCE(synsus->producer_stale)) {
		synsus->producer = synsus_readl(synsus, SYNSUS_REG_PROP_PRODUCER);
		WRITE_ONCE(synsus->producer_stale, false);
	}

	/* Room: producer - own_free < depth, mod 2^32. own_free moves when read()
	 * hands a decided round over, so a writer whose reader stops waits here:
	 * the entries are the log's until then. A NIC stopped on a read error
	 * stops sending, nothing more is decided, the ring fills and the error
	 * surfaces here. */
	deadline = jiffies + HZ;
	while ((u32)(synsus->producer - READ_ONCE(synsus->own_free)) >= depth) {
		status = synsus_readl(synsus, SYNSUS_REG_PROP_STATUS);
		if (status & SYNSUS_PROP_STATUS_ERROR) {
			ret = -EIO;
			goto out;
		}
		if (file->f_flags & O_NONBLOCK) {
			ret = -EAGAIN;
			goto out;
		}
		if (time_after(jiffies, deadline)) {
			ret = -ETIMEDOUT;
			goto out;
		}
		usleep_range(2, 10);
	}

	room = depth - (u32)(synsus->producer - READ_ONCE(synsus->own_free));
	if (want > room)
		want = room;
	for (i = 0; i < want; i++) {
		size_t len = n > SYNSUS_PROPOSAL_PIECE_BYTES ? SYNSUS_PROPOSAL_PIECE_BYTES : n;

		entry = synsus_prop_entry(synsus, synsus->producer + i);
		memset(entry, 0, SYNSUS_PROPOSAL_PAYLOAD_OFF);      /* the header row belongs to the FPGA */
		if (copy_from_user(entry + SYNSUS_PROPOSAL_PAYLOAD_OFF, buf + (size_t)i * SYNSUS_PROPOSAL_PIECE_BYTES, len))
			break;
		if (len < SYNSUS_PROPOSAL_PIECE_BYTES)
			memset(entry + SYNSUS_PROPOSAL_PAYLOAD_OFF + len, 0, SYNSUS_PROPOSAL_PIECE_BYTES - len);
	}
	if (i == 0) {
		ret = -EFAULT;
		goto out;
	}

	wmb();                                          /* the entries, then the doorbell */
	synsus->producer += i;
	synsus_writel(synsus, SYNSUS_REG_PROP_PRODUCER, synsus->producer);
	ret = n > SYNSUS_PROPOSAL_PIECE_BYTES ? (ssize_t)i * SYNSUS_PROPOSAL_PIECE_BYTES : (ssize_t)n;
out:
	mutex_unlock(&synsus->prop_lock);
	return ret;
}

/* After a flush the NIC's indices jumped to the producer: nothing below it is
 * on its way any more, so everything is free (the rounds that sent entries
 * before it are still decided and handed over by read() as usual). */
void synsus_datapath_follow_producer(struct mqnic_app_synsus *synsus)
{
	synsus->producer = synsus_readl(synsus, SYNSUS_REG_PROP_PRODUCER);
	WRITE_ONCE(synsus->own_free, synsus->producer);
	WRITE_ONCE(synsus->producer_stale, false);
}

/* ------------------------------------------------ read(): one round out */

/* Decode the record at seq into d and size its payload. -ESTALE if a page
 * the record names already holds a LATER round of the same node and fragment:
 * the payload ring (2^pay_depth_log2 rounds as CONFIGURE set it: ~2 ms at N = 3 with 48 MiB) went
 * round while the reader was away, and those bytes are gone. -EIO if a page
 * carries anything else, which no lap explains.
 *
 * Our own bytes (LOCAL DELIVERY, docs/local_delivery.md) are proposal-ring
 * entries, *own_from .. + *own_n - 1, a whole piece each: a commit's
 * own_first .. + frag_count[self] - 1; a HALT's or LEAVE's pending rounds,
 * less any read() has handed over already (a time fault after a deadline:
 * that round was committed). */
static int synsus_build_delivery(struct mqnic_app_synsus *synsus, u64 seq, struct synsus_delivery *d, u32 *own_from, u32 *own_n)
{
	const u8 *rec = synsus_record_ptr(synsus, seq);
	u8 kind = rec[SYNSUS_VERDICT_OFF_KIND];
	u32 k, f, off = 0, i, at;

	memcpy(d->record, rec, SYNSUS_VERDICT_RECORD_BYTES);
	d->round_id = get_unaligned_be64(rec + SYNSUS_VERDICT_OFF_ROUND_ID);
	d->seq = get_unaligned_be64(rec + SYNSUS_VERDICT_OFF_SEQ);
	d->run_id = get_unaligned_be32(rec + SYNSUS_VERDICT_OFF_RUN_ID);
	d->commit_set = rec[SYNSUS_VERDICT_OFF_COMMIT_SET];
	d->present_set = rec[SYNSUS_VERDICT_OFF_PRESENT_SET];
	d->node_count = rec[SYNSUS_VERDICT_OFF_NODE_COUNT];
	d->self_index = rec[SYNSUS_VERDICT_OFF_SELF_INDEX];
	if (d->node_count > SYNSUS_VERDICT_MAX_NODES || d->self_index >= SYNSUS_VERDICT_MAX_NODES)
		return -EIO;
	for (k = 0; k < SYNSUS_VERDICT_MAX_NODES; k++) {
		d->frag_count[k] = get_unaligned_be16(rec + SYNSUS_VERDICT_OFF_FRAG_COUNTS + 2 * k);
		d->node_off[k] = 0;
		d->node_len[k] = 0;
	}
	d->own_first = get_unaligned_be32(rec + SYNSUS_VERDICT_OFF_OWN_FIRST);
	memset(d->own_sent, 0, sizeof(d->own_sent));
	*own_from = d->own_first;
	*own_n = 0;
	d->total_len = 0;

	/* A halt or leave: the pieces of the rounds it left unjudged, in round
	 * order, so the application has them whatever their outcome turns out
	 * to be; a join has nothing. Neither has pages (a halt's frag_count is
	 * its row). */
	if (kind != SYNSUS_VERDICT_KIND_COMMIT) {
		if (kind == SYNSUS_VERDICT_KIND_HALT || kind == SYNSUS_VERDICT_KIND_LEAVE) {
			at = d->own_first;
			for (i = 0; i < 4; i++) {
				u8 sent = rec[SYNSUS_VERDICT_OFF_EVENT_SENT + i];

				/* a round read() has handed over already was committed */
				if ((s32)(at + sent - READ_ONCE(synsus->own_free)) > 0)
					d->own_sent[i] = sent;
				else if (*own_n == 0)
					*own_from = at + sent;
				if (d->own_sent[i])
					*own_n += sent;
				at += sent;
			}
			d->node_len[d->self_index] = *own_n * SYNSUS_PROPOSAL_PIECE_BYTES;
			d->total_len = d->node_len[d->self_index];
		}
		return 0;
	}

	d->own_sent[0] = (u8)d->frag_count[d->self_index];
	for (k = 0; k < SYNSUS_VERDICT_MAX_NODES; k++) {
		d->node_off[k] = off;
		if (k >= d->node_count)
			continue;
		if (k == d->self_index) {
			*own_n = d->frag_count[k];
			d->node_len[k] = *own_n * SYNSUS_PROPOSAL_PIECE_BYTES;
			off += d->node_len[k];
			continue;
		}
		if (!(d->present_set & (1u << k)))
			continue;
		for (f = 0; f < d->frag_count[k]; f++) {
			const u8 *page = synsus_page_ptr(synsus, d->round_id, k, f);
			u32 len = get_unaligned_be16(page + 28);

			if (page[30] == 2 && page[14] == k && get_unaligned_be16(page + 32) == f &&
			    (s64)(get_unaligned_be64(page + 20) - d->round_id) > 0)
				return -ESTALE;
			if (page[30] != 2 || page[14] != k ||
			    get_unaligned_be64(page + 20) != d->round_id ||
			    get_unaligned_be16(page + 32) != f ||
			    len < 1 || len > SYNSUS_PROPOSAL_PIECE_BYTES) {
				dev_warn_ratelimited(synsus->dev,
					"page (round %llu, node %u, frag %u) carries kind %u node %u round %llu frag %u len %u\n",
					d->round_id, k, f, page[30], page[14], get_unaligned_be64(page + 20),
					get_unaligned_be16(page + 32), len);
				return -EIO;
			}
			d->node_len[k] += len;
		}
		off += d->node_len[k];
	}
	d->total_len = off;
	return 0;
}

/* The outcome read() hands over next, as a delivery of kind
 * SYNSUS_VERDICT_KIND_OUTCOME (synsus_uapi.h): no bytes (they came with the event). */
static void synsus_build_outcome(struct mqnic_app_synsus *synsus, const struct synsus_outcome *o, struct synsus_delivery *d)
{
	u8 *rec = d->record;
	u32 k;

	memset(d, 0, sizeof(*d));
	put_unaligned_be64(o->round_id, rec + SYNSUS_VERDICT_OFF_ROUND_ID);
	put_unaligned_be64(o->seq, rec + SYNSUS_VERDICT_OFF_SEQ);
	put_unaligned_be32((u32)o->run_id, rec + SYNSUS_VERDICT_OFF_RUN_ID);
	rec[SYNSUS_VERDICT_OFF_NODE_COUNT] = synsus->info.node_count;
	rec[SYNSUS_VERDICT_OFF_SELF_INDEX] = synsus->info.node_id;
	for (k = 0; k < SYNSUS_VERDICT_MAX_NODES; k++)
		put_unaligned_be16(o->frag_count[k], rec + SYNSUS_VERDICT_OFF_FRAG_COUNTS + 2 * k);
	put_unaligned_be16(o->committed, rec + SYNSUS_VERDICT_OFF_FRAG_COUNTS + 2 * synsus->info.node_id);
	put_unaligned_be32(o->own_first, rec + SYNSUS_VERDICT_OFF_OWN_FIRST);
	rec[SYNSUS_VERDICT_OFF_EVENT_SENT] = (u8)o->sent;
	rec[SYNSUS_VERDICT_OFF_KIND] = SYNSUS_VERDICT_KIND_OUTCOME;
	rec[SYNSUS_VERDICT_OFF_REASON] = o->outcome;
	d->round_id = o->round_id;
	d->seq = o->seq;
	d->run_id = (u32)o->run_id;
	d->node_count = synsus->info.node_count;
	d->self_index = synsus->info.node_id;
	for (k = 0; k < SYNSUS_VERDICT_MAX_NODES; k++)
		d->frag_count[k] = o->frag_count[k];
	d->frag_count[synsus->info.node_id] = o->committed;
	d->own_first = o->own_first;
	d->own_sent[0] = (u8)o->sent;
}

static ssize_t synsus_write(struct file *file, const char __user *buf, size_t n, loff_t *ppos)
{
	struct mqnic_app_synsus *synsus = file->private_data;
	ssize_t ret;

	SYNSUS_FOP_ENTER(synsus);
	ret = synsus_write_locked(synsus, file, buf, n);
	SYNSUS_FOP_EXIT(synsus);
	return ret;
}

/* The next outcome read() hands over has been posted; a lapped cursor (64
 * outcomes posted while nobody read: they are rare) skips to the oldest left. */
static const struct synsus_outcome *synsus_outcome_next(struct mqnic_app_synsus *synsus)
{
	const struct synsus_outcome *o = &synsus->out_ring[synsus->out_read % SYNSUS_OUTCOME_SLOTS];
	u64 have = READ_ONCE(o->seq);

	if (have == ~0ULL || (s64)(have - synsus->out_read) < 0)
		return NULL;
	if (have != synsus->out_read)
		synsus->out_read = have;
	smp_rmb();      /* the seq field, then the rest */
	return o;
}

/* Copy our own pieces, entries from .. from + n - 1 of the proposal ring. */
static int synsus_copy_own(struct mqnic_app_synsus *synsus, char __user *p, u32 from, u32 n)
{
	u32 i;

	for (i = 0; i < n; i++)
		if (copy_to_user(p + (size_t)i * SYNSUS_PROPOSAL_PIECE_BYTES,
				 synsus_prop_entry(synsus, from + i) + SYNSUS_PROPOSAL_PAYLOAD_OFF, SYNSUS_PROPOSAL_PIECE_BYTES))
			return -EFAULT;
	return 0;
}

static void synsus_own_free_to(struct mqnic_app_synsus *synsus, u32 end)
{
	if ((s32)(end - READ_ONCE(synsus->own_free)) > 0)
		WRITE_ONCE(synsus->own_free, end);
}

static ssize_t synsus_read_locked(struct mqnic_app_synsus *synsus, struct file *file, char __user *buf, size_t cap)
{
	struct synsus_delivery *d;
	const struct synsus_outcome *o;
	u64 seq;
	u32 k, f, n = 0, max = synsus->rx_batch > 1 ? synsus->rx_batch : 1;
	u32 own_from, own_n, i, end;
	size_t done = 0;
	char __user *p;
	ssize_t ret;

	if (cap < sizeof(*d))
		return -EMSGSIZE;

	ret = mutex_lock_interruptible(&synsus->read_lock);
	if (ret)
		return ret;

again:
	if (!synsus_record_ready(synsus) && !synsus_outcome_next(synsus)) {
		/* Lapped: the slot already holds a newer record than the one we
		 * wait for, so ours was overwritten - records age out after
		 * 2^ver_depth_log2 records. Skip to the present rather than wait
		 * for a seq that will never come back. */
		u64 have = synsus_record_seq(synsus_record_ptr(synsus, synsus->next_seq));

		if (have != ~0ULL && (s64)(have - synsus->next_seq) > 0) {
			mutex_lock(&synsus->lock);
			WRITE_ONCE(synsus->next_seq, synsus_readq_pair(synsus, SYNSUS_REG_SEQ_LO));
			mutex_unlock(&synsus->lock);
		}
		if (file->f_flags & O_NONBLOCK && !synsus_record_ready(synsus)) {
			ret = -EAGAIN;
			goto out;
		}
		synsus_poller_kick(synsus);
		ret = wait_event_interruptible(synsus->wq, synsus_record_due(synsus) || synsus_outcome_due(synsus) ||
						    READ_ONCE(synsus->dead));
		if (ret)
			goto out;
		if (READ_ONCE(synsus->dead)) {
			ret = -ENODEV;
			goto out;
		}
		goto again;     /* landed, or lapped while we slept: the check above decides */
	}
	d = kmalloc(sizeof(*d), GFP_KERNEL);
	if (!d) {
		ret = -ENOMEM;
		goto out;
	}
	/* The first round is waited for; with rx_batch > 1 the rounds already
	 * decided after it follow in the same call, as many as fit: at 2 us
	 * rounds a read() a round paid the system call's fixed part (file
	 * lookup, the life rwsem, usercopy checks: ~30 % of the reader's core)
	 * 500k times a second (2026-10-13). An outcome goes before the next
	 * record: it is about a round already behind us. */
	for (;;) {
		size_t size;

		o = synsus_outcome_next(synsus);
		if (o) {
			synsus_build_outcome(synsus, o, d);
			size = SYNSUS_DLV_SIZE(d);
			if (done + sizeof(*d) > cap) {
				if (done)
					break;
				ret = -EMSGSIZE;
				goto out_free;
			}
			if (copy_to_user(buf + done, d, sizeof(*d))) {
				ret = -EFAULT;
				goto out_free;
			}
			synsus->out_read++;
			done += size;
			if (++n >= max || (!synsus_record_ready(synsus) && !synsus_outcome_next(synsus)))
				break;
			continue;
		}
		if (!synsus_record_ready(synsus))
			break;

		seq = synsus->next_seq;
		ret = synsus_build_delivery(synsus, seq, d, &own_from, &own_n);
		if (ret == -ESTALE) {
			if (done)
				break;          /* hand over what we have; the next call skips ahead */
			/* Lapped on the payload ring (a reader stalled ~1.6 ms on S4,
			 * 2026-10-06): skip to the present like a lapped record above,
			 * and wait for the next whole round, instead of failing read(). */
			mutex_lock(&synsus->lock);
			WRITE_ONCE(synsus->next_seq, synsus_readq_pair(synsus, SYNSUS_REG_SEQ_LO));
			mutex_unlock(&synsus->lock);
			kfree(d);
			goto again;
		}
		if (ret) {
			if (done)
				break;
			goto out_free;
		}
		size = SYNSUS_DLV_SIZE(d);
		if (done + sizeof(*d) + d->total_len > cap) {
			if (done)
				break;
			ret = -EMSGSIZE;
			goto out_free;
		}

		p = buf + done;
		if (copy_to_user(p, d, sizeof(*d))) {
			ret = -EFAULT;
			goto out_free;
		}
		p += sizeof(*d);
		for (k = 0; k < d->node_count; k++) {
			if (!d->node_len[k])
				continue;
			if (k == d->self_index) {
				if (synsus_copy_own(synsus, p, own_from, own_n)) {
					ret = -EFAULT;
					goto out_free;
				}
				p += d->node_len[k];
				continue;
			}
			for (f = 0; f < d->frag_count[k]; f++) {
				const u8 *page = synsus_page_ptr(synsus, d->round_id, k, f);
				u32 len = get_unaligned_be16(page + 28);

				if (copy_to_user(p, page + SYNSUS_PAGE_PAYLOAD_OFFSET, len)) {
					ret = -EFAULT;
					goto out_free;
				}
				p += len;
			}
		}
		/* handed over: the entries are the writer's again */
		if (d->record[SYNSUS_VERDICT_OFF_KIND] == SYNSUS_VERDICT_KIND_COMMIT) {
			synsus_own_free_to(synsus, d->own_first + d->frag_count[d->self_index]);
		} else if (d->record[SYNSUS_VERDICT_OFF_KIND] != SYNSUS_VERDICT_KIND_JOIN) {
			for (i = 0, end = d->own_first; i < 4; i++)
				end += d->record[SYNSUS_VERDICT_OFF_EVENT_SENT + i];
			synsus_own_free_to(synsus, end);
		}
		WRITE_ONCE(synsus->next_seq, seq + 1);
		done += size;
		if (++n >= max || (!synsus_record_ready(synsus) && !synsus_outcome_next(synsus)))
			break;
	}
	ret = done;
out_free:
	kfree(d);
out:
	mutex_unlock(&synsus->read_lock);
	return ret;
}

static ssize_t synsus_read(struct file *file, char __user *buf, size_t cap, loff_t *ppos)
{
	struct mqnic_app_synsus *synsus = file->private_data;
	ssize_t ret;

	SYNSUS_FOP_ENTER(synsus);
	ret = synsus_read_locked(synsus, file, buf, cap);
	SYNSUS_FOP_EXIT(synsus);
	return ret;
}

static __poll_t synsus_poll(struct file *file, poll_table *wait)
{
	struct mqnic_app_synsus *synsus = file->private_data;

	poll_wait(file, &synsus->wq, wait);
	synsus_poller_kick(synsus);
	if (READ_ONCE(synsus->dead))
		return EPOLLERR | EPOLLHUP;
	return synsus_record_due(synsus) || synsus_outcome_due(synsus) ? (EPOLLIN | EPOLLRDNORM) : 0;    /* lapped: read() skips ahead */
}

void synsus_datapath_reset_cursor(struct mqnic_app_synsus *synsus)
{
	mutex_lock(&synsus->read_lock);
	mutex_lock(&synsus->lock);
	WRITE_ONCE(synsus->next_seq, synsus_readq_pair(synsus, SYNSUS_REG_SEQ_LO));
	synsus->woken_seq = synsus->next_seq - 1;
	synsus->out_read = synsus->out_next;
	mutex_unlock(&synsus->lock);
	mutex_unlock(&synsus->read_lock);
}

/* --------------------------------------------- mmap(): the zero-copy path */

static int synsus_mmap_pages(struct vm_area_struct *vma, struct page *page, u64 bytes)
{
	unsigned long size = vma->vm_end - vma->vm_start;

	if (size > bytes)
		return -EINVAL;
	return remap_pfn_range(vma, vma->vm_start, page_to_pfn(page), size, vma->vm_page_prot);
}

static int synsus_mmap_locked(struct mqnic_app_synsus *synsus, struct vm_area_struct *vma)
{
	u64 off = (u64)vma->vm_pgoff << PAGE_SHIFT;
	unsigned long size = vma->vm_end - vma->vm_start;

	switch (off) {
	case SYNSUS_MMAP_PROP_RING:
		/* a zero-copy proposer rings the doorbell itself from now on:
		 * write()'s copy of the producer can no longer be trusted */
		WRITE_ONCE(synsus->producer_stale, true);
		return synsus_mmap_pages(vma, synsus->prop_page, synsus->info.prop_ring_bytes);
	case SYNSUS_MMAP_PAY_RING:
		return synsus_mmap_pages(vma, synsus->pay_page, synsus->info.pay_ring_bytes);
	case SYNSUS_MMAP_VER_RING:
		return synsus_mmap_pages(vma, synsus->ver_page, synsus->info.ver_ring_bytes);
	case SYNSUS_MMAP_OUTCOME:
		return synsus_mmap_pages(vma, synsus->out_page, PAGE_SIZE);
	case SYNSUS_MMAP_REGS: {
		/* the Synsus register page inside the application BAR, uncached */
		phys_addr_t phys = synsus->mdev->app_hw_regs_phys +
				   (synsus->synsus_rb->regs - (u8 __iomem *)synsus->app_hw_addr);

		if (size != PAGE_SIZE || (phys & (PAGE_SIZE - 1)))
			return -EINVAL;
		vma->vm_page_prot = pgprot_noncached(vma->vm_page_prot);
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 3, 0)
		vma->vm_flags |= VM_IO | VM_DONTEXPAND | VM_DONTDUMP;
#else
		vm_flags_set(vma, VM_IO | VM_DONTEXPAND | VM_DONTDUMP);
#endif
		return io_remap_pfn_range(vma, vma->vm_start, phys >> PAGE_SHIFT, size, vma->vm_page_prot);
	}
	default:
		return -EINVAL;
	}
}

static int synsus_mmap(struct file *file, struct vm_area_struct *vma)
{
	struct mqnic_app_synsus *synsus = file->private_data;
	int ret;

	SYNSUS_FOP_ENTER(synsus);
	ret = synsus_mmap_locked(synsus, vma);
	SYNSUS_FOP_EXIT(synsus);
	return ret;
}

static long synsus_ioctl_guarded(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct mqnic_app_synsus *synsus = file->private_data;
	long ret;

	SYNSUS_FOP_ENTER(synsus);
	ret = synsus_ioctl(file, cmd, arg);
	SYNSUS_FOP_EXIT(synsus);
	return ret;
}

/* ------------------------------------------------------ the device node */

static int synsus_open(struct inode *inode, struct file *file)
{
	struct mqnic_app_synsus *synsus;

	mutex_lock(&synsus_table_lock);
	synsus = synsus_by_minor[iminor(inode)];
	if (synsus)
		kref_get(&synsus->ref);
	mutex_unlock(&synsus_table_lock);
	if (!synsus)
		return -ENODEV;
	file->private_data = synsus;
	return 0;
}

static int synsus_file_release(struct inode *inode, struct file *file)
{
	struct mqnic_app_synsus *synsus = file->private_data;

	kref_put(&synsus->ref, synsus_last_put);
	return 0;
}

static const struct file_operations synsus_fops = {
	.owner = THIS_MODULE,
	.open = synsus_open,
	.release = synsus_file_release,
	.read = synsus_read,
	.write = synsus_write,
	.poll = synsus_poll,
	.mmap = synsus_mmap,
	.unlocked_ioctl = synsus_ioctl_guarded,
	.compat_ioctl = compat_ptr_ioctl,
};

/* /dev/synsusN and its poller, for one NIC. The rings are set up already. */
int synsus_datapath_add(struct mqnic_app_synsus *synsus)
{
	int ret;

	mutex_init(&synsus->prop_lock);
	mutex_init(&synsus->read_lock);
	init_waitqueue_head(&synsus->wq);
	init_waitqueue_head(&synsus->poller_wq);

	synsus->minor = ida_alloc_max(&synsus_minor_ida, SYNSUS_MAX_DEVICES - 1, GFP_KERNEL);
	if (synsus->minor < 0)
		return synsus->minor;

	synsus->cdev = cdev_alloc();
	if (!synsus->cdev) {
		ret = -ENOMEM;
		goto fail_ida;
	}
	synsus->cdev->ops = &synsus_fops;
	synsus->cdev->owner = THIS_MODULE;
	ret = cdev_add(synsus->cdev, MKDEV(MAJOR(synsus_devt_base), synsus->minor), 1);
	if (ret) {
		kobject_put(&synsus->cdev->kobj);
		synsus->cdev = NULL;
		goto fail_ida;
	}
	mutex_lock(&synsus_table_lock);
	synsus_by_minor[synsus->minor] = synsus;
	mutex_unlock(&synsus_table_lock);
	synsus->cdev_dev = device_create(synsus_class, synsus->dev, MKDEV(MAJOR(synsus_devt_base), synsus->minor),
				      synsus, SYNSUS_DEV_NAME_FMT, synsus->minor);
	if (IS_ERR(synsus->cdev_dev)) {
		ret = PTR_ERR(synsus->cdev_dev);
		goto fail_cdev;
	}

	synsus->poller = kthread_run(synsus_poller_fn, synsus, "synsus%d-poll", synsus->minor);
	if (IS_ERR(synsus->poller)) {
		ret = PTR_ERR(synsus->poller);
		goto fail_devnode;
	}
	return 0;

fail_devnode:
	device_destroy(synsus_class, MKDEV(MAJOR(synsus_devt_base), synsus->minor));
fail_cdev:
	mutex_lock(&synsus_table_lock);
	synsus_by_minor[synsus->minor] = NULL;
	mutex_unlock(&synsus_table_lock);
	cdev_del(synsus->cdev);
	synsus->cdev = NULL;
fail_ida:
	ida_free(&synsus_minor_ida, synsus->minor);
	synsus->minor = -1;
	return ret;
}

/* Called by remove() with the device marked dead and no file operation in
 * flight. Files still open keep their references; they get ENODEV from
 * here on and the last of them frees the struct and the pages. */
void synsus_datapath_remove(struct mqnic_app_synsus *synsus)
{
	kthread_stop(synsus->poller);
	mutex_lock(&synsus_table_lock);
	synsus_by_minor[synsus->minor] = NULL;
	mutex_unlock(&synsus_table_lock);
	device_destroy(synsus_class, MKDEV(MAJOR(synsus_devt_base), synsus->minor));
	cdev_del(synsus->cdev);
	synsus->cdev = NULL;
	ida_free(&synsus_minor_ida, synsus->minor);
	synsus->minor = -1;
}

int synsus_datapath_module_init(void)
{
	int ret;

	ret = alloc_chrdev_region(&synsus_devt_base, 0, SYNSUS_MAX_DEVICES, "synsus");
	if (ret)
		return ret;
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 4, 0)
	synsus_class = class_create(THIS_MODULE, "synsus");
#else
	synsus_class = class_create("synsus");
#endif
	if (IS_ERR(synsus_class)) {
		unregister_chrdev_region(synsus_devt_base, SYNSUS_MAX_DEVICES);
		return PTR_ERR(synsus_class);
	}
	return 0;
}

void synsus_datapath_module_exit(void)
{
	class_destroy(synsus_class);
	unregister_chrdev_region(synsus_devt_base, SYNSUS_MAX_DEVICES);
}
