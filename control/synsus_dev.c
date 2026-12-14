// SPDX-License-Identifier: BSD-2-Clause-Views
#define _GNU_SOURCE
#include "synsus_dev.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>

/* Big-endian field access into the rings (rtl/synsus_packet.vh, synsus_verdict.vh). */
static inline uint16_t be16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static inline uint32_t be32(const uint8_t *p) { return ((uint32_t)be16(p) << 16) | be16(p + 2); }
static inline uint64_t be64(const uint8_t *p) { return ((uint64_t)be32(p) << 32) | be32(p + 4); }

/* Compiler + CPU ordering for the DMA-visible rings and the register page. */
#define synsus_rmb()   __atomic_thread_fence(__ATOMIC_ACQUIRE)
#define synsus_wmb()   __atomic_thread_fence(__ATOMIC_RELEASE)
#if defined(__x86_64__) || defined(__i386__)
#define synsus_mmio_wmb()  __asm__ __volatile__("sfence" ::: "memory")
#else
#define synsus_mmio_wmb()  __sync_synchronize()
#endif

static inline uint32_t reg_rd(struct synsus_dev *d, uint32_t off) { return d->regs[off / 4]; }
static inline void reg_wr(struct synsus_dev *d, uint32_t off, uint32_t v) { d->regs[off / 4] = v; }

/* ------------------------------------------------------------- control */

int synsus_dev_open(struct synsus_dev *d, const char *path)
{
	memset(d, 0, sizeof(*d));
	d->fd = open(path, O_RDWR | O_CLOEXEC);
	if (d->fd < 0)
		return -errno;
	if (ioctl(d->fd, SYNSUS_IOC_GET_INFO, &d->info) < 0) {
		int e = -errno;
		close(d->fd);
		d->fd = -1;
		return e;
	}
	return 0;
}

void synsus_dev_close(struct synsus_dev *d)
{
	synsus_dev_unmap(d);
	if (d->fd >= 0)
		close(d->fd);
	d->fd = -1;
}

int synsus_dev_activate(struct synsus_dev *d, uint32_t run_id, uint32_t membership,
		     uint64_t effective_round, uint32_t rounds_ahead)
{
	struct synsus_activate a = {
		.run_id = run_id, .membership = membership,
		.effective_round = effective_round, .rounds_ahead = rounds_ahead,
	};
	return ioctl(d->fd, SYNSUS_IOC_ACTIVATE, &a) < 0 ? -errno : 0;
}

int synsus_dev_reboot(struct synsus_dev *d)
{
	return ioctl(d->fd, SYNSUS_IOC_REBOOT) < 0 ? -errno : 0;
}

int synsus_dev_configure(struct synsus_dev *d, const struct synsus_config *c)
{
	if (ioctl(d->fd, SYNSUS_IOC_CONFIGURE, c) < 0)
		return -errno;
	return ioctl(d->fd, SYNSUS_IOC_GET_INFO, &d->info) < 0 ? -errno : 0;
}

int synsus_dev_enable(struct synsus_dev *d)
{
	return ioctl(d->fd, SYNSUS_IOC_ENABLE) < 0 ? -errno : 0;
}

int synsus_dev_set_watchdog(struct synsus_dev *d, uint32_t rounds)
{
	return ioctl(d->fd, SYNSUS_IOC_SET_WATCHDOG, &rounds) < 0 ? -errno : 0;
}

int synsus_dev_kick(struct synsus_dev *d)
{
	return ioctl(d->fd, SYNSUS_IOC_KICK) < 0 ? -errno : 0;
}

int synsus_dev_disable(struct synsus_dev *d)
{
	return ioctl(d->fd, SYNSUS_IOC_DISABLE) < 0 ? -errno : 0;
}

int synsus_dev_status(struct synsus_dev *d, struct synsus_status *s)
{
	return ioctl(d->fd, SYNSUS_IOC_GET_STATUS, s) < 0 ? -errno : 0;
}

