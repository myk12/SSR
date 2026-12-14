/* SPDX-License-Identifier: BSD-2-Clause-Views */
#ifndef SYNSUS_REGS_H
#define SYNSUS_REGS_H

#define SYNSUS_APP_ID 0x53535201
#define SYNSUS_RB_TYPE 0x53535201
#define SYNSUS_RB_VERSION 0x00000B00   /* the map in rtl/synsus_csr.v; the probe refuses any other */

#define SYNSUS_AUXILIARY_NAME "mqnic.app_53535201"

/*
 * The register map: refer to rtl/synsus_csr.v
 */

/* identity and build constants (all read-only but SCRATCH; who this node is and
 * the round it runs are the 0x040 block itself) */
#define SYNSUS_REG_TYPE            0x000
#define SYNSUS_REG_VERSION         0x004
#define SYNSUS_REG_NEXTPTR         0x008
#define SYNSUS_REG_SCRATCH         0x00c
#define SYNSUS_REG_PAGE_BYTES      0x01c
#define SYNSUS_REG_BUILD           0x024   /* see SYNSUS_BUILD_* */
#define SYNSUS_REG_LIMITS          0x028   /* see SYNSUS_LIMITS_* */
#define SYNSUS_REG_LIMITS2         0x02c   /* see SYNSUS_LIMITS2_* */
#define SYNSUS_REG_VERDICT_DEPTH   0x030   /* [7:0] the verdict ring's depth, log2 records */

/* What the control plane's derivation of the round needs from the bitstream. */
#define SYNSUS_BUILD_ACK_FREEZE_NS(b)    ((b) & 0xff)          /* round cur - D's counts freeze this long before x */
#define SYNSUS_BUILD_EVAL_SETTLE_CYC(b)  (((b) >> 8) & 0xff)   /* cycles from the deadline to the evaluation */
#define SYNSUS_BUILD_CLK_MHZ(b)          (((b) >> 16) & 0xff)
#define SYNSUS_BUILD_LINE_RATE_GBPS(b)   (((b) >> 24) & 0xff)
/* What the configuration must stay within. */
#define SYNSUS_LIMITS_STAGE_SLOTS(l)     ((l) & 0xffff)        /* receive stage slots: a frame holds one until its DMA write completes */
#define SYNSUS_LIMITS_PROP_SLOTS(l)      (((l) >> 16) & 0xff)
#define SYNSUS_LIMITS_MAX_FRAGS(l)       (((l) >> 24) & 0xff)  /* the ceiling on CFG_FRAGS_PER_ROUND */
#define SYNSUS_LIMITS2_REGION_SHIFT_MAX(l)  ((l) & 0xff)       /* the largest region CFG_PAY_GEOMETRY may name */
#define SYNSUS_LIMITS2_PAY_DEPTH_MAX(l)     (((l) >> 8) & 0xff)  /* the deepest payload ring, log2 rounds */
#define SYNSUS_LIMITS2_PIPE_MAX(l)          (((l) >> 16) & 0xff) /* the deepest pipeline CFG_PIPE_DEPTH may name (3) */
#define SYNSUS_LIMITS2_NODE_MAX(l)          (((l) >> 24) & 0xff) /* the most nodes CFG_NODE's count may name */

/*
 * The cluster and the round (rtl/synsus_csr.v, 0x040). The FPGA derives nothing:
 * the control plane computes every instant from its configuration and BUILD, and
 * writes them here before the first activation. Writable only while CORE_CONTROL.enable is 0 and
 * CORE_STATUS.running has dropped (the run ends at the next round boundary).
 */
#define SYNSUS_REG_CFG_NODE            0x040   /* [7:0] node id, [15:8] node count */
#define SYNSUS_REG_CFG_QUORUM          0x044   /* [3:0] witnesses needed to commit */
#define SYNSUS_REG_CFG_SRC_MAC_LO      0x048   /* bytes 2..5 of our MAC */
#define SYNSUS_REG_CFG_SRC_MAC_HI      0x04c   /* [15:0] bytes 0..1 */
/* (the widths: every instant in the round [14:0], so round_ns <= 32767;
 * the rounds a second [18:0], so round_ns >= 1908; the cycle counts [7:0]) */
