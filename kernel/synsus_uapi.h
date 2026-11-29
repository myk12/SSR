/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * synsus_uapi.h - the user-space ABI of /dev/synsusN (kernel/synsus_datapath.c, synsus_control.c)
 *
 * One device node per Synsus NIC. It offers the same hardware two ways:
 *
 *   THE KERNEL-MEDIATED PATH        write() / read() / poll()
 *     write(fd, piece, n)   n in 1..SYNSUS_PROPOSAL_PIECE_BYTES: the kernel copies
 *                           the piece into the next proposal ring entry and
 *                           rings the doorbell. Blocks while the ring is full
 *                           (EAGAIN with O_NONBLOCK).
 *                           n = k x SYNSUS_PROPOSAL_PIECE_BYTES, k > 1: a batch of
 *                           k whole pieces, one doorbell (SYNSUS_TX_MODE_LAZY only).
 *                           Takes as many as the ring has room for and returns
 *                           their bytes (a short write); blocks only while the
 *                           ring is full.
 *     read(fd, buf, cap)    the next decided round: a struct synsus_delivery
 *                           followed by the payload of every readable node,
 *                           copied out of the payload ring. Blocks until a
 *                           record arrives (EAGAIN with O_NONBLOCK; EMSGSIZE if
 *                           cap is too small - nothing is consumed then).
 *                           With SYNSUS_IOC_SET_RX_BATCH n > 1 it returns up to n
 *                           rounds that are already decided, each a delivery
 *                           at an 8-byte-aligned offset (SYNSUS_DLV_SIZE), as many
 *                           as fit in cap; it waits only for the first.
 *                           Our own committed pieces are in it too (LOCAL
 *                           DELIVERY, docs/local_delivery.md): copied from the
 *                           proposal ring, where the NIC read them, not from
 *                           the payload ring, which never holds them.
 *                           An event record (HALT / LEAVE / JOIN,
 *                           record[SYNSUS_VERDICT_OFF_KIND] != 0) comes back the
 *                           same way; a halt's frag_count is its row, not
 *                           pages. A HALT or LEAVE carries, as our node's
 *                           bytes, the pieces of the rounds it left unjudged
 *                           (own_sent[] a round): their outcome comes later as
 *                           an OUTCOME delivery (SYNSUS_VERDICT_KIND_OUTCOME, no
 *                           bytes) once the control plane knows it.
 *     poll()                POLLIN when read() would not block.
 *
 *   THE ZERO-COPY PATH              mmap() + SYNSUS_IOC_GET_INFO
 *     The three rings and the register page are mapped into the process at the
 *     offsets GET_INFO reports. The application writes entries itself, rings
 *     the doorbell with one 32-bit store to the mapped PROP_PRODUCER register,
 *     polls the verdict ring's seq field and reads pages in place - and its
 *     own committed pieces in the proposal ring, where it wrote them; an entry
 *     is its own again only once its round is decided (docs/local_delivery.md).
 *
 * Both paths share the driver's rings. The kernel path keeps its own cursor
 * into the verdict ring; a zero-copy application keeps its own. Nothing in the
 * hardware is "consumed", records simply age out after 2^ver_depth_log2
 * records, and pages after 2^pay_depth_log2 rounds (usually first), so the two may coexist, but a process should pick one.
 *
 * Every multi-byte field IN THE RINGS is big-endian (the wire and record
 * formats, rtl/synsus_packet.vh and rtl/synsus_verdict.vh). Every field in the
 * structs below is host order.
 */
#ifndef SYNSUS_UAPI_H
#define SYNSUS_UAPI_H

#include <linux/ioctl.h>
#include <linux/types.h>

#define SYNSUS_DEV_NAME_FMT        "synsus%d"

/* The rings and registers in the mmap() address space of the device. */
#define SYNSUS_MMAP_PROP_RING      0x00000000ULL   /* 2^prop_depth_log2_max entries of 1 KiB (2^prop_depth_log2 in use) */
#define SYNSUS_MMAP_PAY_RING       0x10000000ULL   /* pay_ring_bytes; in use 2^pay_depth_log2 * N regions of 2^region_shift */
#define SYNSUS_MMAP_VER_RING       0x20000000ULL   /* 2^ver_depth_log2 records of 64 B */
#define SYNSUS_MMAP_REGS           0x30000000ULL   /* the Synsus register page, 4 KiB, uncached */
#define SYNSUS_MMAP_OUTCOME        0x40000000ULL   /* the outcome ring: one page, SYNSUS_OUTCOME_SLOTS x struct synsus_outcome */