int synsus_dev_counters(struct synsus_dev *d, struct synsus_counters *c)
{
	return ioctl(d->fd, SYNSUS_IOC_GET_COUNTERS, c) < 0 ? -errno : 0;
}

int synsus_dev_reset_cursor(struct synsus_dev *d)
{
	return ioctl(d->fd, SYNSUS_IOC_RESET_CURSOR) < 0 ? -errno : 0;
}

int synsus_dev_prop_flush(struct synsus_dev *d)
{
	return ioctl(d->fd, SYNSUS_IOC_PROP_FLUSH) < 0 ? -errno : 0;
}

int synsus_dev_post_outcome(struct synsus_dev *d, const struct synsus_outcome *o)
{
	return ioctl(d->fd, SYNSUS_IOC_POST_OUTCOME, o) < 0 ? -errno : 0;
}

int synsus_dev_prop_clear_error(struct synsus_dev *d)
{
	return ioctl(d->fd, SYNSUS_IOC_PROP_CLEAR_ERR) < 0 ? -errno : 0;
}

int synsus_dev_set_tx_mode(struct synsus_dev *d, uint32_t mode)
{
	return ioctl(d->fd, SYNSUS_IOC_SET_TX_MODE, &mode) < 0 ? -errno : 0;
}

int synsus_dev_set_rx_batch(struct synsus_dev *d, uint32_t n)
{
	return ioctl(d->fd, SYNSUS_IOC_SET_RX_BATCH, &n) < 0 ? -errno : 0;
}

static uint64_t now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000;
}

/* Running: the run id we asked for is installed, the activation has fired
 * and the node is not halted. -ETIMEDOUT, or -EIO on a halt. */
int synsus_dev_wait_running(struct synsus_dev *d, uint32_t run_id, int timeout_ms)
{
	uint64_t deadline = now_ms() + (uint64_t)timeout_ms;
	struct synsus_status s;
	int ret;

	for (;;) {
		ret = synsus_dev_status(d, &s);
		if (ret)
			return ret;
		if (s.core_status & SYNSUS_CORE_STATUS_HALTED)
			return -EIO;
		if (s.cur_run_id == run_id && !(s.core_status & SYNSUS_CORE_STATUS_ACT_PENDING))
			return 0;
		if (now_ms() > deadline)
			return -ETIMEDOUT;
		usleep(100);
	}
}

void synsus_record_decode(const uint8_t *raw, struct synsus_record *r)
{
	int k;

	r->round_id = be64(raw + SYNSUS_VERDICT_OFF_ROUND_ID);
	r->seq = be64(raw + SYNSUS_VERDICT_OFF_SEQ);
	r->run_id = be32(raw + SYNSUS_VERDICT_OFF_RUN_ID);
	r->commit_set = raw[SYNSUS_VERDICT_OFF_COMMIT_SET];
	r->present_set = raw[SYNSUS_VERDICT_OFF_PRESENT_SET];
	r->node_count = raw[SYNSUS_VERDICT_OFF_NODE_COUNT];
	r->self_index = raw[SYNSUS_VERDICT_OFF_SELF_INDEX];
	for (k = 0; k < SYNSUS_VERDICT_MAX_NODES; k++)
		r->frag_count[k] = be16(raw + SYNSUS_VERDICT_OFF_FRAG_COUNTS + 2 * k);
	r->own_first = be32(raw + SYNSUS_VERDICT_OFF_OWN_FIRST);
	r->kind = raw[SYNSUS_VERDICT_OFF_KIND];
	memset(r->own_sent, 0, sizeof(r->own_sent));
	if (r->kind == SYNSUS_VERDICT_KIND_COMMIT && r->self_index < SYNSUS_VERDICT_MAX_NODES)
		r->own_sent[0] = (uint8_t)r->frag_count[r->self_index];
	else if (r->kind == SYNSUS_VERDICT_KIND_HALT || r->kind == SYNSUS_VERDICT_KIND_LEAVE ||
		 r->kind == SYNSUS_VERDICT_KIND_OUTCOME)
		memcpy(r->own_sent, raw + SYNSUS_VERDICT_OFF_EVENT_SENT, 4);
	r->reason = raw[SYNSUS_VERDICT_OFF_REASON];
	r->used_set = raw[SYNSUS_VERDICT_OFF_USED_SET];
}