#define SYNSUS_REG_CFG_ROUND_NS        0x050   /* [14:0] */
#define SYNSUS_REG_CFG_ROUNDS_PER_SEC  0x054   /* [18:0] 1e9 / round_ns, must divide */
#define SYNSUS_REG_CFG_TX_START_NS     0x058   /* [14:0] our control frame leaves here */
#define SYNSUS_REG_CFG_CTRL_DEADLINE_NS 0x05c  /* [14:0] peers' control frames in by; R is decided here in R+D (CFG_PIPE_DEPTH) */
#define SYNSUS_REG_CFG_PAY_CUTOFF_NS   0x060   /* [14:0] no fragment starts at or after */
#define SYNSUS_REG_CFG_PACE_PERIOD     0x064   /* [7:0] cycles from one fragment's start to the next (the rate cap) */
#define SYNSUS_REG_CFG_PAY_START_NS    0x068   /* [14:0] our fragments after the control frame start from: x + the skew gap */
#define SYNSUS_REG_CFG_FRAGS_PER_ROUND 0x06c   /* [7:0] <= the region's pages */
#define SYNSUS_REG_CFG_PROBE           0x070   /* bit 0: stamp the latency probe into every fragment */
#define SYNSUS_REG_CFG_PIPE_DEPTH      0x078   /* [1:0] D, the pipeline depth: R decided at R+D's deadline */
#define SYNSUS_REG_CFG_PAY_PRE_END_NS  0x07C   /* [14:0] fragments may also start in [16, this) before our control frame; 0 = off */
#define SYNSUS_REG_CFG_ROUND_OFFSET_LO 0x080   /* O: round_id = PHC ns / round_ns + O; 0 = the absolute mapping */
#define SYNSUS_REG_CFG_ROUND_OFFSET_HI 0x084   /* (kept per log by the control plane) */
#define SYNSUS_REG_CFG_PAY_GEOMETRY    0x074   /* [4:0] region shift, [12:8] payload ring depth log2; written
                                             * only while the core and payload delivery are off */

#define SYNSUS_NODE_ID(n)          ((n) & 0xff)
#define SYNSUS_NODE_COUNT(n)       (((n) >> 8) & 0xff)
#define SYNSUS_PAY_GEOM_REGION_SHIFT(g)   ((g) & 0x1f)
#define SYNSUS_PAY_GEOM_DEPTH_LOG2(g)     (((g) >> 8) & 0x1f)

/* consensus (rtl/synsus_core.v) */
#define SYNSUS_REG_CORE_CONTROL    0x100
#define SYNSUS_REG_CORE_STATUS     0x104
#define SYNSUS_REG_CFG_RUN_ID      0x108   /* the next configuration: ignored while an */
#define SYNSUS_REG_CFG_MEMBERSHIP  0x10c   /* activation is pending                    */
#define SYNSUS_REG_CFG_EFF_ROUND_LO 0x110
#define SYNSUS_REG_CFG_EFF_ROUND_HI 0x114
#define SYNSUS_REG_CUR_ROUND_LO    0x118
#define SYNSUS_REG_CUR_ROUND_HI    0x11c
#define SYNSUS_REG_CUR_RUN_ID      0x120
#define SYNSUS_REG_CUR_SOUND_SET   0x124
#define SYNSUS_REG_CUR_MEMBERSHIP  0x128
#define SYNSUS_REG_CORE_WATCHDOG   0x12c   /* [23:0] rounds without a kick before a running node leaves; 0 off */
#define SYNSUS_REG_CORE_KICK       0x130   /* W: any write restarts the watchdog */
#define SYNSUS_REG_HALT_REASON     0x140   /* 1 no agreed row, 6 time fault */
#define SYNSUS_REG_HALT_ROUND_LO   0x144
#define SYNSUS_REG_HALT_ROUND_HI   0x148
#define SYNSUS_REG_HALT_WITNESS    0x14c   /* who agreed with us in that evaluation */
#define SYNSUS_REG_HALT_MEMBERSHIP 0x150
#define SYNSUS_REG_HALT_SOUND_SET  0x154   /* [7:0] produced, [15:8] held before (compared under) */
#define SYNSUS_REG_HALT_SELF_ACK_LO 0x158  /* our ack vector at the halt in plain counts (0 outside HALT_SOUND_SET[15:8]; the wire has count + 1; about HALT_ROUND, or HALT_ROUND - D for a time fault), node k at [8k +: 8], k = 0..3 */
#define SYNSUS_REG_HALT_SELF_ACK_HI 0x15c  /* k = 4..7 */