struct synsus_info {
	__u32 node_id;
	__u32 node_count;
	__u32 round_ns;
	__u32 page_bytes;           /* 1024: an entry, a frame, a page */
	__u32 region_shift;         /* a node's pages for one round: 2^region_shift bytes */
	__u32 pay_depth_log2;       /* payload ring: 2^n rounds */
	__u32 ver_depth_log2;       /* verdict ring: 2^n records */
	__u32 prop_depth_log2;      /* proposal ring: 2^n entries in use (set at CONFIGURE) */
	__u64 prop_ring_bytes;
	__u64 pay_ring_bytes;       /* allocated once at probe (pay_ring_mib); CONFIGURE cuts it */
	__u64 ver_ring_bytes;
	__u32 regs_bytes;           /* 4096 */
	__u32 pipe_depth;           /* D as configured (CFG_PIPE_DEPTH): R is decided at R+D's deadline */
	__u64 round_offset;         /* O as configured: the time of round r starts at (r - O) * round_ns */
	/* the bitstream's constants that synsusd's derivation of the round needs
	 * (the BUILD and LIMITS registers) */
	__u32 settle_ns;            /* the presence tracker's settle after the last arrival */
	__u32 eval_settle_cycles;   /* from the control deadline to the evaluation */
	__u32 clk_mhz;
	__u32 line_rate_gbps;
	__u32 stage_slots;          /* receive stage slots: a frame holds one until its DMA write completes */
	__u32 region_pages;         /* the ceiling on frags_per_round (LIMITS: the largest region's pages) */
	__u32 prop_slots;
	/* how far CONFIGURE may cut the rings (LIMITS2, and the proposal ring as
	 * allocated): docs/rev104.md section 2 */
	__u32 region_shift_max;
	__u32 pay_depth_log2_max;
	__u32 prop_depth_log2_max;
	__u32 pipe_depth_max;       /* LIMITS2: the deepest pipeline the bitstream supports (3) */
	__u32 node_count_max;       /* LIMITS2: the most nodes the bitstream serves (RB 0xA00) */
};

/*
 * The cluster and the round, as final numbers. synsusd derives them from
 * synsus.cfg and synsus_info's build constants (the FPGA derives nothing); the
 * driver writes them into the 0x040 block with the core disabled, cuts the
 * rings it allocated at probe as the geometry says (it refuses one that does
 * not fit: -EINVAL), and re-reads the identity. Nothing is reallocated: an
 * mmap()ed ring stays valid. Before the first ACTIVATE of a run; never while
 * one is in progress.
 */
struct synsus_config {
	__u32 node_id;
	__u32 node_count;
	__u32 quorum;               /* witnesses needed to commit; N/2+1 */
	__u8  src_mac[6];
	__u16 pad;
	__u32 round_ns;
	__u32 rounds_per_sec;       /* 1e9 / round_ns, which must divide */
	__u32 tx_start_ns;          /* our control frame leaves here: x, any offset; round cur - D's
				     * counts freeze at x - settle (docs/pipeline.md) */
	__u32 ctrl_deadline_ns;     /* peers' control frames in by; R is decided here in R+D */
	__u32 pay_cutoff_ns;        /* no fragment starts at or after */
	__u32 pace_period;          /* cycles from one fragment's start to the next one's */
	__u32 pay_gap;              /* cycles from our control frame to our first fragment */
	__u32 frags_per_round;      /* <= region_pages */
	__u32 probe;                /* 1: stamp the latency probe into every fragment's payload */
	/* the rings' geometry for this round length (docs/rev104.md 2) */
	__u32 region_shift;         /* log2 bytes of one (round, node) region: >= frags_per_round pages */
	__u32 pay_depth_log2;       /* payload ring: 2^n rounds; 2^n * N * region <= pay_ring_bytes */
	__u32 prop_depth_log2;      /* proposal ring: 2^n entries <= 2^prop_depth_log2_max */
	__u32 pipe_depth;           /* D, 1..pipe_depth_max: R decided at R+D's deadline (docs/pipeline.md) */
	__u32 pay_pre_end_ns;       /* fragments may also start before our control frame, in [16, this);
				     * 0 = only after it (rev107: the control frame mid-round) */
	__u32 pad2;
	__u64 round_offset;         /* O: round_id = PHC ns / round_ns + O (docs/run_timebase.md 6);
				     * 0 = the absolute mapping; changes only with the round length */
};

struct synsus_activate {
	__u32 run_id;               /* the low 32 bits of the control plane's run id (PHC us << 4 | proposer, docs/run_timebase.md 10): tested for equality only, repeats every 268 s */
	__u32 membership;           /* bitmap of nodes */
	__u64 effective_round;      /* join at the first boundary >= this; 0 = now + rounds_ahead
				     * (the driver enables the core first: a disabled core's
				     * CUR_ROUND reads 0). Refused with -ETIME unless it is at
				     * least D+2 rounds ahead: the D rounds before it must carry
				     * no payload (count_ack.md 12, docs/pipeline.md), so the
				     * activation has to be pending before the first opens */
	__u32 rounds_ahead;         /* used when effective_round is 0 */
	__u32 reserved;
};