/* -------------------------------------------------------- the kernel path */

int synsus_dev_propose_copy(struct synsus_dev *d, const void *piece, size_t len)
{
	ssize_t n = write(d->fd, piece, len);
	return n < 0 ? -errno : (int)n;
}

int synsus_dev_recv_copy(struct synsus_dev *d, void *buf, size_t cap)
{
	ssize_t n = read(d->fd, buf, cap);
	return n < 0 ? -errno : (int)n;
}

/* ------------------------------------------------------ the zero-copy path */

int synsus_dev_map(struct synsus_dev *d)
{
	void *p;

	p = mmap(NULL, d->info.prop_ring_bytes, PROT_READ | PROT_WRITE, MAP_SHARED, d->fd, (off_t)SYNSUS_MMAP_PROP_RING);
	if (p == MAP_FAILED)
		goto fail;
	d->prop_ring = p;
	p = mmap(NULL, d->info.pay_ring_bytes, PROT_READ, MAP_SHARED, d->fd, (off_t)SYNSUS_MMAP_PAY_RING);
	if (p == MAP_FAILED)
		goto fail;
	d->pay_ring = p;
	p = mmap(NULL, d->info.ver_ring_bytes, PROT_READ, MAP_SHARED, d->fd, (off_t)SYNSUS_MMAP_VER_RING);
	if (p == MAP_FAILED)
		goto fail;
	d->ver_ring = p;
	p = mmap(NULL, d->info.regs_bytes, PROT_READ | PROT_WRITE, MAP_SHARED, d->fd, (off_t)SYNSUS_MMAP_REGS);
	if (p == MAP_FAILED)
		goto fail;
	d->regs = p;
	p = mmap(NULL, 4096, PROT_READ, MAP_SHARED, d->fd, (off_t)SYNSUS_MMAP_OUTCOME);
	if (p == MAP_FAILED)
		goto fail;
	d->out_ring = p;
	if (!d->zc_pend && !(d->zc_pend = calloc(SYNSUS_OWN_PENDING_MAX, sizeof(*d->zc_pend)))) {
		errno = ENOMEM;
		goto fail;
	}

	d->zc_producer = d->zc_rung = reg_rd(d, SYNSUS_REG_PROP_PRODUCER);
	/* Free: everything already sent. Entries posted but not yet sent are not
	 * (a previous process's, which no one is to overwrite); one sent but not
	 * yet decided is ours to keep only if we will see its record - we
	 * start from the hardware's next record, so we will not. */
	d->zc_free = d->zc_seen_end = reg_rd(d, SYNSUS_REG_PROP_NEXT);
	return synsus_zc_reset_cursor(d);
fail: {
		int e = -errno;
		synsus_dev_unmap(d);
		return e;
	}
}

int synsus_dev_map_observer(struct synsus_dev *d)
{
	struct synsus_status s;
	void *p;

	p = mmap(NULL, d->info.pay_ring_bytes, PROT_READ, MAP_SHARED, d->fd, (off_t)SYNSUS_MMAP_PAY_RING);
	if (p == MAP_FAILED)
		return -errno;
	d->pay_ring = p;
	p = mmap(NULL, d->info.ver_ring_bytes, PROT_READ, MAP_SHARED, d->fd, (off_t)SYNSUS_MMAP_VER_RING);
	if (p == MAP_FAILED) {
		int e = -errno;
		synsus_dev_unmap(d);
		return e;
	}
	d->ver_ring = p;
	if (ioctl(d->fd, SYNSUS_IOC_GET_STATUS, &s) < 0)
		return -errno;
	d->zc_next_seq = s.seq;
	d->zc_last_round = 0;
	return 0;
}