#define SYNSUS_CORE_CTRL_ENABLE    (1u << 0)   /* a level */
#define SYNSUS_CORE_CTRL_ACTIVATE  (1u << 1)   /* one-shot */
#define SYNSUS_CORE_CTRL_REBOOT    (1u << 2)   /* one-shot */

#define SYNSUS_CORE_STATUS_HALTED          (1u << 0)
#define SYNSUS_CORE_STATUS_TIMING_ARMED    (1u << 1)
#define SYNSUS_CORE_STATUS_TIME_VALID      (1u << 2)
#define SYNSUS_CORE_STATUS_ACT_PENDING     (1u << 3)
#define SYNSUS_CORE_STATUS_EXCLUDES_SELF   (1u << 4)
#define SYNSUS_CORE_STATUS_RUNNING         (1u << 5)   /* in a run; drops at the boundary after enable clears */
#define SYNSUS_CORE_STATUS_WATCHDOG        (1u << 6)   /* the watchdog ended the last run */

/*
 * Proposal ring (rtl/synsus_proposal_dma_reader.v). The host owns a ring of
 * 2^RING_DEPTH_LOG2 entries of SYNSUS_PROPOSAL_ENTRY_BYTES each, programmed once
 * (base, depth, PROP_CONTROL.enable). To propose: write entries at the producer
 * index, then write the new producer index to PROP_PRODUCER - one posted MMIO
 * write, the doorbell. Indices are free-running u32 counts of entries; entry i
 * lives at base + ((i mod depth) << 10) (SYNSUS_PROPOSAL_ENTRY_BYTES).
 *
 * Flow control (LOCAL DELIVERY): an entry is the
 * host's until its round is decided, because the host delivers its own
 * committed entries from here (the NIC never writes them back). Every commit
 * record names its round's entries: SYNSUS_VERDICT_OFF_OWN_FIRST .. + frag_count[self]
 * - 1; everything below own_first + frag_count[self] is free once the round
 * has been handed to the application. PROP_CONSUMER (entries whole on the
 * NIC) and PROP_NEXT (the next entry to start on the wire) are diagnostics.
 *
 * AN ENTRY HAS THE SAME SHAPE AS A FRAME (rtl/synsus_packet.vh): bytes 0..63 are
 * left empty - synsus_tx_engine writes the frame header there - and the payload
 * piece, at most SYNSUS_PROPOSAL_PIECE_BYTES, starts at SYNSUS_PROPOSAL_PAYLOAD_OFF.
 * Cut the application's byte stream at 960, not 1024; one entry becomes one
 * fragment, one wire frame, one page at the peers.
 *
 * A failed read sets PROP_STATUS.error and PROP_CONSUMER stops on the failed entry;
 * PROP_CONTROL.clear_error re-reads it and everything after it (nothing to
 * re-post). PROP_CONTROL.flush drops every entry not yet on the wire (CONSUMER
 * jumps to PRODUCER). Both are carried out once no read is in flight: wait
 * for PROP_STATUS.pending to clear before posting again.
 */
#define SYNSUS_PROPOSAL_ENTRY_BYTES        1024    /* one slot, one frame, one page */
#define SYNSUS_PROPOSAL_PAYLOAD_OFF        64      /* the header row belongs to the FPGA */
#define SYNSUS_PROPOSAL_PIECE_BYTES        (SYNSUS_PROPOSAL_ENTRY_BYTES - SYNSUS_PROPOSAL_PAYLOAD_OFF)   /* 960 */