struct synsus_status {
	__u32 core_status;          /* SYNSUS_CORE_STATUS_* */
	__u32 cur_run_id;
	__u32 sound_set;
	__u32 membership;
	__u64 cur_round;
	__u64 round_count;
	__u64 commit_count;
	__u32 halt_count;
	__u32 halt_reason;
	__u64 halt_round;
	__u32 halt_witness;
	__u32 halt_membership;
	__u32 halt_sound_set;       /* [7:0] produced, [15:8] before */
	__u32 fault;
	__u32 prop_status;
	__u32 prop_producer;
	__u32 prop_consumer;
	__u32 dlv_status;
	__u64 seq;                  /* the next verdict record's seq */
	/* the latency probes (SYNSUS_REG_TX_CTRL_TOD_LO ..): the ns of a ToD of the
	 * PHC (sec << 32 | ns until RB 0xA00; the upper half is 0 now), control
	 * frames only; 0 until one has been seen */
	__u64 tx_ctrl_tod;          /* our last control frame left the tx engine */
	__u64 tx_mac_tod;           /* the MAC finished sending our last frame */
	__u64 rx_mac_tod[8];        /* the MAC finished receiving peer k's last control frame */
	__u64 rx_ladder_tod[8];     /* it reached the receive ladder */
	/* our ack vector about HALT_ROUND, or the round before it for a time fault (node k at [8k +: 8]), with
	 * halt_sound_set[15:8] the row the control plane's recovery reads */
	__u64 halt_self_ack;
};

/* SYNSUS_REG_ROUND_COUNT_LO (0x400) .. SYNSUS_REG_VERDICT_STALE (0x534), one word each. */
#define SYNSUS_COUNTERS_BASE       0x400
#define SYNSUS_COUNTERS_WORDS      78
struct synsus_counters {
	__u32 w[SYNSUS_COUNTERS_WORDS];
};
#define SYNSUS_COUNTER(c, reg)     ((c)->w[((reg) - SYNSUS_COUNTERS_BASE) / 4])

/*
 * What read() returns: this header, then payload. node_off[k] / node_len[k]
 * locate node k's committed bytes after the header (the pages' payloads
 * concatenated, each cut at the length its frame header carried). Our own
 * node's are the committed proposal-ring entries own_first .. + frag_count[self]
 * - 1, a whole piece (960 B) each: an entry is sent whole, zero-padded.
 * own_sent[]: a commit, own_sent[0] = frag_count[self]; a HALT / LEAVE, the
 * entries each of rounds U .. U+3 sent (their bytes are ours in this delivery,
 * in that order); an OUTCOME, own_sent[0] = what its round sent and
 * frag_count[self] what of it committed.
 */
/* One delivery's bytes in a batched read(): the next starts at the next multiple of 8. */
#define SYNSUS_DLV_SIZE(d)         ((sizeof(struct synsus_delivery) + (d)->total_len + 7) & ~(size_t)7)

struct synsus_delivery {
	__u8  record[64];           /* the verdict record as written (big-endian fields) */
	__u64 round_id;
	__u64 seq;
	__u32 run_id;
	__u8  commit_set;
	__u8  present_set;
	__u8  node_count;
	__u8  self_index;
	__u16 frag_count[8];
	__u32 own_first;            /* our first proposal-ring entry of the round (of U for an event) */
	__u8  own_sent[4];
	__u32 node_off[8];
	__u32 node_len[8];
	__u32 total_len;            /* sum of node_len */
};