void synsus_dev_unmap(struct synsus_dev *d)
{
	if (d->prop_ring) munmap(d->prop_ring, d->info.prop_ring_bytes);
	if (d->pay_ring) munmap(d->pay_ring, d->info.pay_ring_bytes);
	if (d->ver_ring) munmap(d->ver_ring, d->info.ver_ring_bytes);
	if (d->regs) munmap((void *)d->regs, d->info.regs_bytes);
	if (d->out_ring) munmap((void *)d->out_ring, 4096);
	d->prop_ring = d->pay_ring = d->ver_ring = NULL;
	d->regs = NULL;
	d->out_ring = NULL;
	if (d->zc_pend) {
		for (uint32_t i = 0; i < d->zc_pend_n; i++)
			free(d->zc_pend[i].bytes);
		free(d->zc_pend);
	}
	d->zc_pend = NULL;
	d->zc_pend_n = 0;
}

int synsus_zc_reset_cursor(struct synsus_dev *d)
{
	uint32_t lo, hi, hi2;

	if (!d->regs)
		return -EINVAL;
	/* two 32-bit reads, no latch: the high word on both sides of the low one */
	hi = reg_rd(d, SYNSUS_REG_SEQ_HI);
	for (;;) {
		lo = reg_rd(d, SYNSUS_REG_SEQ_LO);
		hi2 = reg_rd(d, SYNSUS_REG_SEQ_HI);
		if (hi2 == hi)
			break;
		hi = hi2;
	}
	d->zc_next_seq = ((uint64_t)hi << 32) | lo;
	d->zc_last_round = 0;
	/* outcomes from here on too: the first slot not yet posted */
	if (d->out_ring) {
		uint64_t best = 0;
		for (uint32_t i = 0; i < SYNSUS_OUTCOME_SLOTS; i++) {
			uint64_t q = __atomic_load_n(&d->out_ring[i].seq, __ATOMIC_ACQUIRE);
			if (q != ~0ULL && q + 1 > best)
				best = q + 1;
		}
		d->zc_out_next = best;
	}
	return 0;
}

uint32_t synsus_zc_room(struct synsus_dev *d)
{
	uint32_t depth = 1u << d->info.prop_depth_log2;

	return depth - (d->zc_producer - __atomic_load_n(&d->zc_free, __ATOMIC_ACQUIRE));
}

int synsus_zc_propose(struct synsus_dev *d, const void *piece, size_t len)
{
	int ret = synsus_zc_post(d, piece, len);

	if (ret > 0)
		synsus_zc_doorbell(d);
	return ret;
}

void synsus_zc_doorbell(struct synsus_dev *d)
{
	if (d->zc_rung == d->zc_producer)
		return;
	synsus_mmio_wmb();                         /* the entries are in memory before the doorbell */
	reg_wr(d, SYNSUS_REG_PROP_PRODUCER, d->zc_producer);
	d->zc_rung = d->zc_producer;
}

int synsus_zc_post(struct synsus_dev *d, const void *piece, size_t len)
{
	uint32_t depth = 1u << d->info.prop_depth_log2;
	uint8_t *entry;

	if (!d->prop_ring || len < 1 || len > SYNSUS_PROPOSAL_PIECE_BYTES)
		return -EINVAL;
	/* Room: an entry is ours again once its round is decided and the
	 * application is done with the record (synsus_zc_done; local delivery).
	 * No register: the NIC's consumer says only that an entry was fetched,
	 * and the application still reads it in place after that. The acquire
	 * pairs with synsus_zc_done's release: the application's reads of the entry
	 * come before our write of it. */
	if (d->zc_producer - __atomic_load_n(&d->zc_free, __ATOMIC_ACQUIRE) >= depth)
		return -EAGAIN;

	entry = d->prop_ring + (size_t)(d->zc_producer & (depth - 1)) * d->info.page_bytes;
	memset(entry, 0, SYNSUS_PROPOSAL_PAYLOAD_OFF);
	memcpy(entry + SYNSUS_PROPOSAL_PAYLOAD_OFF, piece, len);
	if (len < SYNSUS_PROPOSAL_PIECE_BYTES)
		memset(entry + SYNSUS_PROPOSAL_PAYLOAD_OFF + len, 0, SYNSUS_PROPOSAL_PIECE_BYTES - len);
	synsus_wmb();
	d->zc_producer++;
	return (int)len;
}

