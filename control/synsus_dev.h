/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * synsus_dev - user-space access to /dev/synsusN (kernel/synsus_uapi.h), both ways.
 *
 *   control        synsus_dev_open / configure / enable / activate / disable /
 *                  reboot / set_watchdog / kick / status / counters (d->info: the identity)
 *   kernel path    synsus_dev_propose_copy() = write(), synsus_dev_recv_copy() = read()
 *   zero-copy path synsus_dev_map(), then synsus_zc_propose() (= synsus_zc_post() +
 *                  synsus_zc_doorbell()) writes the ring entry and the doorbell from user space, synsus_zc_poll() finds the next
 *                  record in the mapped verdict ring, synsus_zc_page() addresses a
 *                  page in the mapped payload ring, synsus_zc_own() one of our own
 *                  committed pieces in the proposal ring (LOCAL DELIVERY), and
 *                  synsus_zc_done() gives a record's entries back. No syscall on the fast path.
 *
 * LOCAL DELIVERY (docs/local_delivery.md). The NIC never writes our own
 * fragments back: a commit record names them (own_first .. + frag_count[self]
 * - 1 of the proposal ring) and the application reads them where it wrote
 * them. So an entry is the producer's again only once its round is decided
 * and the application is done with the record: call synsus_zc_done() for EVERY
 * record synsus_zc_poll() returns, in order. A HALT or LEAVE leaves up to four
 * rounds sent but not judged here; synsus_zc_poll() copies their pieces aside
 * (the entries are free once the event is done) and later returns one record
 * of kind SYNSUS_VERDICT_KIND_OUTCOME a round, when the control plane has posted
 * what became of it (the outcome ring): frag_count[self] of own_sent[0]
 * committed, reason SYNSUS_OUTCOME_*; synsus_zc_own() reads its pieces, synsus_zc_done()
 * drops them.
 *
 * Every function returns 0 or a size on success and -errno on failure.
 */
#ifndef SYNSUS_DEV_H
#define SYNSUS_DEV_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#include "synsus_uapi.h"
#include "synsus_regs.h"

