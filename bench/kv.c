// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * kv.c - the store, its apply threads and the open-loop client of kv.h
 * (docs/kvstore.md).
 */
#define _GNU_SOURCE
#include "kv.h"

#include <errno.h>
#include <inttypes.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

/* ---------------------------------------------------------------- helpers */
static inline uint64_t mix64(uint64_t x)           /* splitmix64's finaliser */
{
	x ^= x >> 30; x *= 0xbf58476d1ce4e5b9ull;
	x ^= x >> 27; x *= 0x94d049bb133111ebull;
	return x ^ (x >> 31);
}
static inline uint64_t xorshift(uint64_t *s)
{
	uint64_t x = *s;
	x ^= x << 13; x ^= x >> 7; x ^= x << 17;
	return *s = x;
}
__attribute__((target("sse4.2"))) static inline uint32_t crc48(uint32_t c, const uint8_t *p)
{
	const uint64_t *w = (const uint64_t *)p;
	for (int i = 0; i < 6; i++)
		c = (uint32_t)__builtin_ia32_crc32di(c, w[i]);
	return c;
}
static void pin(int cpu)
{
	cpu_set_t s;
	if (cpu < 0)
		return;
	CPU_ZERO(&s);
	CPU_SET(cpu, &s);
	pthread_setaffinity_np(pthread_self(), sizeof s, &s);
}
static inline void relax(void) { __builtin_ia32_pause(); }

/* ---------------------------------------------------------------- the store */
/* One item = one cache line: a lookup is one miss (load factor <= 0.5, linear probing). */
struct kv_item {
	uint8_t key[KV_KEY_BYTES];
	uint8_t val[KV_VAL_BYTES];
	uint64_t ver;               /* PUTs applied to it */
	uint32_t used;
	uint32_t pad;
};
_Static_assert(sizeof(struct kv_item) == 64, "an item is a line");

/* The consumer -> apply thread queue: piece pointers (64-B aligned, bit 0 clear) and marks ((pos << 1) | 1). */
#define QN (1u << 16)
#define HB 10                       /* latency histogram: 10-ns bins to 4 ms */
#define HN 400000
#define DIG_SHIFT 16                /* a digest at every mark whose pos is a multiple of 2^16 */
#define DIG_MAX 16384
#define SIDE_N (1u << 16)           /* own pieces in flight: far more than any ring holds */

struct part {
	/* the dispatcher's line */
	uint64_t tail __attribute__((aligned(64)));
	uint64_t head_cache;
	uint64_t *ring;
	/* head and applied each on a line of its own: the dispatcher reads them (applied on every kv_applied, i.e.
	 * every poll), and next to the counters the apply thread writes every piece each read was a miss on both
	 * sides */
	uint64_t head __attribute__((aligned(64)));
	uint64_t applied __attribute__((aligned(64)));  /* the last mark passed */
	/* the apply thread's alone */
	struct kv_item *tab __attribute__((aligned(64)));
	uint64_t mask;
	uint32_t crc;               /* the partition's state: CRC32C over every PUT applied, in order */
	uint64_t n_applied, n_gets, n_puts, n_own, n_unknown, sink;
	uint64_t lat_n, lat_over, lat_max, lat_sum;
	uint64_t gap_max, gap_at;   /* the longest time between two passes of the loop (a stall of the thread), and when */
	uint64_t first_at;          /* when the first piece was applied (a system's start-up: Waverunner, 2026-11-04) */
	uint64_t *hist;
	uint64_t (*dig)[2];
	uint32_t ndig;
	int idx, cpu, ready;
	pthread_t tid;
};

static void gen_init(void);
static struct kv_opts O;
static struct part *P;
static uint32_t nstat;              /* the parts holding latency counts: O.parts, or 1 in a client-only process */
static volatile int stopping;
static uint64_t bad_pieces, q_stalls;
static struct own_slot { uint64_t t0[KV_PIECE_CMDS]; } *side;