/* ---- local delivery: rounds a HALT / LEAVE left open ---- */

static struct synsus_own_pending *zc_find_open(struct synsus_dev *d, uint32_t run_id, uint64_t round_id)
{
	for (uint32_t i = 0; i < d->zc_pend_n; i++)
		if (d->zc_pend[i].run_id == run_id && d->zc_pend[i].round_id == round_id)
			return &d->zc_pend[i];
	return NULL;
}

/* A HALT or LEAVE: rounds U .. U+3 that sent entries and were not committed
 * here (a time fault after O's deadline: O - D was) wait for an outcome.
 * Their pieces are copied now, so that the entries can go back to the
 * producer when the event is done: the ring keeps moving through the
 * milliseconds the control plane needs (a rejoin sends again long before). */
static void zc_keep_open_rounds(struct synsus_dev *d, const struct synsus_record *r)
{
	uint32_t at = r->own_first, i;

	for (i = 0; i < 4; at += r->own_sent[i], i++) {
		uint32_t n = r->own_sent[i];
		struct synsus_own_pending *p;

		if (!n || (int32_t)(at + n - d->zc_seen_end) <= 0)
			continue;
		if (d->zc_pend_n == SYNSUS_OWN_PENDING_MAX) {
			d->zc_pend_lost++;
			continue;
		}
		p = &d->zc_pend[d->zc_pend_n];
		p->bytes = malloc((size_t)n * SYNSUS_PROPOSAL_PIECE_BYTES);
		if (!p->bytes) {
			d->zc_pend_lost++;
			continue;
		}
		for (uint32_t k = 0; k < n; k++)
			memcpy(p->bytes + (size_t)k * SYNSUS_PROPOSAL_PIECE_BYTES,
			       d->prop_ring + (size_t)((at + k) & ((1u << d->info.prop_depth_log2) - 1)) * d->info.page_bytes +
			       SYNSUS_PROPOSAL_PAYLOAD_OFF, SYNSUS_PROPOSAL_PIECE_BYTES);
		p->round_id = r->round_id + i - ((r->kind == SYNSUS_VERDICT_KIND_LEAVE ||
						  (r->kind == SYNSUS_VERDICT_KIND_HALT && r->reason == 6)) ? d->info.pipe_depth : 0);
		p->run_id = r->run_id;
		p->own_first = at;
		p->sent = n;
		d->zc_pend_n++;
	}
}

/* The next posted outcome about one of our open rounds, as a record of kind
 * SYNSUS_VERDICT_KIND_OUTCOME (frag_count[self] committed of own_sent[0]). Other
 * processes' rounds (another node's? no: another process on this card) are
 * passed over. */
static int zc_poll_outcome(struct synsus_dev *d, struct synsus_record *r, const uint8_t **raw)
{
	for (;;) {
		const struct synsus_outcome *o = &d->out_ring[d->zc_out_next % SYNSUS_OUTCOME_SLOTS];
		uint64_t q = __atomic_load_n(&o->seq, __ATOMIC_ACQUIRE);
		struct synsus_own_pending *p;

		if (q == ~0ULL || q < d->zc_out_next)
			return 0;
		d->zc_out_next = q + 1;          /* (q > the cursor: lapped; take what is there) */
		p = zc_find_open(d, (uint32_t)o->run_id, o->round_id);
		if (!p)
			continue;
		memset(r, 0, sizeof(*r));
		r->kind = SYNSUS_VERDICT_KIND_OUTCOME;
		r->round_id = o->round_id;
		r->seq = q;
		r->run_id = (uint32_t)o->run_id;
		r->node_count = d->info.node_count;
		r->self_index = d->info.node_id;
		for (int k = 0; k < SYNSUS_VERDICT_MAX_NODES; k++)
			r->frag_count[k] = o->frag_count[k];
		r->frag_count[d->info.node_id] = o->committed;
		r->own_first = p->own_first;
		r->own_sent[0] = (uint8_t)p->sent;
		r->reason = o->outcome;
		if (raw) {
			memset(d->zc_out_raw, 0, sizeof(d->zc_out_raw));
			d->zc_out_raw[SYNSUS_VERDICT_OFF_KIND] = SYNSUS_VERDICT_KIND_OUTCOME;
			*raw = d->zc_out_raw;
		}
		return 1;
	}
}