#define SYNSUS_REG_PROP_CONTROL    0x200
#define SYNSUS_REG_PROP_STATUS     0x204
#define SYNSUS_REG_PROP_ERROR_CODE 0x208   /* the failed read's status */
#define SYNSUS_REG_PROP_DEPTH_LOG2 0x20c   /* <= 16 */
#define SYNSUS_REG_PROP_BASE_LO    0x210
#define SYNSUS_REG_PROP_BASE_HI    0x214
#define SYNSUS_REG_PROP_PRODUCER   0x218   /* the doorbell */
#define SYNSUS_REG_PROP_CONSUMER   0x21c
#define SYNSUS_REG_PROP_FETCH      0x220   /* reads issued (debug) */
#define SYNSUS_REG_PROP_INFLIGHT   0x224
#define SYNSUS_REG_PROP_NEXT       0x228   /* the ring index of the next entry to start on the wire */

#define SYNSUS_PROP_CTRL_ENABLE            (1u << 0)   /* a level */
#define SYNSUS_PROP_CTRL_FLUSH             (1u << 1)   /* one-shot */
#define SYNSUS_PROP_CTRL_CLEAR_ERROR       (1u << 2)   /* one-shot */

#define SYNSUS_PROP_STATUS_ENABLED         (1u << 0)
#define SYNSUS_PROP_STATUS_IDLE            (1u << 1)   /* no read in flight */
#define SYNSUS_PROP_STATUS_ERROR           (1u << 2)
#define SYNSUS_PROP_STATUS_PENDING         (1u << 3)   /* flush / clear_error not yet done */

/*
 * Delivery to the host. Two rings in host memory, programmed by base address. A fragment is DMA'd
 * to its page as it arrives; a commit's 64-byte verdict record follows when the
 * round is decided, after every page of that round has landed; events (HALT /
 * LEAVE / JOIN) wait for no fence.
 */
#define SYNSUS_REG_DLV_CONTROL     0x300
#define SYNSUS_REG_DLV_STATUS      0x304   /* [7:0] fence units idle, [15:8] tag high water */
#define SYNSUS_REG_PAY_BASE_LO     0x308
#define SYNSUS_REG_PAY_BASE_HI     0x30c
#define SYNSUS_REG_VER_BASE_LO     0x310
#define SYNSUS_REG_VER_BASE_HI     0x314
#define SYNSUS_REG_SEQ_LO          0x318   /* the next verdict record's seq */
#define SYNSUS_REG_SEQ_HI          0x31c

#define SYNSUS_DLV_CTRL_PAYLOAD    (1u << 0)
#define SYNSUS_DLV_CTRL_VERDICT    (1u << 1)

/* counters: read-only, free-running, never cleared on read */
#define SYNSUS_REG_ROUND_COUNT_LO      0x400
#define SYNSUS_REG_ROUND_COUNT_HI      0x404
#define SYNSUS_REG_COMMIT_COUNT_LO     0x408
#define SYNSUS_REG_COMMIT_COUNT_HI     0x40c
#define SYNSUS_REG_HALT_COUNT          0x410
#define SYNSUS_REG_TIME_FAULT_COUNT    0x414

#define SYNSUS_REG_TX_CTRL_FRAMES      0x440
#define SYNSUS_REG_TX_PAY_FRAMES       0x444
#define SYNSUS_REG_TX_EMPTY            0x448
#define SYNSUS_REG_TX_OVERRUN          0x44c
#define SYNSUS_REG_TX_HOST_FRAMES      0x454

#define SYNSUS_REG_RX_FRAMES           0x480
#define SYNSUS_REG_RX_ACCEPT           0x484
#define SYNSUS_REG_RX_CTRL             0x488
#define SYNSUS_REG_RX_MALFORMED        0x48c
#define SYNSUS_REG_RX_CTRL_LATE        0x490
#define SYNSUS_REG_RX_WINDOW_DROP      0x494
#define SYNSUS_REG_RX_MEMBER_DROP      0x498
#define SYNSUS_REG_RX_SOUND_DROP       0x49c
#define SYNSUS_REG_RX_RUN_DROP         0x4a0
#define SYNSUS_REG_RX_ROUND_DROP       0x4a4
#define SYNSUS_REG_RX_HOST_FRAMES      0x4ac
#define SYNSUS_REG_RX_ACK_DISAGREE     0x4b0   /* a peer's ack differed from ours: not a witness */

#define SYNSUS_REG_PROP_READS          0x4c0
#define SYNSUS_REG_PROP_READ_ERRORS    0x4c4