#ifdef __cplusplus
extern "C" {
#endif

struct synsus_dev {
	int fd;
	struct synsus_info info;

	/* the zero-copy path, after synsus_dev_map() */
	uint8_t *prop_ring;
	uint8_t *pay_ring;
	uint8_t *ver_ring;
	const struct synsus_outcome *out_ring;   /* the outcome ring (synsus_uapi.h), read-only */
	volatile uint32_t *regs;    /* the Synsus register page, 4 KiB, uncached */

	/* The producer's fields and the consumer's on cache lines of their own: in
	 * one line (with the ring pointers the poller reads), a consumer spinning
	 * in synsus_zc_poll pulled the line away after every post and each post's
	 * write missed: ~250 ns a request, a producer ceiling of ~4 M requests/s
	 * (perf on S1, 2026-10-12), which was taken for the NIC's. */
	uint32_t zc_producer __attribute__((aligned(64)));  /* entries written (synsus_zc_post) */
	uint32_t zc_rung;           /* what the doorbell last told the NIC: PROP_PRODUCER */

	/* the consumer's (synsus_zc_poll, synsus_zc_done); zc_free is also read by the
	 * producer, written once a record */
	uint32_t zc_free __attribute__((aligned(64)));      /* entries below are the producer's again (synsus_zc_done) */
	uint32_t zc_seen_end;       /* own_first + frag_count[self] of the last commit polled */
	uint64_t zc_own_gap;        /* entries freed with no record naming them: lost records, a flush */
	uint64_t zc_out_next;       /* the outcome synsus_zc_poll() waits for */
	struct synsus_own_pending *zc_pend;   /* rounds a HALT / LEAVE left open, their pieces copied */
	uint32_t zc_pend_n;
	uint64_t zc_pend_lost;      /* open rounds dropped: more than SYNSUS_OWN_PENDING_MAX at once */
	uint8_t zc_out_raw[64];     /* an OUTCOME record as synsus_zc_poll()'s raw */
	uint64_t zc_next_seq;       /* the record synsus_zc_poll() waits for */
	uint64_t zc_lapped;         /* records the ring overwrote before we read them (synsus_zc_poll) */
	uint32_t zc_torn_streak;    /* polls of one record judged torn; past 1000 it is taken as is */
	uint64_t zc_last_round;     /* round_id of the last record returned: the next must be +1 (torn-read check) */
	uint32_t zc_last_run;       /* ... within one run (the low 32 bits); a new run_id starts the count again */
	uint8_t zc_last_kind;       /* ... and only from one commit to the next (a halt, leave or join breaks it) */
	uint64_t zc_torn;           /* records seen with the new seq but the old body, re-read later */
};

/* A round a HALT or LEAVE left open, with its pieces (synsus_zc_poll copies them). */
#define SYNSUS_OWN_PENDING_MAX 64
struct synsus_own_pending {
	uint64_t round_id;
	uint32_t run_id;
	uint32_t own_first;
	uint32_t sent;
	uint8_t *bytes;             /* sent x SYNSUS_PROPOSAL_PIECE_BYTES */
};
/* A decoded verdict record, host order. */
struct synsus_record {
	uint64_t round_id;
	uint64_t seq;
	uint32_t run_id;            /* the low 32 bits of the control plane's run id */
	uint8_t commit_set;
	uint8_t present_set;
	uint8_t node_count;
	uint8_t self_index;
	uint16_t frag_count[SYNSUS_VERDICT_MAX_NODES];
	uint32_t own_first;         /* our first proposal-ring entry of the round (of U for a HALT / LEAVE) */
	uint8_t own_sent[4];        /* a commit: [0] = frag_count[self]; a HALT / LEAVE: what U .. U+3 sent;
	                             * an OUTCOME: [0] what its round sent */
	/* SYNSUS_VERDICT_KIND_*: a commit, or one of the core's other state changes
	 * in the same stream (a halt, a leave, a join; count_ack.md 12), or an
	 * OUTCOME (the library's, from the outcome ring). Only a commit has
	 * pages; a halt's frag_count is its row. */
	uint8_t kind;
	uint8_t reason;             /* halt reason, SYNSUS_LEAVE_*, or an OUTCOME's SYNSUS_OUTCOME_* */
	uint8_t used_set;           /* the sound set the decision compared under */
};

/* ---- control ---- */
int synsus_dev_open(struct synsus_dev *d, const char *path);
void synsus_dev_close(struct synsus_dev *d);
int synsus_dev_activate(struct synsus_dev *d, uint32_t run_id, uint32_t membership,
		     uint64_t effective_round, uint32_t rounds_ahead);
int synsus_dev_reboot(struct synsus_dev *d);
/* The cluster and the round (synsusd's derivation) into the device; d->info is
 * re-read afterwards, so node_id / node_count / round_ns are the new ones. */
int synsus_dev_configure(struct synsus_dev *d, const struct synsus_config *c);
/* Timing on without a run; afterwards synsus_dev_status()->cur_round is live. */
int synsus_dev_enable(struct synsus_dev *d);
int synsus_dev_disable(struct synsus_dev *d);
/* The host watchdog (count_ack.md 12): rounds without a kick after which a
 * running node leaves at a boundary (0 = off), and the kick. */
int synsus_dev_set_watchdog(struct synsus_dev *d, uint32_t rounds);
int synsus_dev_kick(struct synsus_dev *d);
int synsus_dev_status(struct synsus_dev *d, struct synsus_status *s);
int synsus_dev_counters(struct synsus_dev *d, struct synsus_counters *c);
int synsus_dev_wait_running(struct synsus_dev *d, uint32_t run_id, int timeout_ms);
/* read() continues from the hardware's next record: for a reader that starts
 * (or falls) more than a ring behind, whose expected record is long gone. */
int synsus_dev_reset_cursor(struct synsus_dev *d);
int synsus_dev_prop_flush(struct synsus_dev *d);
/* The control plane (synsusd): one round a HALT / LEAVE left open is settled. */
int synsus_dev_post_outcome(struct synsus_dev *d, const struct synsus_outcome *o);
int synsus_dev_prop_clear_error(struct synsus_dev *d);
void synsus_record_decode(const uint8_t *raw, struct synsus_record *r);

/* ---- the kernel path ---- */
int synsus_dev_propose_copy(struct synsus_dev *d, const void *piece, size_t len);
/* How write() finds room: SYNSUS_TX_MODE_LAZY (the driver's default) or
 * SYNSUS_TX_MODE_REG_READS (three register reads a call, the old write()). A
 * setting of the device, not of this file: it holds until changed or reloaded. */
int synsus_dev_set_tx_mode(struct synsus_dev *d, uint32_t mode);
/* read() returns up to n decided rounds a call (1..64), each SYNSUS_DLV_SIZE(d) bytes. */
int synsus_dev_set_rx_batch(struct synsus_dev *d, uint32_t n);
/* buf must hold sizeof(struct synsus_delivery) + the payload: node_count x
 * region_pages x 960 covers any round (3 x 128 pages = 360 KiB with 1 KiB
 * pages, rev106). Returns the number of bytes filled. */
int synsus_dev_recv_copy(struct synsus_dev *d, void *buf, size_t cap);

/* ---- the zero-copy path ---- */
int synsus_dev_map(struct synsus_dev *d);
/* The control plane's view: the verdict ring and the payload ring, read-only,
 * and a cursor at the hardware's next record. Not the proposal ring - mapping
 * that tells the driver a zero-copy proposer took over. Then synsus_zc_poll()
 * reads the stream (commits and events) like the application does, with a
 * cursor of its own. */
int synsus_dev_map_observer(struct synsus_dev *d);
void synsus_dev_unmap(struct synsus_dev *d);
/* Entries free in the proposal ring: those synsus_zc_done() has given back. */
uint32_t synsus_zc_room(struct synsus_dev *d);
/* Write one piece (1..SYNSUS_PROPOSAL_PIECE_BYTES, 960) into the next entry and ring the doorbell.
 * -EAGAIN if the ring is full. */
int synsus_zc_propose(struct synsus_dev *d, const void *piece, size_t len);
/* The same in two halves, for a producer with several requests at hand:
 * synsus_zc_post() writes the entry only, synsus_zc_doorbell() tells the NIC about
 * every entry posted since the last one. The doorbell is an uncached write,
 * and the stores after it wait until it has left the core: sent back to back,
 * a request cost ~650 ns with a doorbell each (1.5 M/s, below 8000/16's 2 M/s;
 * 2026-10-07). Entries posted but not rung are invisible to the NIC. */
int synsus_zc_post(struct synsus_dev *d, const void *piece, size_t len);
void synsus_zc_doorbell(struct synsus_dev *d);
/* The next record, if it has landed: fills *r, advances the cursor, returns 1;
 * returns 0 if not yet. raw, if not NULL, receives a pointer to the 64 bytes.
 * An OUTCOME for a round a HALT / LEAVE left open comes before the next record. */
int synsus_zc_poll(struct synsus_dev *d, struct synsus_record *r, const uint8_t **raw);
/* Our own piece i (0 .. frag_count[self] - 1) of a commit, in the proposal
 * ring; or of an OUTCOME (0 .. own_sent[0] - 1, committed below
 * frag_count[self]), from the copy. 960 bytes, NULL if there is none. */
const uint8_t *synsus_zc_own(struct synsus_dev *d, const struct synsus_record *r, uint32_t i);
/* The application is done with r (every record synsus_zc_poll returned, in
 * order): a commit's or event's entries go back to the producer, an
 * OUTCOME's copy is dropped. */
void synsus_zc_done(struct synsus_dev *d, const struct synsus_record *r);
/* Whether synsus_zc_poll() would find a record now (its seq field has landed), without
 * consuming it or touching the cursor: for a poller that takes a lock only when there
 * is something to read (synsusd's observer). */
int synsus_zc_ready(const struct synsus_dev *d);
/* One page of the payload ring: 64 bytes of frame header, then the payload.
 * *len receives the payload length the header carries. */
const uint8_t *synsus_zc_page(struct synsus_dev *d, uint64_t round_id, uint32_t node,
			   uint32_t frag, uint32_t *len);
/* Reposition the cursor at the hardware's next seq (after a long pause). */
int synsus_zc_reset_cursor(struct synsus_dev *d);

#ifdef __cplusplus
}
#endif
#endif /* SYNSUS_DEV_H */