int synsus_zc_ready(const struct synsus_dev *d)
{
	uint64_t mask = (1ULL << d->info.ver_depth_log2) - 1;
	uint64_t next = __atomic_load_n(&d->zc_next_seq, __ATOMIC_RELAXED);
	uint64_t got = be64(d->ver_ring + (next & mask) * SYNSUS_VERDICT_RECORD_BYTES + SYNSUS_VERDICT_OFF_SEQ);

	return got >= next && got != ~0ULL;
}

int synsus_zc_poll(struct synsus_dev *d, struct synsus_record *r, const uint8_t **raw)
{
	uint64_t mask = (1ULL << d->info.ver_depth_log2) - 1;
	const uint8_t *rec = d->ver_ring + (d->zc_next_seq & mask) * SYNSUS_VERDICT_RECORD_BYTES;
	uint64_t got;

	/* an open round settled: before the next record (only while some are open,
	 * so the fast path does not look) */
	if (d->zc_pend_n && d->out_ring && zc_poll_outcome(d, r, raw))
		return 1;

	got = be64(rec + SYNSUS_VERDICT_OFF_SEQ);

	/* not written yet: the slot still holds a record a lap older, or, before
	 * the ring's first lap, the driver's "never written" mark (~0, see
	 * synsus_prime_verdict_ring). Taking ~0 for a lap would jump the cursor to
	 * ~0, the increment would wrap it to 0, and a poller started on a fresh
	 * ring would spin there forever. */
	if (got < d->zc_next_seq || got == ~0ULL)
		return 0;
	if (got != d->zc_next_seq) {
		d->zc_last_round = 0;   /* no predecessor to check the next record against */
		/* The ring wrapped past us: the slot already holds a record one or
		 * more laps NEWER than the one we waited for, which will never come
		 * back. A 2^ver_depth_log2-record ring (4096: 8 ms at 2 us rounds)
		 * laps under a poller descheduled that long, which would otherwise
		 * wait forever. Resume at what is there and let
		 * the application count what it lost. */
		d->zc_lapped += got - d->zc_next_seq;
		d->zc_next_seq = got;
	}
	synsus_rmb();                              /* the seq field, then the rest */
	synsus_record_decode(rec, r);
	/* A torn read: the NIC's 64-byte write is not always observed whole,
	 * and a record whose seq field has landed can still carry the body of
	 * the record 2^depth rounds older (its round_id says so: records are
	 * consecutive rounds). Counting that body's frag_count[self] - usually
	 * 0 - would lose one of our own commits each time; on a degraded PCIe
	 * link it happens ~8 times a second. Leave it for the next
	 * poll; the rest of the write lands within nanoseconds. */
	/* Records come in round order across every kind and run (round_id = PHC /
	 * round_ns + O, and O keeps the count rising across a change of round
	 * length), and a stale body is always older; two commits of one
	 * run in a row are consecutive rounds. A halt, leave or join breaks only
	 * the second rule (a leave names the first silent round, a join its E). */
	if (got == d->zc_next_seq && d->zc_last_round && d->zc_torn_streak < 1000 &&
	    (r->round_id < d->zc_last_round ||
	     (r->kind == SYNSUS_VERDICT_KIND_COMMIT && d->zc_last_kind == SYNSUS_VERDICT_KIND_COMMIT &&
	      r->run_id == d->zc_last_run && r->round_id != d->zc_last_round + 1))) {
		/* (bounded: a torn write completes within nanoseconds; a record
		 * that keeps a different round is a real gap - a verdict the NIC
		 * dropped - and waiting on it would stall the poller for good) */
		d->zc_torn++;
		d->zc_torn_streak++;
		return 0;
	}
	d->zc_torn_streak = 0;
	d->zc_last_round = r->round_id;
	d->zc_last_run = r->run_id;
	d->zc_last_kind = r->kind;
	if (r->kind == SYNSUS_VERDICT_KIND_COMMIT)
		d->zc_seen_end = r->own_first + r->own_sent[0];
	else if ((r->kind == SYNSUS_VERDICT_KIND_HALT || r->kind == SYNSUS_VERDICT_KIND_LEAVE) && d->zc_pend)
		zc_keep_open_rounds(d, r);     /* the application's mapping only: an observer (synsusd) has no
		                                * proposal ring and keeps its open rounds itself */
	if (raw)
		*raw = rec;
	d->zc_next_seq++;
	return 1;
}