#define SYNSUS_REG_STAGE_PUSH          0x500
#define SYNSUS_REG_STAGE_FULL          0x504
#define SYNSUS_REG_PAY_DESC            0x508
#define SYNSUS_REG_PAY_CPL             0x50c
#define SYNSUS_REG_PAY_STARVE          0x514
#define SYNSUS_REG_PRES_LATE           0x51c   /* a fragment for a round no longer counting (past the boundary into R+D, or x - ack_freeze into it): not counted */
#define SYNSUS_REG_VERDICT_OVERFLOW    0x530   /* verdicts dropped, the writer's queue full (records written: SEQ_LO) */

/*
 * Latency probes (rtl/synsus_probe.v), read-only. Every value is the ns field of
 * a ToD of the PHC. Control frames only; the per-peer block is 16 bytes per peer.
 *   Corundum tx = TX_MAC - TX_CTRL (read on the sender)
 *   fabric      = RX_MAC_k (here) - TX_MAC (on k), modulo the round length
 *   Corundum rx = RX_LADDER_k - RX_MAC_k
 */
#define SYNSUS_REG_TX_CTRL_TOD_LO      0x540   /* our last control frame left synsus_tx_engine */
#define SYNSUS_REG_TX_MAC_TOD_LO       0x548   /* the MAC finished sending our last control frame */
#define SYNSUS_REG_RX_PROBE_BASE       0x550   /* + 16 * k, k = 0..7 */
#define SYNSUS_REG_RX_MAC_TOD_LO(k)    (SYNSUS_REG_RX_PROBE_BASE + 16 * (k))       /* the MAC finished receiving k's last control frame */
#define SYNSUS_REG_RX_LADDER_TOD_LO(k) (SYNSUS_REG_RX_PROBE_BASE + 16 * (k) + 8)   /* it reached the ladder */

/*
 * The frame header (rtl/synsus_packet.vh), as every page carries it in its
 * first 64 bytes. Multi-byte fields are big-endian.
 */
#define SYNSUS_HDR_OFF_NODE_ID         14    /* u8: the sender */
#define SYNSUS_HDR_OFF_RUN_ID          16    /* u32 */
#define SYNSUS_HDR_OFF_ROUND_ID        20    /* u64 */
#define SYNSUS_HDR_OFF_LENGTH          28    /* u16: payload bytes; a fragment always carries a whole piece */
#define SYNSUS_HDR_OFF_KIND            30    /* u8: SYNSUS_HDR_KIND_* */
#define SYNSUS_HDR_OFF_FRAG_IDX        32    /* u16: which fragment of its round */
#define SYNSUS_HDR_KIND_CTRL           1
#define SYNSUS_HDR_KIND_PAYLOAD        2

/*
 * Where the pages are (rtl/synsus_verdict.vh):
 *   region(R, k) = payload_base + (((R mod 2^pay_depth_log2) * N + k) << region_shift)
 *   page(R, k, f) = region(R, k) + (f << 10)
 * region_shift and pay_depth_log2 are set at CONFIGURE (CFG_PAY_GEOMETRY) and
 * read back from it. Every page carries the frame header it arrived with
 * in its first 64 bytes.
 */
#define SYNSUS_PAGE_SHIFT              10
#define SYNSUS_PAGE_PAYLOAD_OFFSET     64

/*
 * The latency probe (rtl/synsus_packet.vh, THE LATENCY PROBE).
 * With CFG_PROBE set the dataplane writes PHC times into the first payload
 * beat of every fragment, at these offsets from the payload's start (page +
 * 64). Each stamp is 4 bytes big-endian: bit 31 set (written), bits 29..0 the
 * PHC's ns within its second; the reader recovers the second from its own
 * clock. Bytes 0..31 of that beat are the application's.
 *   ts_db      the doorbell that made the entry pending reached the NIC
 *   ts_issue   the entry's DMA read was issued
 *   ts_arrive  the proposal slot committed (its DMA read finished)
 *   ts_tx      synsus_tx_engine admitted the fragment
 *   ts_mac_rx  the receiver's MAC took it (written into the page)
 *   ts_rx      the receiver's rx engine took its header (written into the page)
 */