static inline uint64_t key_hash(const uint8_t *key) { uint64_t h; memcpy(&h, key + 8, 8); return h; }
static inline uint64_t bucket(uint64_t h, uint64_t mask) { return (h >> 32) & mask; }

static struct kv_item *find(struct part *p, const uint8_t *key, uint64_t h)
{
	for (uint64_t i = bucket(h, p->mask);; i = (i + 1) & p->mask) {
		struct kv_item *it = &p->tab[i];
		if (!it->used)
			return NULL;
		if (!memcmp(it->key, key, KV_KEY_BYTES))
			return it;
	}
}

static void make_key(uint8_t *key, uint64_t id, uint64_t h)
{
	memcpy(key, &id, 8);
	memcpy(key + 8, &h, 8);
}

/* Every replica loads the same items: keys 0 .. keys-1, each value from its hash. The apply thread loads its
 * own partition, so its table is first touched on its own core (the process is bound to the NIC's node). */
/* A buffer the store keeps for the whole run, populated now with 2-MB pages. Mapped PROT_NONE first: the benches
 * mlockall(MCL_FUTURE), which populates a new writable mapping at mmap() with 4-KB pages before madvise can ask for
 * 2-MB ones; khugepaged then collapsed them ~10 s later, holding the thread that touched the range 1.1-1.4 ms
 * (synsus-kv 2026-11-04: partition 7 lapped by the payload ring on all three nodes). mprotect populates the locked range
 * after the advice, so the faults take 2-MB pages. Left advised HUGEPAGE, the ranges still stalled a thread once:
 * wvr-raft --kv's apply thread of the last partition held 1.2-1.5 ms ~16 s into every point (2026-11-04), with
 * ~all of the store in 2-MB pages already (kv_start's line), so khugepaged's pass over the advised ranges, not a
 * collapse of 4-KB pages; NOHUGEPAGE once populated keeps the 2-MB pages and khugepaged out (25 s at 50 %: the
 * longest apply gap 32-68 us). kv_start prints the share in 2-MB pages. */
