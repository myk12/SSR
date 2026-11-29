`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_csr - every register the host can see, in one place.
 *
 * WHAT IT DOES
 *   Decodes the application's register bus once and holds every writable
 *   register. The modules behind it have no register bus of their own: a
 *   setting reaches them as a plain input port, and whatever the host may read
 *   comes back as a plain output port. So the whole software interface is the
 *   one case statement below, and kernel/synsus_regs.h is a copy of this table.
 *
 * THE MAP (offsets in the application's register space; one 4 KiB page)
 *
 *   0x000  identity and build geometry
 *     0x000 TYPE            RO 0x53535201, the Corundum rb type (value of the measured bitstream, kept; README)
 *     0x004 VERSION         RO 0x00000A00 (this map; 0x400 since rev104, docs/rev104.md;
 *                              0x500: the sound set in the control frame, the stop at a
 *                              round boundary, HALT_SELF_ACK - docs/count_ack.md 11;
 *                              0x600: 1 KiB pages, CFG_PIPE_DEPTH - docs/pipeline.md;
 *                              0x700: the control frame at any offset, CFG_PAY_PRE_END_NS -
 *                              docs/pipeline.md "The control-frame offset x";
 *                              0x800: CFG_ROUND_OFFSET - docs/run_timebase.md;
 *                              0x900: local delivery, the record's own_first and the
 *                              events' sent counts, PROP_NEXT - docs/local_delivery.md;
 *                              0xA00: the simplification, docs/simplify.md batch 3 -
 *                              the CFG widths, LIMITS2[31:24], the probes in ns only,
 *                              TX_CPL_* gone, the verdict ring aligned to its size;
 *                              and the sound set in the ack vector, byte 15 of the
 *                              control frame reserved - docs/count_ack.md 13: no
 *                              register moved, but 0x900 and 0xA00 nodes disagree
 *                              on the wire)
 *     0x008 NEXT_PTR        RO 0: no further register blocks
 *     0x00C SCRATCH         RW nothing reads it; a bus sanity check
 *     0x010 NODE            RO CFG_NODE as configured (the driver's identity read)
 *     0x014 ROUND_NS        RO CFG_ROUND_NS as configured
 *     0x018 GEOMETRY        RO [7:0] node count, [15:8] region shift, [23:16] payload ring
 *                              depth log2 - all three as configured - [31:24] verdict ring
 *                              depth log2 (a build constant)
 *     0x01C PAGE_BYTES      RO 1024: a proposal entry, a frame and a host page
 *     0x020 FAULT           RO sticky since reset, one bit per event that a
 *                              correct design never produces (see FAULT BITS)
 *     0x024 BUILD           RO what the control plane needs to derive the round
 *                              (below): [7:0] the tracker's settle, ns; [15:8] the
 *                              evaluation settle, cycles; [23:16] core clock, MHz;
 *                              [31:24] line rate, Gbit/s
 *     0x028 LIMITS          RO what the control plane must stay within: [15:0]
 *                              receive staging slots ((N-1) x fragments x the rounds
 *                              still arriving - D, +1 with x past the settle - must
 *                              fit), [23:16] proposal buffer slots, [31:24]
 *                              the most fragments a round may have (pages in the
 *                              largest region)
 *     0x02C LIMITS2         RO [7:0] the largest region shift, [15:8] the deepest
 *                              payload ring (log2 rounds) CFG_PAY_GEOMETRY may name,
 *                              [23:16] the deepest pipeline CFG_PIPE_DEPTH may name
 *                              (3; 1 until 0xA00 in a build without the pipeline),
 *                              [31:24] the most nodes CFG_NODE's count may name
 *                              (0xA00; 8 before, the format's)
 *
 *   0x040  the cluster and the round, written by the control plane (synsusd)
 *          before the first activation. The FPGA derives nothing: every
 *          instant below is final, computed by synsusd from synsus.cfg (round
 *          length, propagation delay, guard, node count, fragments per round)
 *          and this block's BUILD constants. Writable only while CORE_CONTROL
 *          .enable is 0 and the core is not running (CORE_STATUS.running: a
 *          cleared enable ends a run at the next round boundary): the core
 *          reads them every cycle once armed. They
 *          reset to the AU200 build's values for a bitstream of node 0 of 3
 *          at 4000 ns, so a bench that programs nothing runs those.
 *     0x040 CFG_NODE        RW [7:0] this node's id, [15:8] node count (<= LIMITS2[31:24])
 *     0x044 CFG_QUORUM      RW [3:0] witnesses needed to commit (synsusd: N/2+1)
 *     0x048 CFG_SRC_MAC_LO  RW our source MAC, bytes 2..5 (big-endian in the word)
 *     0x04C CFG_SRC_MAC_HI  RW [15:0] bytes 0..1
 *          CFG WIDTHS (0xA00): every round instant is [14:0] (< 32768 ns), the
 *          rounds a second [18:0], the two cycle counts [7:0]; the bits above
 *          read 0 and a write ignores them. So a round is 1908..32767 ns (synsusd's
 *          derive_round refuses others). Until 0x900 32 and 16 bits.
 *     0x050 CFG_ROUND_NS    RW [14:0] the round length
 *     0x054 CFG_ROUNDS_PER_SEC RW [18:0] 1e9 / CFG_ROUND_NS (synsusd guarantees it divides)
 *     0x058 CFG_TX_START_NS RW [14:0] our control frame leaves here: x, any offset in the round.
 *                              Round cur - D's counts freeze at x - settle (synsus_core's
 *                              o_ack_open), so its ack is final when the frame leaves
 *     0x05C CFG_CTRL_DEADLINE_NS RW [14:0] peers' control frames must arrive before this;
 *                              round R is decided here in round R+D (CFG_PIPE_DEPTH)
 *     0x060 CFG_PAY_CUTOFF_NS RW [14:0] no fragment may start at or after this
 *     0x064 CFG_PACE_PERIOD RW [7:0] cycles from one fragment's start to the next one's
 *                              (the rate cap; a gap after the last beat until rev104)
 *     0x068 CFG_PAY_GAP     RW [7:0] cycles between our control frame and our
 *                              first fragment (the skew gap)
 *     0x06C CFG_FRAGS_PER_ROUND RW [7:0] most fragments a node sends in a round;
 *                              at most 2^(region shift - 10), the pages a region holds
 *     0x070 CFG_PROBE       RW bit 0: stamp the latency probe into every fragment's
 *                              first payload beat (synsus_packet.vh, THE LATENCY PROBE).
 *                              0 at reset: an application's bytes are its own
 *     0x074 CFG_PAY_GEOMETRY RW [4:0] region shift (log2 bytes of one (round, node)
 *                              region, 10..LIMITS2[7:0]), [12:8] payload ring depth
 *                              (log2 rounds, 0..LIMITS2[15:8]). synsusd sizes both for
 *                              the round (docs/rev104.md 2). Writable only while the
 *                              core AND payload delivery are disabled: they move
 *                              every page's address.
 *     0x078 CFG_PIPE_DEPTH  RW [1:0] D, the pipeline depth (docs/pipeline.md): round R's
 *                              fragments may arrive until the boundary into R+D, its
 *                              ack goes out in R+D's control frame and R is decided at
 *                              R+D's control deadline. 1 (the reset value) is the round
 *                              without a pipeline. A write is clamped to
 *                              1..LIMITS2[23:16]; read it back.
 *     0x07C CFG_PAY_PRE_END_NS RW [14:0] a round's fragments may also start in [16, this) after
 *                              its boundary, BEFORE its control frame (x mid-round). 0
 *                              (the reset value): only after the control frame, as before
 *     0x080 CFG_ROUND_OFFSET_LO RW \ O, added to every round id: round_id = PHC ns /
 *     0x084 CFG_ROUND_OFFSET_HI RW /  CFG_ROUND_NS + O. 0 (the reset value) is the absolute
 *                              mapping. synsusd keeps it per log and changes it only with
 *                              the round length, so the count continues (+1) across the
 *                              change instead of jumping (docs/run_timebase.md 6)
 *
 *   0x100  consensus (synsus_core)
 *     0x100 CORE_CONTROL    RW bit 0 enable (a level); W bit 1 activate, bit 2 reboot (one-shot).
 *                              Clearing enable while running ends the run at the next
 *                              round boundary (a clean leave); reboot stops at once.
 *     0x104 CORE_STATUS     RO bit 0 halted, 1 timing armed, 2 PTP time valid,
 *                              3 activation pending, 4 last activation named a
 *                              membership without this node, 5 running (in a run,
 *                              on the wire; drops at the boundary after enable clears),
 *                              6 the watchdog ended the last run (until a reboot or an
 *                              activation)
 *     0x108 CFG_RUN_ID      RW  \
 *     0x10C CFG_MEMBERSHIP  RW   | the next configuration; ignored while an
 *     0x110 CFG_EFF_ROUND_LO RW  | activation is pending, so a 64-bit round
 *     0x114 CFG_EFF_ROUND_HI RW /  written as two halves is never seen torn
 *     0x118 CUR_ROUND_LO    RO the round in progress
 *     0x11C CUR_ROUND_HI    RO
 *     0x120 CUR_RUN_ID      RO
 *     0x124 CUR_SOUND_SET   RO
 *     0x128 CUR_MEMBERSHIP  RO the membership the last activation installed
 *     0x12C CORE_WATCHDOG   RW [23:0] rounds without a kick after which a running
 *                              node leaves at the next boundary (0 = off, the reset
 *                              value). Writable any time.
 *     0x130 CORE_KICK       W  any write restarts the watchdog
 *     0x140 HALT_REASON     RO 0 none, 1 no agreed row (no quorum of witnesses),
 *                              6 time fault; 2..5 are retired (never reported: 3 no
 *                              sound set, 4 self excluded, 5 sound set grew could not
 *                              happen once 1 had not, synsus_core; gone in 0xA00)
 *     0x144 HALT_ROUND_LO   RO the round whose evaluation failed
 *     0x148 HALT_ROUND_HI   RO
 *     0x14C HALT_WITNESS    RO who agreed with us in that evaluation, ourselves included
 *     0x150 HALT_MEMBERSHIP RO
 *     0x154 HALT_SOUND_SET  RO [7:0] the set it produced, [15:8] the set before it
 *                              (the one the evaluation compared under)
 *     0x158 HALT_SELF_ACK_LO RO our ack vector at the halt, nodes 0..3 (node k at
 *                              [8k +: 8]): about HALT_ROUND for reasons 1-5, about
 *                              HALT_ROUND - D for a time fault. Plain counts,
 *                              0 for every node outside [15:8] above (the wire
 *                              carries count + 1 / 0, count_ack.md 13).
 *                              With [15:8], the row the control plane's recovery reads
 *     0x15C HALT_SELF_ACK_HI RO nodes 4..7
 *
 *   0x200  the proposal ring (synsus_proposal_dma_reader)
 *     0x200 PROP_CONTROL    RW bit 0 enable (a level); W bit 1 flush, bit 2 clear error (one-shot)
 *     0x204 PROP_STATUS     RO bit 0 enabled, 1 idle (no read in flight), 2 error,
 *                              3 a flush / clear is pending
 *     0x208 PROP_ERROR_CODE RO the failed read's status
 *     0x20C PROP_DEPTH_LOG2 RW <= 16 (larger writes are clamped)
 *     0x210 PROP_BASE_LO    RW
 *     0x214 PROP_BASE_HI    RW
 *     0x218 PROP_PRODUCER   RW the doorbell: entries the host has posted
 *     0x21C PROP_CONSUMER   RO entries whole on the NIC
 *     0x220 PROP_FETCH      RO reads issued
 *     0x224 PROP_INFLIGHT   RO
 *     0x228 PROP_NEXT       RO the ring index of the next entry to start on the wire
 *                              (synsus_own_log): entries below it have been sent
 *
 *   0x300  delivery to the host (payload stage, writers, presence, verdict)
 *     0x300 DLV_CONTROL     RW bit 0 payload DMA, bit 1 verdict DMA
 *     0x304 DLV_STATUS      RO [7:0] fence units idle, [15:8] tag high water
 *     0x308 PAY_BASE_LO     RW
 *     0x30C PAY_BASE_HI     RW
 *     0x310 VER_BASE_LO     RW
 *     0x314 VER_BASE_HI     RW
 *     0x318 SEQ_LO          RO the next verdict record's seq
 *     0x31C SEQ_HI          RO
 *
 *   0x400  counters, all RO, in pipeline order
 *     0x400 ROUND_COUNT_LO   0x404 ROUND_COUNT_HI   0x408 COMMIT_COUNT_LO
 *     0x40C COMMIT_COUNT_HI  0x410 HALT_COUNT       0x414 TIME_FAULT_COUNT
 *     0x440 TX_CTRL_FRAMES   0x444 TX_PAY_FRAMES    0x448 TX_EMPTY
 *     0x44C TX_OVERRUN       0x450 TX_MISSED        0x454 TX_HOST_FRAMES
 *     (0x458..0x464 TX_CPL_COUNT, TX_CPL_TS_0..2 until 0x900; gone in 0xA00, synsus_tx_mux)
 *     0x480 RX_FRAMES        0x484 RX_ACCEPT        0x488 RX_CTRL
 *     0x48C RX_MALFORMED     0x490 RX_CTRL_LATE     0x494 RX_WINDOW_DROP
 *     0x498 RX_MEMBER_DROP   0x49C RX_SOUND_DROP    0x4A0 RX_RUN_DROP
 *     0x4A4 RX_ROUND_DROP    0x4A8 RX_STALL         0x4AC RX_HOST_FRAMES
 *     0x4B0 RX_ACK_DISAGREE  a peer's ack vector differed from ours: it was
 *                            not a witness that round (a protocol event, not a fault)
 *     0x4C0 PROP_READS       0x4C4 PROP_READ_ERRORS
 *     0x500 STAGE_PUSH       0x504 STAGE_FULL       0x508 PAY_DESC
 *     0x50C PAY_CPL          0x510 PAY_ERR          0x514 PAY_STARVE
 *                            0x51C PRES_LATE        0x520 PRES_ERR
 *     0x524 PRES_ERR_MISS    0x528 VERDICT_RECORDS  0x52C VERDICT_ERR
 *     0x530 VERDICT_OVERFLOW 0x534 VERDICT_STALE
 *     PAY_ERR, PRES_ERR, PRES_ERR_MISS and VERDICT_ERR read 0 since rev111:
 *     Corundum's write engine never reports an error (docs/simplify.md, batch 2).
 *
 *   0x540  latency probes (synsus_probe), all RO. Every value is the ns field of a
 *          ToD of the PHC (0..1e9-1), comparable across cards modulo the round.
 *          Control frames only. (Until 0xA00 also the seconds, [15:0], in a
 *          HI word at +4 each; those addresses are gone.)
 *     0x540 TX_CTRL_TOD_LO   our last control frame left synsus_tx_engine
 *     0x548 TX_MAC_TOD_LO    the MAC finished sending our last Synsus frame
 *     0x550 + 16k  RX_MAC_TOD_LO_k     the MAC finished receiving peer k's last
 *                                      accepted control frame
 *     0x558 + 16k  RX_LADDER_TOD_LO_k  it reached synsus_rx_engine's ladder (k = 0..7)
 *
 * FAULT BITS
 *   Each bit is "this event has happened at least once since reset". None of
 *   them can happen in a correct design; a set bit is a bug to find. The
 *   module named keeps one sticky flag (until rev110p a count). Bits 1, 2 and
 *   6 read 0 since rev111: a fragment is a page, and Corundum returns only our
 *   tags (docs/simplify.md).
 *     0 RX_FOREIGN          synsus_rx_engine got a frame that is not 0x88B5 (synsus_rx_demux let it through)
 *     1 TX_LEN_MISMATCH     synsus_tx_engine: the buffer's length and its last beat disagreed
 *     2 TX_OVERSIZE         synsus_tx_engine: a slot longer than a fragment
 *     3 STAGE_OVERSIZE      synsus_fragment_stage: a tag longer than a page
 *     4 STAGE_OVERLAP       synsus_fragment_stage: a start of frame while one was open
 *     5 STAGE_LEN_MISMATCH  synsus_fragment_stage: the beats disagreed with the tag
 *     6 PAY_STRAY           synsus_dma_tag_pool: a completion for no live tag
 *     7 (reserved, 0)
 *
 * THE BUS
 *   Corundum's reg_* interface. Every access is answered one cycle after it is
 *   presented; an address this table does not name is not acknowledged (the
 *   bus then times out), so a stray address is loud rather than silently zero.
 *   Nothing here waits, so *_wait are tied low.
 */

module synsus_csr #
(
    parameter integer REG_ADDR_WIDTH       = 24,
    parameter integer REG_DATA_WIDTH       = 32,
    parameter integer REG_STRB_WIDTH       = REG_DATA_WIDTH / 8,

    // Reset values of the 0x040 block: the AU200 build, node 0 of 3.
    parameter integer P_NODE_ID            = 0,
    parameter integer P_NODE_COUNT         = 3,
    parameter integer P_QUORUM             = 2,
    parameter [47:0]  P_SRC_MAC            = 48'h02_00_00_00_00_00,
    parameter integer P_ROUND_NS           = 4000,
    parameter integer P_ROUNDS_PER_SEC     = 250_000,
    parameter integer P_TX_START_NS        = 332,
    parameter integer P_CTRL_DEADLINE_NS   = 646,
    parameter integer P_PAY_CUTOFF_NS      = 3341,
    parameter integer P_PACE_PERIOD_CYCLES = 85,
    parameter integer P_PAY_GAP_CYCLES     = 32,
    parameter integer P_FRAGS_PER_ROUND    = 5,
    // The BUILD register: constants of this bitstream that synsusd's derivation needs.
    parameter integer P_SETTLE_NS          = 32,
    parameter integer P_EVAL_SETTLE_CYCLES = 8,
    parameter integer P_CLK_MHZ            = 250,
    parameter integer P_LINE_RATE_GBPS     = 100,
    // The LIMITS register.
    parameter integer P_PAY_SLOT_COUNT     = 256,
    parameter integer P_PROP_SLOT_COUNT    = 32,
    parameter integer P_PAGE_SHIFT         = 10,
    parameter integer P_REGION_SHIFT_MAX   = 17,
    parameter integer P_HOST_DEPTH_LOG2_MAX = 12,
    parameter integer P_VERDICT_DEPTH_LOG2 = 12,
    // CFG_PAY_GEOMETRY's reset value
    parameter integer P_REGION_SHIFT       = 16,
    parameter integer P_HOST_DEPTH_LOG2    = 6,
    parameter integer P_PAGE_BYTES         = 1024,
    // The most nodes this bitstream serves (LIMITS2[31:24]).
    parameter integer P_NODE_MAX           = 8
)
(
    input  wire                         clk,
    input  wire                         rst,

    input  wire [REG_ADDR_WIDTH-1:0]    reg_wr_addr,
    input  wire [REG_DATA_WIDTH-1:0]    reg_wr_data,
    input  wire [REG_STRB_WIDTH-1:0]    reg_wr_strb,
    input  wire                         reg_wr_en,
    output wire                         reg_wr_wait,
    output reg                          reg_wr_ack = 1'b0,
    input  wire [REG_ADDR_WIDTH-1:0]    reg_rd_addr,
    input  wire                         reg_rd_en,
    output reg  [REG_DATA_WIDTH-1:0]    reg_rd_data = {REG_DATA_WIDTH{1'b0}},
    output wire                         reg_rd_wait,
    output reg                          reg_rd_ack = 1'b0,

    input  wire [7:0]                   i_fault,

    // ---- the cluster and the round (0x040), to every module ---------------
    output reg  [7:0]                   o_cfg_node_id = P_NODE_ID,
    output reg  [7:0]                   o_cfg_node_count = P_NODE_COUNT,
    output reg  [3:0]                   o_cfg_quorum = P_QUORUM,
    output reg  [47:0]                  o_cfg_src_mac = P_SRC_MAC,
    output reg  [31:0]                  o_cfg_round_ns = P_ROUND_NS,
    output reg  [31:0]                  o_cfg_rounds_per_sec = P_ROUNDS_PER_SEC,
    output reg  [31:0]                  o_cfg_tx_start_ns = P_TX_START_NS,
    output reg  [31:0]                  o_cfg_ctrl_deadline_ns = P_CTRL_DEADLINE_NS,
    output reg  [31:0]                  o_cfg_pay_cutoff_ns = P_PAY_CUTOFF_NS,
    output reg  [15:0]                  o_cfg_pace_period = P_PACE_PERIOD_CYCLES,
    output reg  [4:0]                   o_cfg_region_shift = P_REGION_SHIFT,
    output reg  [4:0]                   o_cfg_pay_depth_log2 = P_HOST_DEPTH_LOG2,
    output reg  [15:0]                  o_cfg_pay_gap = P_PAY_GAP_CYCLES,
    output reg  [7:0]                   o_cfg_frags_per_round = P_FRAGS_PER_ROUND,
    output reg                          o_cfg_probe = 1'b0,
    output reg  [1:0]                   o_cfg_pipe_depth = 2'd1,
    output reg  [31:0]                  o_cfg_pay_pre_end_ns = 32'd0,
    output reg  [63:0]                  o_cfg_round_offset = 64'd0,

    // ---- synsus_core ------------------------------------------------------
    output reg                          o_core_enable = 1'b0,
    output reg                          o_core_reboot = 1'b0,          // one cycle
    output reg                          o_activate_pending = 1'b0,
    input  wire                         i_activate_taken,              // the core consumed it
    output reg  [31:0]                  o_cfg_run_id = 32'd0,
    output reg  [7:0]                   o_cfg_membership = 8'd0,
    output reg  [63:0]                  o_cfg_effective_round = 64'd0,
    output reg  [23:0]                  o_cfg_watchdog_rounds = 24'd0,
    output reg                          o_watchdog_kick = 1'b0,        // one cycle
    input  wire                         i_watchdog_fired,

    input  wire                         i_halt,
    input  wire                         i_timing_armed,
    input  wire                         i_ptp_time_valid,
    input  wire                         i_config_excludes_self,
    input  wire [63:0]                  i_round_id,
    input  wire [31:0]                  i_cur_run_id,
    input  wire [7:0]                   i_cur_sound_set,
    input  wire [7:0]                   i_cur_membership,
    input  wire [3:0]                   i_halt_reason,
    input  wire [63:0]                  i_halt_round_id,
    input  wire [7:0]                   i_halt_witness,
    input  wire [7:0]                   i_halt_membership,
    input  wire [7:0]                   i_halt_sound_set,
    input  wire [7:0]                   i_halt_prev_sound_set,
    input  wire [63:0]                  i_halt_self_ack,
    input  wire                         i_core_running,
    input  wire [63:0]                  i_round_count,
    input  wire [63:0]                  i_commit_count,
    input  wire [31:0]                  i_halt_count,
    input  wire [31:0]                  i_time_fault_count,

    // ---- synsus_proposal_dma_reader ---------------------------------------
    output reg                          o_prop_enable = 1'b0,
    output reg                          o_prop_flush = 1'b0,           // one cycle
    output reg                          o_prop_clear_error = 1'b0,     // one cycle
    output reg  [4:0]                   o_prop_depth_log2 = 5'd0,
    output reg  [63:0]                  o_prop_base = 64'd0,
    output reg  [31:0]                  o_prop_producer = 32'd0,

    input  wire                         i_prop_idle,
    input  wire                         i_prop_error,
    input  wire                         i_prop_pending,
    input  wire [3:0]                   i_prop_error_code,
    input  wire [31:0]                  i_prop_consumer,
    input  wire [31:0]                  i_prop_fetch,
    input  wire [31:0]                  i_prop_inflight,
    input  wire [31:0]                  i_prop_next,
    input  wire [31:0]                  i_prop_reads,
    input  wire [31:0]                  i_prop_read_errors,

    // ---- delivery ------------------------------------------------------
    output reg                          o_pay_enable = 1'b0,
    output reg                          o_ver_enable = 1'b0,
    output reg  [63:0]                  o_payload_base = 64'd0,
    output reg  [63:0]                  o_verdict_base = 64'd0,

    input  wire [7:0]                   i_unit_idle,
    input  wire [7:0]                   i_tag_high_water,
    input  wire [63:0]                  i_verdict_seq,

    // ---- counters ------------------------------------------------------
    input  wire [31:0]                  i_tx_ctrl_frames,
    input  wire [31:0]                  i_tx_pay_frames,
    input  wire [31:0]                  i_tx_empty,
    input  wire [31:0]                  i_tx_overrun,
    input  wire [31:0]                  i_tx_missed,
    input  wire [31:0]                  i_tx_host_frames,

    input  wire [31:0]                  i_rx_frames,
    input  wire [31:0]                  i_rx_accept,
    input  wire [31:0]                  i_rx_ctrl,
    input  wire [31:0]                  i_rx_malformed,
    input  wire [31:0]                  i_rx_ctrl_late,
    input  wire [31:0]                  i_rx_window_drop,
    input  wire [31:0]                  i_rx_member_drop,
    input  wire [31:0]                  i_rx_sound_drop,
    input  wire [31:0]                  i_rx_run_drop,
    input  wire [31:0]                  i_rx_round_drop,
    input  wire [31:0]                  i_rx_stall,
    input  wire [31:0]                  i_rx_host_frames,
    input  wire [31:0]                  i_rx_ack_disagree,

    input  wire [31:0]                  i_stage_push,
    input  wire [31:0]                  i_stage_full,
    input  wire [31:0]                  i_pay_desc,
    input  wire [31:0]                  i_pay_cpl,
    input  wire [31:0]                  i_pay_err,
    input  wire [31:0]                  i_pay_starve,
    input  wire [31:0]                  i_pres_late,
    input  wire [31:0]                  i_pres_err,
    input  wire [31:0]                  i_pres_err_miss,
    input  wire [31:0]                  i_verdict_records,
    input  wire [31:0]                  i_verdict_err,
    input  wire [31:0]                  i_verdict_overflow,
    input  wire [31:0]                  i_verdict_stale,

    // ---- latency probes (synsus_probe) --------------------------------------
    input  wire [31:0]                  i_tx_ctrl_ns,
    input  wire [31:0]                  i_tx_mac_ns,
    input  wire [8*32-1:0]              i_rx_mac_ns,
    input  wire [8*32-1:0]              i_rx_ladder_ns
);

localparam [31:0] RB_TYPE    = 32'h53535201;
localparam integer MAX_FRAGS  = 1 << (P_REGION_SHIFT_MAX - P_PAGE_SHIFT);
// The deepest pipeline (LIMITS2[23:16]): the tracker holds four rounds, so R's
// counts stay readable until R+D's decision only for D <= 3
// (synsus_presence_tracker, docs/pipeline.md). Always built since rev111 (until
// then 1 without the build option PIPE=1).
localparam integer PIPE_MAX   = 3;
localparam [31:0] RB_VERSION = 32'h00000A00;   // 0xA00: the simplification (docs/simplify.md batch 3)
                                                // (0x900: local delivery, docs/local_delivery.md)
                                                // (0x700: the control frame at any offset, CFG_PAY_PRE_END_NS, rev107)
                                                // (0x600: 1 KiB pages, CFG_PIPE_DEPTH, rev106)
                                                // (0x500: sound set in the control frame, boundary stop)
                                                // (0x400: 2 KiB pages, run-time ring geometry, rev104)

initial begin
    if (REG_DATA_WIDTH != 32 || REG_STRB_WIDTH != 4 || REG_ADDR_WIDTH < 12) begin
        $error("synsus_csr: the register bus must be 32 bits wide with at least 12 address bits (instance %m)");
        $finish;
    end
    if (P_ROUND_NS >= 32768 || P_ROUNDS_PER_SEC >= (1 << 19) || P_TX_START_NS >= 32768 || P_CTRL_DEADLINE_NS >= 32768 ||
        P_PAY_CUTOFF_NS >= 32768 || P_PACE_PERIOD_CYCLES >= 256 || P_PAY_GAP_CYCLES >= 256) begin
        $error("synsus_csr: a reset value of the 0x040 block is past its width (CFG WIDTHS) (instance %m)");
        $finish;
    end
end

assign reg_wr_wait = 1'b0;
assign reg_rd_wait = 1'b0;

// The page is the whole map: an address outside it is not ours.
wire                wr_here = (reg_wr_addr >> 12) == 0;
wire                rd_here = (reg_rd_addr >> 12) == 0;
wire [11:0]         wr_off  = {reg_wr_addr[11:2], 2'b00};
wire [11:0]         rd_off  = {reg_rd_addr[11:2], 2'b00};

// The 0x040 block may move only while the core is disabled AND out of its run:
// a cleared enable ends a run at the next round boundary (synsus_core, THE STOP),
// and until then the core still reads these every cycle.
wire                cfg_open = !o_core_enable && !i_core_running;
// The per-peer probe block, 0x550 + 16k: k is (addr - 0x550) >> 4. The first
// bitstream with the probes (rev 101, 2026-09-28) indexed by addr[6:4], which
// put peer k's registers at the address whose bits [6:4] equal k (peer 1 at
// 0x590, peer 2 at 0x5A0) and made 0x550.. read as peers 5, 6, 7: zero.
wire [2:0]          probe_k = rd_off[6:4] - 3'd5;
wire [31:0]         d       = reg_wr_data;

reg  [31:0] scratch_reg = 32'd0;
reg  [7:0]  fault_reg   = 8'd0;

always @(posedge clk) begin
    reg_wr_ack         <= 1'b0;
    reg_rd_ack         <= 1'b0;
    o_core_reboot      <= 1'b0;
    o_watchdog_kick    <= 1'b0;
    o_prop_flush       <= 1'b0;
    o_prop_clear_error <= 1'b0;

    fault_reg <= fault_reg | i_fault;

    // The core has taken the activation. Before the write decode, so that a
    // CONTROL write on the same cycle - a newer request - wins.
    if (i_activate_taken) o_activate_pending <= 1'b0;

    // ------------------------------------------------------------ write
    if (reg_wr_en && !reg_wr_ack && wr_here) begin
        reg_wr_ack <= 1'b1;
        case (wr_off)
            12'h00C: scratch_reg <= d;

            12'h100: begin
                o_core_enable <= d[0];
                if (d[1]) o_activate_pending <= 1'b1;
                if (d[2]) begin
                    o_core_reboot      <= 1'b1;
                    o_activate_pending <= 1'b0;
                end
            end
            // The cluster and the round: only while the core is disabled and
            // has left its run (cfg_open).
            12'h040: if (cfg_open) {o_cfg_node_count, o_cfg_node_id} <= d[15:0];
            12'h044: if (cfg_open) o_cfg_quorum          <= d[3:0];
            12'h048: if (cfg_open) o_cfg_src_mac[31:0]   <= d;
            12'h04C: if (cfg_open) o_cfg_src_mac[47:32]  <= d[15:0];
            // Each as wide as its range (CFG WIDTHS above): the bits above
            // are written 0, so they are constants and synthesis keeps no
            // flip-flop for them.
            12'h050: if (cfg_open) o_cfg_round_ns        <= {17'd0, d[14:0]};
            12'h054: if (cfg_open) o_cfg_rounds_per_sec  <= {13'd0, d[18:0]};
            12'h058: if (cfg_open) o_cfg_tx_start_ns     <= {17'd0, d[14:0]};
            12'h05C: if (cfg_open) o_cfg_ctrl_deadline_ns <= {17'd0, d[14:0]};
            12'h060: if (cfg_open) o_cfg_pay_cutoff_ns   <= {17'd0, d[14:0]};
            12'h064: if (cfg_open) o_cfg_pace_period     <= {8'd0, d[7:0]};
            12'h068: if (cfg_open) o_cfg_pay_gap         <= {8'd0, d[7:0]};
            12'h06C: if (cfg_open) o_cfg_frags_per_round <= d[7:0];
            12'h070: if (cfg_open) o_cfg_probe           <= d[0];
            12'h078: if (cfg_open) o_cfg_pipe_depth      <= (d[1:0] == 2'd0) ? 2'd1
                                                        : (d[1:0] > PIPE_MAX[1:0]) ? PIPE_MAX[1:0] : d[1:0];
            12'h07C: if (cfg_open) o_cfg_pay_pre_end_ns  <= {17'd0, d[14:0]};
            12'h080: if (cfg_open) o_cfg_round_offset[31:0]  <= d;
            12'h084: if (cfg_open) o_cfg_round_offset[63:32] <= d;
            12'h074: if (cfg_open && !o_pay_enable) begin
                o_cfg_region_shift   <= d[4:0];
                o_cfg_pay_depth_log2 <= d[12:8];
            end

            // The watchdog: any time. A configuration (0x108..0x114) may be
            // rewritten until it is armed, never after.
            12'h12C: o_cfg_watchdog_rounds <= d[23:0];
            12'h130: o_watchdog_kick       <= 1'b1;
            12'h108: if (!o_activate_pending) o_cfg_run_id                 <= d;
            12'h10C: if (!o_activate_pending) o_cfg_membership             <= d[7:0];
            12'h110: if (!o_activate_pending) o_cfg_effective_round[31:0]  <= d;
            12'h114: if (!o_activate_pending) o_cfg_effective_round[63:32] <= d;

            12'h200: begin
                o_prop_enable      <= d[0];
                o_prop_flush       <= d[1];
                o_prop_clear_error <= d[2];
            end
            12'h20C: o_prop_depth_log2  <= (d > 32'd16) ? 5'd16 : d[4:0];
            12'h210: o_prop_base[31:0]  <= d;
            12'h214: o_prop_base[63:32] <= d;
            12'h218: o_prop_producer    <= d;

            12'h300: begin
                o_pay_enable <= d[0];
                o_ver_enable <= d[1];
            end
            12'h308: o_payload_base[31:0]  <= d;
            12'h30C: o_payload_base[63:32] <= d;
            12'h310: o_verdict_base[31:0]  <= d;
            12'h314: o_verdict_base[63:32] <= d;

            // read-only registers take the write and ignore it
            12'h000, 12'h004, 12'h008, 12'h010, 12'h014, 12'h018, 12'h01C, 12'h020, 12'h024, 12'h028, 12'h02C,
            12'h104, 12'h118, 12'h11C, 12'h120, 12'h124, 12'h128,
            12'h204, 12'h208, 12'h21C, 12'h220, 12'h224, 12'h228,
            12'h304, 12'h318, 12'h31C: ;

            default: reg_wr_ack <= 1'b0;
        endcase
    end

    // ------------------------------------------------------------ read
    if (reg_rd_en && !reg_rd_ack && rd_here) begin
        reg_rd_ack <= 1'b1;
        case (rd_off)
            12'h000: reg_rd_data <= RB_TYPE;
            12'h004: reg_rd_data <= RB_VERSION;
            12'h008: reg_rd_data <= 32'd0;
            12'h00C: reg_rd_data <= scratch_reg;
            12'h010: reg_rd_data <= {16'd0, o_cfg_node_count, o_cfg_node_id};
            12'h014: reg_rd_data <= o_cfg_round_ns;
            12'h018: reg_rd_data <= {P_VERDICT_DEPTH_LOG2[7:0], 3'd0, o_cfg_pay_depth_log2,
                                     3'd0, o_cfg_region_shift, o_cfg_node_count};
            12'h01C: reg_rd_data <= P_PAGE_BYTES;
            12'h020: reg_rd_data <= {24'd0, fault_reg};
            12'h024: reg_rd_data <= {P_LINE_RATE_GBPS[7:0], P_CLK_MHZ[7:0],
                                     P_EVAL_SETTLE_CYCLES[7:0], P_SETTLE_NS[7:0]};
            12'h028: reg_rd_data <= {MAX_FRAGS[7:0], P_PROP_SLOT_COUNT[7:0], P_PAY_SLOT_COUNT[15:0]};
            12'h02C: reg_rd_data <= {P_NODE_MAX[7:0], PIPE_MAX[7:0], P_HOST_DEPTH_LOG2_MAX[7:0], P_REGION_SHIFT_MAX[7:0]};

            12'h040: reg_rd_data <= {16'd0, o_cfg_node_count, o_cfg_node_id};
            12'h044: reg_rd_data <= {28'd0, o_cfg_quorum};
            12'h048: reg_rd_data <= o_cfg_src_mac[31:0];
            12'h04C: reg_rd_data <= {16'd0, o_cfg_src_mac[47:32]};
            12'h050: reg_rd_data <= o_cfg_round_ns;
            12'h054: reg_rd_data <= o_cfg_rounds_per_sec;
            12'h058: reg_rd_data <= o_cfg_tx_start_ns;
            12'h05C: reg_rd_data <= o_cfg_ctrl_deadline_ns;
            12'h060: reg_rd_data <= o_cfg_pay_cutoff_ns;
            12'h064: reg_rd_data <= {16'd0, o_cfg_pace_period};
            12'h068: reg_rd_data <= {16'd0, o_cfg_pay_gap};
            12'h06C: reg_rd_data <= {24'd0, o_cfg_frags_per_round};
            12'h070: reg_rd_data <= {31'd0, o_cfg_probe};
            12'h078: reg_rd_data <= {30'd0, o_cfg_pipe_depth};
            12'h07C: reg_rd_data <= o_cfg_pay_pre_end_ns;
            12'h080: reg_rd_data <= o_cfg_round_offset[31:0];
            12'h084: reg_rd_data <= o_cfg_round_offset[63:32];
            12'h074: reg_rd_data <= {19'd0, o_cfg_pay_depth_log2, 3'd0, o_cfg_region_shift};

            12'h100: reg_rd_data <= {31'd0, o_core_enable};
            12'h104: reg_rd_data <= {25'd0, i_watchdog_fired, i_core_running, i_config_excludes_self, o_activate_pending,
                                     i_ptp_time_valid, i_timing_armed, i_halt};
            12'h108: reg_rd_data <= o_cfg_run_id;
            12'h10C: reg_rd_data <= {24'd0, o_cfg_membership};
            12'h110: reg_rd_data <= o_cfg_effective_round[31:0];
            12'h114: reg_rd_data <= o_cfg_effective_round[63:32];
            12'h118: reg_rd_data <= i_round_id[31:0];
            12'h11C: reg_rd_data <= i_round_id[63:32];
            12'h120: reg_rd_data <= i_cur_run_id;
            12'h124: reg_rd_data <= {24'd0, i_cur_sound_set};
            12'h128: reg_rd_data <= {24'd0, i_cur_membership};
            12'h12C: reg_rd_data <= {8'd0, o_cfg_watchdog_rounds};
            12'h140: reg_rd_data <= {28'd0, i_halt_reason};
            12'h144: reg_rd_data <= i_halt_round_id[31:0];
            12'h148: reg_rd_data <= i_halt_round_id[63:32];
            12'h14C: reg_rd_data <= {24'd0, i_halt_witness};
            12'h150: reg_rd_data <= {24'd0, i_halt_membership};
            12'h154: reg_rd_data <= {16'd0, i_halt_prev_sound_set, i_halt_sound_set};
            12'h158: reg_rd_data <= i_halt_self_ack[31:0];
            12'h15C: reg_rd_data <= i_halt_self_ack[63:32];

            12'h200: reg_rd_data <= {31'd0, o_prop_enable};
            12'h204: reg_rd_data <= {28'd0, i_prop_pending, i_prop_error, i_prop_idle, o_prop_enable};
            12'h208: reg_rd_data <= {28'd0, i_prop_error_code};
            12'h20C: reg_rd_data <= {27'd0, o_prop_depth_log2};
            12'h210: reg_rd_data <= o_prop_base[31:0];
            12'h214: reg_rd_data <= o_prop_base[63:32];
            12'h218: reg_rd_data <= o_prop_producer;
            12'h21C: reg_rd_data <= i_prop_consumer;
            12'h220: reg_rd_data <= i_prop_fetch;
            12'h224: reg_rd_data <= i_prop_inflight;
            12'h228: reg_rd_data <= i_prop_next;

            12'h300: reg_rd_data <= {30'd0, o_ver_enable, o_pay_enable};
            12'h304: reg_rd_data <= {16'd0, i_tag_high_water, i_unit_idle};
            12'h308: reg_rd_data <= o_payload_base[31:0];
            12'h30C: reg_rd_data <= o_payload_base[63:32];
            12'h310: reg_rd_data <= o_verdict_base[31:0];
            12'h314: reg_rd_data <= o_verdict_base[63:32];
            12'h318: reg_rd_data <= i_verdict_seq[31:0];
            12'h31C: reg_rd_data <= i_verdict_seq[63:32];

            12'h400: reg_rd_data <= i_round_count[31:0];
            12'h404: reg_rd_data <= i_round_count[63:32];
            12'h408: reg_rd_data <= i_commit_count[31:0];
            12'h40C: reg_rd_data <= i_commit_count[63:32];
            12'h410: reg_rd_data <= i_halt_count;
            12'h414: reg_rd_data <= i_time_fault_count;

            12'h440: reg_rd_data <= i_tx_ctrl_frames;
            12'h444: reg_rd_data <= i_tx_pay_frames;
            12'h448: reg_rd_data <= i_tx_empty;
            12'h44C: reg_rd_data <= i_tx_overrun;
            12'h450: reg_rd_data <= i_tx_missed;
            12'h454: reg_rd_data <= i_tx_host_frames;

            12'h480: reg_rd_data <= i_rx_frames;
            12'h484: reg_rd_data <= i_rx_accept;
            12'h488: reg_rd_data <= i_rx_ctrl;
            12'h48C: reg_rd_data <= i_rx_malformed;
            12'h490: reg_rd_data <= i_rx_ctrl_late;
            12'h494: reg_rd_data <= i_rx_window_drop;
            12'h498: reg_rd_data <= i_rx_member_drop;
            12'h49C: reg_rd_data <= i_rx_sound_drop;
            12'h4A0: reg_rd_data <= i_rx_run_drop;
            12'h4A4: reg_rd_data <= i_rx_round_drop;
            12'h4A8: reg_rd_data <= i_rx_stall;
            12'h4AC: reg_rd_data <= i_rx_host_frames;
            12'h4B0: reg_rd_data <= i_rx_ack_disagree;

            12'h4C0: reg_rd_data <= i_prop_reads;
            12'h4C4: reg_rd_data <= i_prop_read_errors;

            12'h500: reg_rd_data <= i_stage_push;
            12'h504: reg_rd_data <= i_stage_full;
            12'h508: reg_rd_data <= i_pay_desc;
            12'h50C: reg_rd_data <= i_pay_cpl;
            12'h510: reg_rd_data <= i_pay_err;
            12'h514: reg_rd_data <= i_pay_starve;
            12'h51C: reg_rd_data <= i_pres_late;
            12'h520: reg_rd_data <= i_pres_err;
            12'h524: reg_rd_data <= i_pres_err_miss;
            12'h528: reg_rd_data <= i_verdict_records;
            12'h52C: reg_rd_data <= i_verdict_err;
            12'h530: reg_rd_data <= i_verdict_overflow;
            12'h534: reg_rd_data <= i_verdict_stale;

            12'h540: reg_rd_data <= i_tx_ctrl_ns;
            12'h548: reg_rd_data <= i_tx_mac_ns;

            default: begin
                // the per-peer probe block: 0x550 + 16k, k = 0..7, the LO words
                // only (+0, +8: rd_off[2] is 0)
                if (rd_off >= 12'h550 && rd_off < 12'h5D0 && !rd_off[2]) begin
                    reg_rd_data <= rd_off[3] ? i_rx_ladder_ns[32*probe_k +: 32]
                                             : i_rx_mac_ns[32*probe_k +: 32];
                end else begin
                    reg_rd_ack  <= 1'b0;
                    reg_rd_data <= 32'd0;
                end
            end
        endcase
    end

    if (rst) begin
        reg_wr_ack            <= 1'b0;
        reg_rd_ack            <= 1'b0;
        scratch_reg           <= 32'd0;
        fault_reg             <= 8'd0;
        o_cfg_node_id         <= P_NODE_ID;
        o_cfg_node_count      <= P_NODE_COUNT;
        o_cfg_quorum          <= P_QUORUM;
        o_cfg_src_mac         <= P_SRC_MAC;
        o_cfg_round_ns        <= P_ROUND_NS;
        o_cfg_rounds_per_sec  <= P_ROUNDS_PER_SEC;
        o_cfg_tx_start_ns     <= P_TX_START_NS;
        o_cfg_ctrl_deadline_ns <= P_CTRL_DEADLINE_NS;
        o_cfg_pay_cutoff_ns   <= P_PAY_CUTOFF_NS;
        o_cfg_pace_period     <= P_PACE_PERIOD_CYCLES;
        o_cfg_region_shift    <= P_REGION_SHIFT;
        o_cfg_pay_depth_log2  <= P_HOST_DEPTH_LOG2;
        o_cfg_pay_gap         <= P_PAY_GAP_CYCLES;
        o_cfg_frags_per_round <= P_FRAGS_PER_ROUND;
        o_cfg_probe           <= 1'b0;
        o_cfg_pipe_depth      <= 2'd1;
        o_cfg_pay_pre_end_ns  <= 32'd0;
        o_cfg_round_offset    <= 64'd0;
        o_core_enable         <= 1'b0;
        o_core_reboot         <= 1'b0;
        o_watchdog_kick       <= 1'b0;
        o_cfg_watchdog_rounds <= 24'd0;
        o_activate_pending    <= 1'b0;
        o_cfg_run_id          <= 32'd0;
        o_cfg_membership      <= 8'd0;
        o_cfg_effective_round <= 64'd0;
        o_prop_enable         <= 1'b0;
        o_prop_flush          <= 1'b0;
        o_prop_clear_error    <= 1'b0;
        o_prop_depth_log2     <= 5'd0;
        o_prop_base           <= 64'd0;
        o_prop_producer       <= 32'd0;
        o_pay_enable          <= 1'b0;
        o_ver_enable          <= 1'b0;
        o_payload_base        <= 64'd0;
        o_verdict_base        <= 64'd0;
    end
end

endmodule

`resetall
