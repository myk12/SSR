/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * ssr_dev - user-space access to /dev/ssrN (kernel/ssr_uapi.h), both ways.
 *
 *   control        ssr_dev_open / configure / enable / activate / disable /
 *                  reboot / set_watchdog / kick / status / counters (d->info: the identity)
 *   kernel path    ssr_dev_propose_copy() = write(), ssr_dev_recv_copy() = read()
 *   zero-copy path ssr_dev_map(), then ssr_zc_propose() (= ssr_zc_post() +
 *                  ssr_zc_doorbell()) writes the ring entry and the doorbell from user space, ssr_zc_poll() finds the next
 *                  record in the mapped verdict ring, ssr_zc_page() addresses a
 *                  page in the mapped payload ring. No syscall on the fast path.
 *
 * Every function returns 0 or a size on success and -errno on failure.
 */
#ifndef SSR_DEV_H
#define SSR_DEV_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#include "ssr_uapi.h"
#include "ssr_regs.h"

#ifdef __cplusplus
extern "C" {
#endif

struct ssr_dev {
	int fd;
	struct ssr_info info;

	/* the zero-copy path, after ssr_dev_map() */
	uint8_t *prop_ring;
	uint8_t *pay_ring;
	uint8_t *ver_ring;
	volatile uint32_t *regs;    /* the SSR register page, 4 KiB, uncached */
	int zc_room_from_records;   /* 1: a full ring is judged from the records' consumer, and
	                             * PROP_CONSUMER (a PCIe read, 1-2 us) is read only on every 16th
	                             * consecutive full: an open-loop producer rejecting at 1 us
	                             * intervals fell behind its schedule on the register reads */

	/* The producer's fields and the consumer's on cache lines of their own: in
	 * one line (with the ring pointers the poller reads), a consumer spinning
	 * in ssr_zc_poll pulled the line away after every post and each post's
	 * write missed: ~250 ns a request, a producer ceiling of ~4 M requests/s
	 * (perf on -12, 2026-10-12), which was taken for the NIC's. */
	uint32_t zc_producer __attribute__((aligned(64)));  /* entries written (ssr_zc_post) */
	uint32_t zc_rung;           /* what the doorbell last told the NIC: PROP_PRODUCER */
	uint32_t zc_full_streak;

	/* the consumer's (ssr_zc_poll); zc_consumer is also read by the producer,
	 * written once a record */
	uint32_t zc_consumer __attribute__((aligned(64)));  /* last CONSUMER seen (from a record or the register) */
	uint64_t zc_next_seq;       /* the record ssr_zc_poll() waits for */
	uint64_t zc_lapped;         /* records the ring overwrote before we read them (ssr_zc_poll) */
	uint32_t zc_torn_streak;    /* polls of one record judged torn; past 1000 it is taken as is */
	uint64_t zc_last_round;     /* round_id of the last record returned: the next must be +1 (torn-read check) */
	uint32_t zc_last_run;       /* ... within one run (the low 32 bits); a new run_id starts the count again */
	uint8_t zc_last_kind;       /* ... and only from one commit to the next (a halt, leave or join breaks it) */
	uint64_t zc_torn;           /* records seen with the new seq but the old body, re-read later */
};

/* A decoded verdict record, host order. */
struct ssr_record {
	uint64_t round_id;
	uint64_t seq;
	uint32_t run_id;            /* the low 32 bits of the control plane's run id */
	uint8_t commit_set;
	uint8_t present_set;
	uint8_t node_count;
	uint8_t self_index;
	uint16_t frag_count[SSR_VERDICT_MAX_NODES];
	uint32_t prop_consumer;
	/* SSR_VERDICT_KIND_*: a commit, or one of the core's other state changes
	 * in the same stream (a halt, a leave, a join; count_ack.md 12). Only a
	 * commit has pages; a halt's frag_count is its row. */
	uint8_t kind;
	uint8_t reason;             /* halt reason or SSR_LEAVE_* */
	uint8_t used_set;           /* the sound set the decision compared under */
};

/* ---- control ---- */
int ssr_dev_open(struct ssr_dev *d, const char *path);
void ssr_dev_close(struct ssr_dev *d);
int ssr_dev_activate(struct ssr_dev *d, uint32_t run_id, uint32_t membership,
		     uint64_t effective_round, uint32_t rounds_ahead);
int ssr_dev_reboot(struct ssr_dev *d);
/* The cluster and the round (ssrd's derivation) into the device; d->info is
 * re-read afterwards, so node_id / node_count / round_ns are the new ones. */
int ssr_dev_configure(struct ssr_dev *d, const struct ssr_config *c);
/* Timing on without a run; afterwards ssr_dev_status()->cur_round is live. */
int ssr_dev_enable(struct ssr_dev *d);
int ssr_dev_disable(struct ssr_dev *d);
/* The host watchdog (count_ack.md 12): rounds without a kick after which a
 * running node leaves at a boundary (0 = off), and the kick. */
int ssr_dev_set_watchdog(struct ssr_dev *d, uint32_t rounds);
int ssr_dev_kick(struct ssr_dev *d);
int ssr_dev_status(struct ssr_dev *d, struct ssr_status *s);
int ssr_dev_counters(struct ssr_dev *d, struct ssr_counters *c);
int ssr_dev_wait_running(struct ssr_dev *d, uint32_t run_id, int timeout_ms);
/* read() continues from the hardware's next record: for a reader that starts
 * (or falls) more than a ring behind, whose expected record is long gone. */
int ssr_dev_reset_cursor(struct ssr_dev *d);
int ssr_dev_prop_flush(struct ssr_dev *d);
int ssr_dev_prop_clear_error(struct ssr_dev *d);
void ssr_record_decode(const uint8_t *raw, struct ssr_record *r);

/* ---- the kernel path ---- */
int ssr_dev_propose_copy(struct ssr_dev *d, const void *piece, size_t len);
/* How write() finds room: SSR_TX_MODE_LAZY (the driver's default) or
 * SSR_TX_MODE_REG_READS (three register reads a call, the old write()). A
 * setting of the device, not of this file: it holds until changed or reloaded. */
int ssr_dev_set_tx_mode(struct ssr_dev *d, uint32_t mode);
/* read() returns up to n decided rounds a call (1..64), each SSR_DLV_SIZE(d) bytes. */
int ssr_dev_set_rx_batch(struct ssr_dev *d, uint32_t n);
/* buf must hold sizeof(struct ssr_delivery) + the payload: node_count x
 * region_pages x 960 covers any round (3 x 128 pages = 360 KiB with 1 KiB
 * pages, rev106). Returns the number of bytes filled. */
int ssr_dev_recv_copy(struct ssr_dev *d, void *buf, size_t cap);

/* ---- the zero-copy path ---- */
int ssr_dev_map(struct ssr_dev *d);
/* The control plane's view: the verdict ring and the payload ring, read-only,
 * and a cursor at the hardware's next record. Not the proposal ring - mapping
 * that tells the driver a zero-copy proposer took over. Then ssr_zc_poll()
 * reads the stream (commits and events) like the application does, with a
 * cursor of its own. */
int ssr_dev_map_observer(struct ssr_dev *d);
void ssr_dev_unmap(struct ssr_dev *d);
/* Entries free in the proposal ring right now (reads the CONSUMER register). */
uint32_t ssr_zc_room(struct ssr_dev *d);
/* Write one piece (1..SSR_PROPOSAL_PIECE_BYTES, 960) into the next entry and ring the doorbell.
 * -EAGAIN if the ring is full. */
int ssr_zc_propose(struct ssr_dev *d, const void *piece, size_t len);
/* The same in two halves, for a producer with several requests at hand:
 * ssr_zc_post() writes the entry only, ssr_zc_doorbell() tells the NIC about
 * every entry posted since the last one. The doorbell is an uncached write,
 * and the stores after it wait until it has left the core: sent back to back,
 * a request cost ~650 ns with a doorbell each (1.5 M/s, below 8000/16's 2 M/s;
 * 2026-10-07). Entries posted but not rung are invisible to the NIC. */
int ssr_zc_post(struct ssr_dev *d, const void *piece, size_t len);
void ssr_zc_doorbell(struct ssr_dev *d);
/* The next record, if it has landed: fills *r, advances the cursor, returns 1;
 * returns 0 if not yet. raw, if not NULL, receives a pointer to the 64 bytes. */
int ssr_zc_poll(struct ssr_dev *d, struct ssr_record *r, const uint8_t **raw);
/* Whether ssr_zc_poll() would find a record now (its seq field has landed), without
 * consuming it or touching the cursor: for a poller that takes a lock only when there
 * is something to read (ssrd's observer). */
int ssr_zc_ready(const struct ssr_dev *d);
/* One page of the payload ring: 64 bytes of frame header, then the payload.
 * *len receives the payload length the header carries. */
const uint8_t *ssr_zc_page(struct ssr_dev *d, uint64_t round_id, uint32_t node,
			   uint32_t frag, uint32_t *len);
/* Reposition the cursor at the hardware's next seq (after a long pause). */
int ssr_zc_reset_cursor(struct ssr_dev *d);

#ifdef __cplusplus
}
#endif
#endif /* SSR_DEV_H */
