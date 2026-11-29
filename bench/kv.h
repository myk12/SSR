// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * kv.h - the replicated key-value store of the application experiments
 * (docs/kvstore.md), the same code on Synsus and on every baseline: only the
 * replication underneath changes.
 *
 * A COMMAND is 64 bytes, the unit the paper counts (Mops/s): a GET or PUT of a
 * 16-B key and a 32-B value. A PIECE is 1..15 commands of ONE partition in one
 * 960-B log entry (a Synsus fragment, a baseline's 960-B request). The piece's
 * first command also names the piece: its origin replica, how many commands
 * it holds, and the origin's piece number. So every replica can apply a piece
 * from its bytes alone, and the origin recognises its own pieces and completes
 * their requests, whatever system delivered them.
 *
 * The store is P partitions (hash(key) mod P), each a hash table applied by
 * one thread in log order: deterministic without locks, because commands of
 * one key are in one partition. The system's consumer thread calls
 * kv_deliver() for every committed piece in log order and kv_mark() after
 * every unit it delivers (a Synsus round, a baseline's log entry); kv_applied()
 * is the last mark every apply thread has passed, so the system knows which
 * log memory it may reuse.
 *
 * The client side (kv_client_run) is an open-loop source on the system's
 * producer thread: Poisson arrivals at the offered rate, YCSB keys (uniform or
 * Zipf), one open piece per partition, and a PIECE BUDGET: a full piece goes
 * at once; a partial one only when nothing is due and a token is free (a
 * bucket refilled at 90 % of the system's capacity in pieces). Low load: every
 * command leaves alone; high load: pieces fill (docs/kvstore.md 2).
 */
#ifndef KV_H
#define KV_H

#include <stdint.h>
#include <stdio.h>
#include <time.h>

#define KV_CMD_BYTES    64
#define KV_PIECE_BYTES  960
#define KV_PIECE_CMDS   (KV_PIECE_BYTES / KV_CMD_BYTES)      /* 15 */
#define KV_KEY_BYTES    16
#define KV_VAL_BYTES    32
#define KV_MAX_PARTS    32

#ifdef __cplusplus
extern "C" {
#define _Static_assert static_assert
#endif

enum { KV_NOP = 0, KV_GET = 1, KV_PUT = 2 };

struct kv_cmd {
	uint8_t op;
	uint8_t part;               /* hash(key) mod P: the apply thread */
	uint8_t n;                  /* piece header (command 0): commands in the piece */
	uint8_t node;               /* piece header: the origin replica */
	uint32_t rsv;
	uint64_t piece;             /* piece header: the origin's piece number */
	uint8_t key[KV_KEY_BYTES];  /* the key id (8 B) and its hash (8 B) */
	uint8_t val[KV_VAL_BYTES];
};
_Static_assert(sizeof(struct kv_cmd) == KV_CMD_BYTES, "a command is 64 bytes");

struct kv_opts {
	uint32_t node;              /* this replica's id (own pieces) */
	uint32_t parts;             /* partitions = apply threads */
	uint64_t keys;              /* preloaded on every replica */
	double zipf;                /* 0: uniform; else YCSB's Zipfian constant (0.99), scrambled */
	uint32_t read_pct;          /* GETs among the commands: YCSB A 50, B 95, C 100 */
	int cores[KV_MAX_PARTS];    /* the apply threads' cores (-1: not pinned) */
	uint64_t seed;
};

/* ---- the store ---- */
int kv_start(const struct kv_opts *o);      /* tables preloaded, apply threads running */
void kv_stop(void);

/* The consumer thread, in log order. kv_deliver's piece must stay valid until
 * kv_applied() passes the next kv_mark(). Returns 0, or -1 if the piece is not
 * a store piece (n = 0 or > 15, a bad partition: counted, not applied). */
int kv_deliver(const void *piece);
void kv_mark(uint64_t pos);                 /* positions increase */
uint64_t kv_applied(void);                  /* the last mark every apply thread has passed */

/* For a system whose log memory is not the store's to keep (a baseline's log entries: alignment and reuse are
 * the baseline's): the entry's piece is copied into the store's own ring (64-B aligned), delivered, and marked
 * every 16 entries; it waits while the ring is a whole ring ahead of the apply threads. len: the entry's bytes
 * (the piece is the first 64 x n of them). kv_entry_flush() marks what is delivered (call it when idle, so
 * that the last entries before a pause are applied). Not to be mixed with kv_mark() on the same store. */
void kv_apply_entry(const void *entry, uint32_t len);
void kv_entry_flush(void);
int kv_entry_drain(uint64_t timeout_ns);     /* flush, then wait until every entry is applied (-1: timed out) */

/* ---- the client ---- */
struct kv_sys {
	void *ctx;
	/* Post one piece of len bytes (64 x n). 0, or -1 when the system has no room:
	 * the piece is rejected (open loop), its commands counted, never retried. */
	int (*post)(void *ctx, const void *piece, uint32_t len);
	void (*doorbell)(void *ctx);            /* the posted pieces go (NULL: post sends) */
};
struct kv_client_opts {
	double rate;                /* commands/s offered */
	double piece_rate;          /* the budget: pieces/s (90 % of the system's capacity) */
	double piece_burst;         /* the bucket's depth, pieces (e.g. one round's frags) */
	uint64_t t_start, t_end;    /* CLOCK_MONOTONIC_RAW ns */
	uint32_t db_batch;          /* behind schedule: ring once per this many posts */
};
void kv_client_run(const struct kv_client_opts *c, const struct kv_sys *s, volatile int *stop);
/* The same, one step at a time, for a system whose producer loop has other duties: kv_client_start once, then
 * kv_client_poll(kv_now()) every pass (it takes every command due, posts full pieces, and, when nothing was due,
 * partial pieces under the budget and the doorbell). Returns 1 if a command was due (call again at once). */
void kv_client_start(const struct kv_client_opts *c, const struct kv_sys *s);
int kv_client_poll(uint64_t now);
/* A process with clients only (no store: NOPaxos's clients): kv_client_init instead of kv_start; the reply to a
 * piece completes its commands (kv_client_done(the piece's bytes)). */
int kv_client_init(const struct kv_opts *o);
void kv_client_done(const void *piece);

/* ---- results ---- */
struct kv_totals {
	uint64_t offered, rejected, posted_pieces, posted_cmds, partial_pieces;
	uint64_t sched_late, sched_lag_max_ns, sched_lag_at;   /* lag_at: the late command's scheduled kv_now() */
	uint64_t applied, gets, puts, own_done, bad_pieces, own_unknown;
	uint64_t lat_n, lat_over, lat_max_ns;
	double lat_mean_us;
	uint64_t apply_gap_max_ns, apply_gap_at;    /* the longest stall of an apply thread's loop, ends at kv_now() */
	uint32_t apply_gap_part;
	uint64_t q_stalls;                          /* deliveries that waited for a full apply queue */
	uint64_t first_post, first_apply;           /* the client's first piece posted, the first piece applied here */
};
void kv_totals(struct kv_totals *t);
double kv_lat_pct(double q);                /* own commands' latency, us (after kv_totals) */
void kv_write_hist(FILE *f);
void kv_write_digests(FILE *f);             /* DIGEST pos hash: the store's state at every 2^16th mark */
/* The SUMMARY fields every system prints for the store (kv_parts= ... lat_over=, no newline), after kv_stop(). */
void kv_print_fields(FILE *f, double seconds);
void *kv_huge_alloc(size_t sz);           /* zeroed, populated now with 2-MB pages (mlockall-safe), never freed */

/* The client's and the store's clock: one host's, so CLOCK_MONOTONIC_RAW (vDSO, never stepped). */
static inline uint64_t kv_now(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC_RAW, &t);
	return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

#ifdef __cplusplus
}
#endif

#endif