#define SYNSUS_IOC_MAGIC           'S'
#define SYNSUS_IOC_GET_INFO        _IOR(SYNSUS_IOC_MAGIC, 0x01, struct synsus_info)
#define SYNSUS_IOC_ACTIVATE        _IOW(SYNSUS_IOC_MAGIC, 0x02, struct synsus_activate)
#define SYNSUS_IOC_REBOOT          _IO(SYNSUS_IOC_MAGIC, 0x03)     /* clears a halt; then ACTIVATE with a fresh run id */
#define SYNSUS_IOC_DISABLE         _IO(SYNSUS_IOC_MAGIC, 0x04)     /* enable off, then wait until the run ends at the next boundary (-ETIMEDOUT after 10 ms) */
#define SYNSUS_IOC_GET_STATUS      _IOR(SYNSUS_IOC_MAGIC, 0x05, struct synsus_status)
#define SYNSUS_IOC_GET_COUNTERS    _IOR(SYNSUS_IOC_MAGIC, 0x06, struct synsus_counters)
#define SYNSUS_IOC_PROP_FLUSH      _IO(SYNSUS_IOC_MAGIC, 0x07)     /* drop every entry not yet on the wire */
#define SYNSUS_IOC_PROP_CLEAR_ERR  _IO(SYNSUS_IOC_MAGIC, 0x08)     /* after a failed read: re-read from the failed entry */
#define SYNSUS_IOC_SET_DELIVERY    _IOW(SYNSUS_IOC_MAGIC, 0x09, __u32)   /* SYNSUS_DLV_CTRL_* bits */
#define SYNSUS_IOC_RESET_CURSOR    _IO(SYNSUS_IOC_MAGIC, 0x0a)     /* read() continues from the hardware's next seq */
#define SYNSUS_IOC_ENABLE          _IO(SYNSUS_IOC_MAGIC, 0x0b)     /* timing on, no run: CUR_ROUND follows the PHC */
#define SYNSUS_IOC_CONFIGURE       _IOW(SYNSUS_IOC_MAGIC, 0x0c, struct synsus_config)   /* the cluster and the round */
#define SYNSUS_IOC_SET_TX_MODE     _IOW(SYNSUS_IOC_MAGIC, 0x0d, __u32)   /* SYNSUS_TX_MODE_*: how write() checks for room */
#define SYNSUS_IOC_SET_WATCHDOG    _IOW(SYNSUS_IOC_MAGIC, 0x0e, __u32)   /* rounds without a kick before a running
								    * node leaves at a boundary; 0 off */
#define SYNSUS_IOC_KICK            _IO(SYNSUS_IOC_MAGIC, 0x0f)     /* restart the watchdog (the control plane, periodically) */
#define SYNSUS_IOC_SET_RX_BATCH    _IOW(SYNSUS_IOC_MAGIC, 0x10, __u32)   /* read() returns up to this many rounds (1..64) */
#define SYNSUS_IOC_POST_OUTCOME    _IOW(SYNSUS_IOC_MAGIC, 0x11, struct synsus_outcome)   /* the control plane: a round settled */

/*
 * THE OUTCOME RING (local delivery, docs/local_delivery.md). A HALT or LEAVE
 * leaves up to four rounds this node sent in but never judged; their outcome
 * is the control plane's to find (a peer's commit record, a recovery decision,
 * or a new log). synsusd posts one entry a round (SYNSUS_IOC_POST_OUTCOME); the
 * application maps the page (SYNSUS_MMAP_OUTCOME) and polls it like the verdict
 * ring, seq for freshness (slots primed with ~0, seq from 0), or gets each one
 * from read() as an OUTCOME delivery. Our entries own_first .. + committed - 1
 * of the round are in the log; own_first + committed .. + sent - 1 were sent
 * and are not (they failed: proposing them again is the application's call).
 */
#define SYNSUS_OUTCOME_SLOTS       64
#define SYNSUS_OUTCOME_COMMITTED   1           /* committed own entries: `committed` of `sent` */
#define SYNSUS_OUTCOME_CUT         2           /* the log ends before this round: none committed */
#define SYNSUS_OUTCOME_UNKNOWN     3           /* nobody could say (in time): treat as not committed */
#define SYNSUS_VERDICT_KIND_OUTCOME 4          /* read()'s delivery of one; never written by the NIC */
struct synsus_outcome {
	__u64 seq;                  /* assigned by the driver */
	__u64 run_id;               /* the control plane's 64-bit run id (records carry its low 32 bits) */
	__u64 round_id;
	__u32 own_first;
	__u16 sent;
	__u16 committed;
	__u8  outcome;              /* SYNSUS_OUTCOME_* */
	__u8  pad[7];
	__u16 frag_count[8];        /* the round's decided counts, where known */
	__u8  pad2[8];
};

/* How write() finds room in the proposal ring. Both stay, so the two kernel
 * paths can be measured side by side (the bench's --mode copy / copyfast):
 *   LAZY       (default) our own producer copy, the consumer register read
 *              only when the ring looks full: a syscall, a copy of up to 960 B
 *              and a posted doorbell per piece (one per batch of k pieces, n = k x
 *              SYNSUS_PROPOSAL_PIECE_BYTES).
 *   REG_READS  PROP_PRODUCER, PROP_CONSUMER and PROP_STATUS read on every
 *              call, as write() did until 2026-10-06: three non-posted PCIe
 *              round trips, ~2.5 of its 3.2 us, a single writer capped at
 *              ~290k pieces/s. */
#define SYNSUS_TX_MODE_LAZY        0
#define SYNSUS_TX_MODE_REG_READS   1

#endif /* SYNSUS_UAPI_H */