void *kv_huge_alloc(size_t sz)
{
	sz = (sz + (2u << 20) - 1) & ~(size_t)((2u << 20) - 1);
	void *b = mmap(NULL, sz, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (b == MAP_FAILED)
		return NULL;
	madvise(b, sz, MADV_HUGEPAGE);
	if (mprotect(b, sz, PROT_READ | PROT_WRITE)) {
		munmap(b, sz);
		return NULL;
	}
	madvise(b, sz, MADV_NOHUGEPAGE);
	return b;
}

/* the process's anonymous memory and how much of it is in 2-MB pages, kB */
static void huge_share(uint64_t *anon, uint64_t *huge)
{
	char l[256];
	FILE *f = fopen("/proc/self/smaps_rollup", "r");
	*anon = *huge = 0;
	if (!f)
		return;
	while (fgets(l, sizeof l, f)) {
		sscanf(l, "Anonymous: %" SCNu64, anon);
		sscanf(l, "AnonHugePages: %" SCNu64, huge);
	}
	fclose(f);
}

static int preload(struct part *p)
{
	uint64_t cap = 1;
	while (cap < 2 * (O.keys / O.parts + 1))
		cap <<= 1;
	p->mask = cap - 1;
	/* 2-MB pages: the table (~0.5 GB at 10 M keys and 8 partitions) is read at random, and with 4-KB pages
	 * every lookup also missed the TLB, a page walk on top of the item's miss (kvtest, 2026-11-03) */
	p->tab = kv_huge_alloc(cap * sizeof *p->tab);
	if (!p->tab)
		return -1;
	for (uint64_t id = 0; id < O.keys; id++) {
		uint64_t h = mix64(id);
		if (h % O.parts != (uint64_t)p->idx)
			continue;
		uint64_t i = bucket(h, p->mask);
		while (p->tab[i].used)
			i = (i + 1) & p->mask;
		make_key(p->tab[i].key, id, h);
		for (int w = 0; w < 4; w++) {
			uint64_t v = mix64(h + w);
			memcpy(p->tab[i].val + 8 * w, &v, 8);
		}
		p->tab[i].used = 1;
	}
	return 0;
}

static void apply_piece(struct part *p, const struct kv_cmd *c)
{
	uint32_t n = c[0].n;
	struct kv_item *it[KV_PIECE_CMDS];

	for (uint32_t k = 0; k < n; k++)                 /* the misses in parallel (MICA's prefetch) */
		__builtin_prefetch(&p->tab[bucket(key_hash(c[k].key), p->mask)], 1);
	for (uint32_t k = 0; k < n; k++)
		it[k] = find(p, c[k].key, key_hash(c[k].key));
	for (uint32_t k = 0; k < n; k++) {
		if (!it[k]) { p->n_unknown++; continue; }
		if (c[k].op == KV_PUT) {
			memcpy(it[k]->val, c[k].val, KV_VAL_BYTES);
			it[k]->ver++;
			p->crc = crc48(p->crc, c[k].key);
			p->n_puts++;
		} else if (c[k].op == KV_GET) {
			uint64_t v;
			memcpy(&v, it[k]->val, 8);
			p->sink ^= v;
			p->n_gets++;
		}
	}
	p->n_applied += n;
	if (c[0].node == O.node) {                       /* ours: the requests are done */
		uint64_t now = kv_now();
		const struct own_slot *s = &side[c[0].piece % SIDE_N];
		for (uint32_t k = 0; k < n; k++) {
			uint64_t l = now > s->t0[k] ? now - s->t0[k] : 0;
			p->lat_n++;
			p->lat_sum += l;
			if (l > p->lat_max) p->lat_max = l;
			if (l / HB < HN) p->hist[l / HB]++; else p->lat_over++;
		}
		p->n_own += n;
	}
}

static void *apply_main(void *arg)
{
	struct part *p = arg;
	uint64_t h = 0;

	pin(p->cpu);
	if (preload(p)) {
		fprintf(stderr, "kv: partition %d: no memory for its table\n", p->idx);
		exit(1);
	}
	__atomic_store_n(&p->ready, 1, __ATOMIC_RELEASE);
	uint64_t last = kv_now();
	while (!stopping) {
		uint64_t now = kv_now(), t = __atomic_load_n(&p->tail, __ATOMIC_ACQUIRE);
		if (now - last > p->gap_max) {
			p->gap_max = now - last;
			p->gap_at = now;
		}
		last = now;
		if (h == t) {
			relax();
			continue;
		}
		for (; h != t; h++) {
			uint64_t x = p->ring[h & (QN - 1)];
			if (x & 1) {
				uint64_t pos = x >> 1;
				if (!(pos & ((1ull << DIG_SHIFT) - 1)) && p->ndig < DIG_MAX) {
					p->dig[p->ndig][0] = pos;
					p->dig[p->ndig++][1] = p->crc;
				}
				__atomic_store_n(&p->applied, pos, __ATOMIC_RELEASE);
			} else {
				if (!p->first_at)
					p->first_at = now;
				apply_piece(p, (const struct kv_cmd *)x);
			}
		}
		__atomic_store_n(&p->head, h, __ATOMIC_RELEASE);
	}
	return NULL;
}

#define ENT_N (1u << 16)            /* 64 MB of pieces between the system's log and the apply threads */
#define ENT_MARK 16
static uint8_t (*ent)[KV_PIECE_BYTES + 64];

int kv_start(const struct kv_opts *o)
{
	O = *o;
	if (!O.parts || O.parts > KV_MAX_PARTS || !O.keys)
		return -EINVAL;
	P = aligned_alloc(64, O.parts * sizeof *P);
	side = kv_huge_alloc(SIDE_N * sizeof *side);
	/* kv_apply_entry's copies, here and not at its first call: under mlockall the 64 MB were populated there, after
	 * the schedule had started, ~12 ms in which Waverunner's consumers took no message, its host log filled and
	 * nothing committed (every wvr-raft --kv point, 2026-11-04: p99.99 14 ms, 0.1-1 % rejected) */
	ent = kv_huge_alloc((size_t)ENT_N * sizeof *ent);
	if (!P || !side || !ent)
		return -ENOMEM;
	memset(P, 0, O.parts * sizeof *P);
	for (uint32_t i = 0; i < O.parts; i++) {
		struct part *p = &P[i];
		p->idx = (int)i;
		p->cpu = O.cores[i];
		p->ring = aligned_alloc(64, QN * sizeof *p->ring);
		p->hist = calloc(HN, sizeof *p->hist);
		p->dig = calloc(DIG_MAX, sizeof *p->dig);
		if (!p->ring || !p->hist || !p->dig)
			return -ENOMEM;
		pthread_create(&p->tid, NULL, apply_main, p);
	}
	for (uint32_t i = 0; i < O.parts; i++)
		while (!__atomic_load_n(&P[i].ready, __ATOMIC_ACQUIRE))
			sched_yield();
	nstat = O.parts;
	gen_init();                     /* the request stream's draws (~0.5 s at 10 M keys): before any schedule starts */
	uint64_t anon, huge;
	huge_share(&anon, &huge);
	fprintf(stderr, "kv: %" PRIu64 " MB anonymous, %" PRIu64 " MB of it in 2-MB pages\n", anon >> 10, huge >> 10);
	return 0;
}

/* A process that only makes requests and sees their replies (NOPaxos's clients: the store is in the replicas'
 * processes): the generator, the side table and one latency histogram, no tables, no apply threads. */
int kv_client_init(const struct kv_opts *o)
{
	O = *o;
	if (!O.parts || O.parts > KV_MAX_PARTS || !O.keys)
		return -EINVAL;
	P = aligned_alloc(64, sizeof *P);
	side = calloc(SIDE_N, sizeof *side);
	if (!P || !side)
		return -ENOMEM;
	memset(P, 0, sizeof *P);
	P->hist = calloc(HN, sizeof *P->hist);
	if (!P->hist)
		return -ENOMEM;
	nstat = 1;
	gen_init();
	return 0;
}

/* The reply to one of this process's pieces: its commands are done now. */
void kv_client_done(const void *piece)
{
	const struct kv_cmd *c = piece;
	const struct own_slot *s = &side[c->piece % SIDE_N];
	uint64_t now = kv_now();
	for (uint32_t k = 0; k < c->n && k < KV_PIECE_CMDS; k++) {
		uint64_t l = now > s->t0[k] ? now - s->t0[k] : 0;
		P->lat_n++;
		P->lat_sum += l;
		if (l > P->lat_max) P->lat_max = l;
		if (l / HB < HN) P->hist[l / HB]++; else P->lat_over++;
	}
	P->n_own += c->n;
}

void kv_stop(void)
{
	stopping = 1;
	for (uint32_t i = 0; i < O.parts; i++)
		pthread_join(P[i].tid, NULL);
}

static inline void push(struct part *p, uint64_t x)
{
	if (p->tail - p->head_cache >= QN) {
		if (p->tail - (p->head_cache = __atomic_load_n(&p->head, __ATOMIC_ACQUIRE)) >= QN) {
			q_stalls++;
			while (p->tail - (p->head_cache = __atomic_load_n(&p->head, __ATOMIC_ACQUIRE)) >= QN)
				relax();
		}
	}
	p->ring[p->tail & (QN - 1)] = x;
	__atomic_store_n(&p->tail, p->tail + 1, __ATOMIC_RELEASE);
}

int kv_deliver(const void *piece)
{
	const struct kv_cmd *c = piece;
	if (!c->n || c->n > KV_PIECE_CMDS || c->part >= O.parts || ((uintptr_t)piece & 63)) {
		bad_pieces++;
		return -1;
	}
	push(&P[c->part], (uint64_t)(uintptr_t)piece);
	return 0;
}

void kv_mark(uint64_t pos)
{
	for (uint32_t i = 0; i < O.parts; i++)
		push(&P[i], (pos << 1) | 1);
}

uint64_t kv_applied(void)
{
	uint64_t m = UINT64_MAX;
	for (uint32_t i = 0; i < O.parts; i++) {
		uint64_t a = __atomic_load_n(&P[i].applied, __ATOMIC_ACQUIRE);
		if (a < m) m = a;
	}
	return m;
}

/* ---------------------------------------------------------------- a baseline's log entries */
static uint64_t ent_n, ent_marked;

void kv_apply_entry(const void *entry, uint32_t len)
{
	/* a slot is free once a mark past it is applied: the marks are entry counts */
	while (ent_n - kv_applied() >= ENT_N - 2 * ENT_MARK) {
		if (ent_marked < ent_n)
			kv_entry_flush();
		relax();
	}
	uint8_t *slot = ent[ent_n & (ENT_N - 1)];
	memcpy(slot, entry, len < KV_PIECE_BYTES ? len : KV_PIECE_BYTES);
	if (len < KV_PIECE_BYTES)
		memset(slot + len, 0, KV_PIECE_BYTES - len);
	kv_deliver(slot);
	if (++ent_n - ent_marked >= ENT_MARK)
		kv_entry_flush();
}

void kv_entry_flush(void)
{
	if (ent_marked == ent_n)
		return;
	kv_mark(ent_n);
	ent_marked = ent_n;
}

int kv_entry_drain(uint64_t timeout_ns)
{
	uint64_t t0 = kv_now();
	kv_entry_flush();
	while (kv_applied() < ent_n)
		if (kv_now() - t0 > timeout_ns)
			return -1;
	return 0;
}

/* ---------------------------------------------------------------- the client */
/* YCSB's keys, drawn in advance (the producer has ~10 ns a command at the peak): 2^22 ids, each with its
 * partition in the top byte, cycled. Uniform, or YCSB's ScrambledZipfian (Gray et al.'s generator over the
 * ranks, the rank hashed onto the key space so the hot keys spread over the partitions). */
#define GEN_N (1u << 22)
#define GAP_N (1u << 16)
static uint64_t *gen;
static float *gaps;                 /* exponential with mean 1 */

static double zeta(uint64_t n, double theta)
{
	double s = 0;
	for (uint64_t i = 1; i <= n; i++)
		s += exp(-theta * log((double)i));
	return s;
}

static void gen_init(void)
{
	uint64_t s = mix64(O.seed * 0x9e3779b97f4a7c15ull + O.node + 1) | 1;
	double zn = 0, eta = 0, alpha = 0, theta = O.zipf;

	gen = kv_huge_alloc(GEN_N * sizeof *gen);
	gaps = malloc(GAP_N * sizeof *gaps);
	if (theta > 0) {
		zn = zeta(O.keys, theta);
		alpha = 1 / (1 - theta);
		eta = (1 - pow(2.0 / O.keys, 1 - theta)) / (1 - zeta(2, theta) / zn);
	}
	for (uint32_t i = 0; i < GEN_N; i++) {
		uint64_t id;
		if (theta > 0) {
			double u = (xorshift(&s) >> 11) * 0x1.0p-53, uz = u * zn;
			uint64_t r = uz < 1 ? 0 : uz < 1 + pow(0.5, theta) ? 1 : (uint64_t)(O.keys * pow(eta * u - eta + 1, alpha));
			id = mix64(r) % O.keys;
		} else {
			id = xorshift(&s) % O.keys;
		}
		gen[i] = id | ((mix64(id) % O.parts) << 56);
	}
	for (uint32_t i = 0; i < GAP_N; i++)
		gaps[i] = (float)-log(((xorshift(&s) >> 11) + 1) * 0x1.0p-53);
}

/* the producer's counts, read at the end */
static struct {
	uint64_t offered, rejected, pieces, cmds, partial, late, lag_max, lag_at, first_post;
} cst __attribute__((aligned(64)));

/* The client's state: one producer thread drives it, through kv_client_poll() (kv_client_run's loop, or a
 * system's own producer loop between its other duties: Waverunner's holds and heartbeats). */
static struct {
	struct kv_cmd open[KV_MAX_PARTS][KV_PIECE_CMDS] __attribute__((aligned(64)));
	uint64_t t0[KV_MAX_PARTS][KV_PIECE_CMDS];
	uint32_t cnt[KV_MAX_PARTS], gi, ai, since_db;
	uint64_t rs, piece_no, vctr, next, last;
	double mean, tokens, per_ns;
	struct kv_client_opts c;
	struct kv_sys s;
} cl;

void kv_client_start(const struct kv_client_opts *c, const struct kv_sys *s)
{
	if (!gen)
		gen_init();
	memset(&cl, 0, sizeof cl);
	cl.c = *c;
	cl.s = *s;
	cl.rs = mix64(O.seed + 77 * O.node + 5) | 1;
	cl.mean = 1e9 / c->rate;
	cl.tokens = c->piece_burst;
	cl.per_ns = c->piece_rate / 1e9;
	cl.next = cl.last = c->t_start;
}

/* Post partition q's open piece. A refused post (the system's queue full) keeps the piece: it goes on filling and
 * is tried again; only a command arriving for a full piece that still cannot go is rejected. (Rejecting the piece's
 * commands on a refused post, the first version, made an overloaded Mu post and lose 1-2-command pieces as fast as
 * its queue refused them: 77 % rejected at fill 2.0, 2026-11-04.) */
static int emit(uint32_t q)
{
	uint32_t n = cl.cnt[q];
	cl.open[q][0].n = (uint8_t)n;
	cl.open[q][0].node = (uint8_t)O.node;
	cl.open[q][0].piece = cl.piece_no;
	memcpy(side[cl.piece_no % SIDE_N].t0, cl.t0[q], n * sizeof(uint64_t));
	if (cl.s.post(cl.s.ctx, cl.open[q], n * KV_CMD_BYTES) == 0) {
		if (!cl.piece_no)
			cst.first_post = kv_now();
		cl.piece_no++;
		cst.pieces++;
		cst.cmds += n;
		cst.partial += n < KV_PIECE_CMDS;
		cl.tokens -= 1;
		if (cl.s.doorbell && ++cl.since_db >= cl.c.db_batch) {
			cl.s.doorbell(cl.s.ctx);
			cl.since_db = 0;
		}
		cl.cnt[q] = 0;
		return 0;
	}
	return -1;
}

int kv_client_poll(uint64_t now)
{
	if (now < cl.c.t_start || now >= cl.c.t_end)
		return 0;
	cl.tokens += (double)(now - cl.last) * cl.per_ns;
	if (cl.tokens > cl.c.piece_burst)
		cl.tokens = cl.c.piece_burst;
	cl.last = now;
	if (cl.next <= now) {
		uint64_t lag = now - cl.next;
		if (lag > 20000) cst.late++;
		if (lag > cst.lag_max) { cst.lag_max = lag; cst.lag_at = cl.next; }
	}
	uint32_t due = 0;
	for (; cl.next <= now && due < 256; due++) {    /* every command due (bounded: the doorbell) */
		uint64_t g = gen[cl.gi++ & (GEN_N - 1)], id = g & ((1ull << 56) - 1), h = mix64(id);
		uint32_t q = (uint32_t)(g >> 56), k = cl.cnt[q];
		if (k == KV_PIECE_CMDS && emit(q)) {    /* its piece is full and still refused: this command is rejected */
			cst.offered++;
			cst.rejected++;
			cl.next += (uint64_t)(cl.mean * gaps[cl.ai++ & (GAP_N - 1)]);
			continue;
		}
		k = cl.cnt[q];
		struct kv_cmd *cmd = &cl.open[q][k];
		cmd->part = (uint8_t)q;
		make_key(cmd->key, id, h);
		if (xorshift(&cl.rs) % 100 < O.read_pct) {
			cmd->op = KV_GET;
		} else {
			cmd->op = KV_PUT;
			for (int w = 0; w < 4; w++) {
				uint64_t v = cl.vctr++;
				memcpy(cmd->val + 8 * w, &v, 8);
			}
		}
		cl.t0[q][k] = cl.next;
		cst.offered++;
		cl.cnt[q] = k + 1;
		if (k + 1 == KV_PIECE_CMDS)
			emit(q);
		cl.next += (uint64_t)(cl.mean * gaps[cl.ai++ & (GAP_N - 1)]);
	}
	if (cl.next > now) {                    /* nothing due: partial pieces, the oldest first, as tokens allow */
		while (cl.tokens >= 1) {
			int best = -1;
			for (uint32_t q = 0; q < O.parts; q++)
				if (cl.cnt[q] && (best < 0 || cl.t0[q][0] < cl.t0[best][0]))
					best = (int)q;
			if (best < 0 || emit((uint32_t)best))
				break;
		}
		if (cl.s.doorbell && cl.since_db) {
			cl.s.doorbell(cl.s.ctx);
			cl.since_db = 0;
		}
	}
	return due > 0;
}

void kv_client_run(const struct kv_client_opts *c, const struct kv_sys *s, volatile int *stop)
{
	kv_client_start(c, s);
	while (kv_now() < c->t_start)
		;
	for (;;) {
		uint64_t now = kv_now();
		if (now >= c->t_end || *stop)
			break;
		kv_client_poll(now);
	}
	if (s->doorbell && cl.since_db)
		s->doorbell(s->ctx);
}

/* ---------------------------------------------------------------- results */
static uint64_t *hsum;
void kv_totals(struct kv_totals *t)
{
	memset(t, 0, sizeof *t);
	t->offered = cst.offered; t->rejected = cst.rejected; t->posted_pieces = cst.pieces; t->posted_cmds = cst.cmds;
	t->partial_pieces = cst.partial; t->sched_late = cst.late; t->sched_lag_max_ns = cst.lag_max;
	t->sched_lag_at = cst.lag_at;
	t->bad_pieces = bad_pieces;
	if (!hsum)
		hsum = calloc(HN, sizeof *hsum);
	memset(hsum, 0, HN * sizeof *hsum);
	uint64_t sum = 0;
	for (uint32_t i = 0; i < nstat; i++) {
		struct part *p = &P[i];
		t->applied += p->n_applied; t->gets += p->n_gets; t->puts += p->n_puts; t->own_done += p->n_own;
		t->own_unknown += p->n_unknown;
		t->lat_n += p->lat_n; t->lat_over += p->lat_over; sum += p->lat_sum;
		if (p->lat_max > t->lat_max_ns) t->lat_max_ns = p->lat_max;
		if (p->gap_max > t->apply_gap_max_ns) { t->apply_gap_max_ns = p->gap_max; t->apply_gap_at = p->gap_at; t->apply_gap_part = i; }
		if (p->first_at && (!t->first_apply || p->first_at < t->first_apply)) t->first_apply = p->first_at;
		for (uint32_t b = 0; b < HN; b++)
			hsum[b] += p->hist[b];
	}
	t->lat_mean_us = t->lat_n ? sum / 1e3 / t->lat_n : 0;
	t->q_stalls = q_stalls;
	t->first_post = cst.first_post;
}

double kv_lat_pct(double q)
{
	uint64_t n = 0, seen = 0, over = 0, max = 0;
	for (uint32_t i = 0; i < nstat; i++) { n += P[i].lat_n; over += P[i].lat_over; if (P[i].lat_max > max) max = P[i].lat_max; }
	uint64_t want = (uint64_t)ceil(q * n);
	if (!n || !hsum)
		return 0;
	for (uint32_t b = 0; b < HN; b++)
		if ((seen += hsum[b]) >= want)
			return (b + 0.5) * HB / 1e3;
	return max / 1e3;
}

void kv_write_hist(FILE *f)
{
	uint64_t over = 0, max = 0, n = 0;
	fprintf(f, "# own command latency, ns: bin_lo count (bins of %d ns)\n", HB);
	for (uint32_t b = 0; b < HN; b++)
		if (hsum && hsum[b])
			fprintf(f, "%u %" PRIu64 "\n", b * HB, hsum[b]);
	for (uint32_t i = 0; i < nstat; i++) { over += P[i].lat_over; n += P[i].lat_n; if (P[i].lat_max > max) max = P[i].lat_max; }
	fprintf(f, "# over %" PRIu64 " max %" PRIu64 " n %" PRIu64 "\n", over, max, n);
}

/* The state at the marks every partition recorded: CRC32C of the partitions' CRCs in partition order. Two
 * replicas that applied the same log print the same line for every pos both reached. */
void kv_write_digests(FILE *f)
{
	for (uint32_t j = 0; j < P[0].ndig; j++) {
		uint64_t pos = P[0].dig[j][0];
		uint8_t b[KV_MAX_PARTS * 4 + 48] = { 0 };
		int all = 1;
		for (uint32_t i = 0; i < O.parts; i++) {
			if (j >= P[i].ndig || P[i].dig[j][0] != pos) { all = 0; break; }
			uint32_t v = (uint32_t)P[i].dig[j][1];
			memcpy(b + 4 * i, &v, 4);
		}
		if (!all)
			break;
		uint32_t c = 0;
		for (uint32_t off = 0; off < O.parts * 4; off += 48)
			c = crc48(c, b + off);
		fprintf(f, "DIGEST %" PRIu64 " %08x\n", pos, c);
	}
}

/* s after the client's schedule start (-1 on a replica without a client: its clock is another host's) */
static double rel(uint64_t t)
{
	return cl.c.t_start && t ? ((double)t - (double)cl.c.t_start) / 1e9 : -1.0;
}

/* The store's SUMMARY fields (one line's worth, no newline), the same on every system: after kv_stop(). */
void kv_print_fields(FILE *f, double seconds)
{
	struct kv_totals t;
	kv_totals(&t);
	fprintf(f, "kv_parts=%u kv_keys=%" PRIu64 " kv_zipf=%.2f kv_read_pct=%u offered=%" PRIu64 " rejected=%" PRIu64
		" pieces=%" PRIu64 " pieces_partial=%" PRIu64 " fill=%.2f own_per_s=%.0f log_per_s=%.0f applied=%" PRIu64
		" gets=%" PRIu64 " puts=%" PRIu64 " own_done=%" PRIu64 " own_unknown=%" PRIu64 " bad=%" PRIu64
		" sched_late=%" PRIu64 " sched_lag_max_us=%.1f lat_mean_us=%.3f lat_p50_us=%.3f lat_p90_us=%.3f"
		" lat_p99_us=%.3f lat_p999_us=%.3f lat_p9999_us=%.3f lat_p99999_us=%.3f lat_max_us=%.3f lat_over=%" PRIu64
		" apply_gap_max_us=%.1f apply_gap_at_s=%.3f apply_gap_part=%u q_stalls=%" PRIu64 " sched_lag_at_s=%.3f"
		" first_post_ms=%.3f first_apply_ms=%.3f",
		O.parts, O.keys, O.zipf, O.read_pct, t.offered, t.rejected, t.posted_pieces, t.partial_pieces,
		t.posted_pieces ? (double)t.posted_cmds / t.posted_pieces : 0.0, t.own_done / seconds, t.applied / seconds,
		t.applied, t.gets, t.puts, t.own_done, t.own_unknown, t.bad_pieces, t.sched_late, t.sched_lag_max_ns / 1e3,
		t.lat_mean_us, kv_lat_pct(0.5), kv_lat_pct(0.9), kv_lat_pct(0.99), kv_lat_pct(0.999), kv_lat_pct(0.9999),
		kv_lat_pct(0.99999), t.lat_max_ns / 1e3, t.lat_over,
		t.apply_gap_max_ns / 1e3, rel(t.apply_gap_at), t.apply_gap_part, t.q_stalls, rel(t.sched_lag_at),
		rel(t.first_post) * 1e3, rel(t.first_apply) * 1e3);
}