const uint8_t *synsus_zc_own(struct synsus_dev *d, const struct synsus_record *r, uint32_t i)
{
	uint32_t depth = 1u << d->info.prop_depth_log2;

	if (r->kind == SYNSUS_VERDICT_KIND_COMMIT) {
		if (i >= r->own_sent[0])
			return NULL;
		return d->prop_ring + (size_t)((r->own_first + i) & (depth - 1)) * d->info.page_bytes +
		       SYNSUS_PROPOSAL_PAYLOAD_OFF;
	}
	if (r->kind == SYNSUS_VERDICT_KIND_OUTCOME) {
		struct synsus_own_pending *p = zc_find_open(d, r->run_id, r->round_id);

		if (!p || i >= p->sent)
			return NULL;
		return p->bytes + (size_t)i * SYNSUS_PROPOSAL_PIECE_BYTES;
	}
	return NULL;
}

/* Give entries below end back to the producer (release: our reads of them,
 * the application's, come first). An end ahead of where the last record left
 * off means entries no record we saw named: counted. */
static void zc_free_to(struct synsus_dev *d, uint32_t start, uint32_t end)
{
	uint32_t f = d->zc_free;

	if ((int32_t)(start - f) > 0)
		d->zc_own_gap += start - f;
	if ((int32_t)(end - f) > 0)
		__atomic_store_n(&d->zc_free, end, __ATOMIC_RELEASE);
}

void synsus_zc_done(struct synsus_dev *d, const struct synsus_record *r)
{
	uint32_t end, i;

	switch (r->kind) {
	case SYNSUS_VERDICT_KIND_COMMIT:
		zc_free_to(d, r->own_first, r->own_first + r->own_sent[0]);
		break;
	case SYNSUS_VERDICT_KIND_JOIN:
		/* own_first is the next entry to go: what a flush dropped is behind it */
		zc_free_to(d, r->own_first, r->own_first);
		break;
	case SYNSUS_VERDICT_KIND_HALT:
	case SYNSUS_VERDICT_KIND_LEAVE:
		/* the open rounds' pieces were copied when it was polled */
		for (i = 0, end = r->own_first; i < 4; i++)
			end += r->own_sent[i];
		zc_free_to(d, r->own_first, end);
		break;
	case SYNSUS_VERDICT_KIND_OUTCOME: {
		struct synsus_own_pending *p = zc_find_open(d, r->run_id, r->round_id);

		if (p) {
			free(p->bytes);
			*p = d->zc_pend[--d->zc_pend_n];
		}
		break;
	}
	default:
		break;
	}
}

const uint8_t *synsus_zc_page(struct synsus_dev *d, uint64_t round_id, uint32_t node,
			   uint32_t frag, uint32_t *len)
{
	uint64_t slot = round_id & ((1ULL << d->info.pay_depth_log2) - 1);
	uint64_t region = (slot * d->info.node_count + node) << d->info.region_shift;
	const uint8_t *page = d->pay_ring + region + ((uint64_t)frag << SYNSUS_PAGE_SHIFT);

	if (len)
		*len = be16(page + SYNSUS_HDR_OFF_LENGTH);
	return page;
}