#define SYNSUS_PROBE_OFF_TS_DB         32
#define SYNSUS_PROBE_OFF_TS_ISSUE      36
#define SYNSUS_PROBE_OFF_TS_ARRIVE     40
#define SYNSUS_PROBE_OFF_TS_TX         44
#define SYNSUS_PROBE_OFF_TS_MAC_RX     48
#define SYNSUS_PROBE_OFF_TS_RX         52
#define SYNSUS_PROBE_TS_WRITTEN        0x80000000u
#define SYNSUS_PROBE_TS_NS_MASK        0x3fffffffu

/* The verdict record, 64 bytes, all multi-byte fields big-endian. */
#define SYNSUS_VERDICT_RECORD_BYTES    64
#define SYNSUS_VERDICT_OFF_ROUND_ID    0     /* u64 */
#define SYNSUS_VERDICT_OFF_SEQ         8     /* u64: ring index and freshness proof */
#define SYNSUS_VERDICT_OFF_RUN_ID      16    /* u32 */
#define SYNSUS_VERDICT_OFF_COMMIT_SET  20    /* u8 bitmap: the sound set left in force - who is still in */
#define SYNSUS_VERDICT_OFF_PRESENT_SET 21    /* u8 bitmap: a COMMIT every node of the cluster, a HALT the witnesses */
#define SYNSUS_VERDICT_OFF_NODE_COUNT  22    /* u8 */
#define SYNSUS_VERDICT_OFF_SELF_INDEX  23    /* u8 */
#define SYNSUS_VERDICT_OFF_FRAG_COUNTS 24    /* u16[8]: the committed prefix - read pages 0..n-1 of node k */
#define SYNSUS_VERDICT_OFF_OWN_FIRST   40    /* u32: our first proposal-ring entry of the round; its entries are
                                           * own_first .. + frag_count[self] - 1 (a JOIN: the next entry to go;
                                           * a HALT / LEAVE: own_first(U), see EVENT_SENT) */
#define SYNSUS_VERDICT_OFF_DECIDE_TS    44   /* the probe stamps, 4 bytes each as above: the core committed */
#define SYNSUS_VERDICT_OFF_LANDED_TS    48   /* the round's last payload page landed here */
#define SYNSUS_VERDICT_OFF_LAST_FRAG_TS 52   /* its latest peer fragment was counted (prop's margin) */
#define SYNSUS_VERDICT_OFF_LAST_CTRL_TS 56   /* its latest witness was taken (ctrl_prop's margin) */
#define SYNSUS_VERDICT_OFF_KIND        60    /* u8: SYNSUS_VERDICT_KIND_* (rtl/synsus_verdict.vh) */
#define SYNSUS_VERDICT_OFF_REASON      61    /* u8: halt reason / SYNSUS_LEAVE_* */
#define SYNSUS_VERDICT_OFF_USED_SET    62    /* u8: the sound set the decision compared under */
/* A HALT or LEAVE leaves rounds we sent in but never judged: U .. U+3, U = round (an
 * evaluation's halt), round - D (a time fault, a leave). Bytes 48..51 (where a commit has
 * its stamps) are how many entries each sent, from own_first on; 0 past the last. Their
 * outcome comes from the control plane (the outcome ring, synsus_uapi.h). */
#define SYNSUS_VERDICT_OFF_EVENT_SENT  48
#define SYNSUS_VERDICT_KIND_COMMIT     0
#define SYNSUS_VERDICT_KIND_HALT       1     /* round = the failed one; commit_set = set produced; present_set =
                                           * witnesses; frag_counts = our row; reason = HALT_REASON */
#define SYNSUS_VERDICT_KIND_LEAVE      2     /* round = the first silent round; reason = SYNSUS_LEAVE_* */
#define SYNSUS_VERDICT_KIND_JOIN       3     /* round = E; run_id = the new run; commit_set = membership */
#define SYNSUS_LEAVE_STOP              1     /* the enable was cleared */
#define SYNSUS_LEAVE_WATCHDOG          2     /* no kick for CORE_WATCHDOG rounds */
#define SYNSUS_LEAVE_EXCLUDED          3     /* an activation named a membership without us */
#define SYNSUS_VERDICT_MAX_NODES       8

#endif /* SYNSUS_REGS_H */
