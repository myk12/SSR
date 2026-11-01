`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * ssr_tx_engine - turns one consensus round into the frames it puts on the wire.
 *
 * ONE PULSE, A CUTOFF, AND A RATE CAP
 *   ssr_core says "your round begins" once per round, and this module plays the
 *   round out from that:
 *
 *     i_tx_start_pulse     one control frame        always, unconditionally
 *     + i_cfg_pay_gap      a skew gap (see below)
 *     then                 a fragment whenever the proposal buffer offers a
 *                          whole slot, while i_tx_pay_open,
 *     i_cfg_pace_period    paced between them, start to start
 *
 *   NOTHING IS PLANNED. A proposal the host posts halfway through the round
 *   goes out in that round, as soon as the pacing allows. What this node sent
 *   is reported afterwards, in the next round's control frame, as ack[self]
 *   (docs/count_ack.md). The one thing that ends a round's payload is
 *   i_tx_pay_open falling at the cutoff: a fragment started after it could land
 *   at a peer after that peer's boundary, where it would no longer count. A
 *   slot still in the buffer at the cutoff simply goes out next round.
 *
 *   The control frame is the existing header-only path: S_IDLE -> S_HDR ->
 *   S_IDLE with has_payload = 0.
 *
 *   The payload is started by our own control frame COMPLETING, not by a second
 *   pulse from the core. That is what makes the order structural rather than
 *   arranged: there is no instant at which a fragment could be admitted before
 *   the round's ack vector has left, and no second pulse that could be missed
 *   while the FSM was busy. The one exception is the pre-window (rev107): with
 *   the control frame mid-round, ssr_core's i_tx_pay_pre_open lets fragments go
 *   out from the round's start until (prop - ctrl_prop) before it. Nothing about
 *   a round's ack depends on the order of its own frames; what the order kept
 *   was a fragment from queueing ahead of a peer's control frame, and the
 *   pre-window ends early enough for that. A round's id and fragment numbers
 *   therefore start at the boundary (i_round_open), not at the control frame.
 *
 * THE PACING GAP IS WHAT REPLACED TDMA
 *   Every node now transmits over the whole round instead of in a slot of its
 *   own. Nothing stops (N-1) peers from aiming at one receiver at once except
 *   this: each node holds its own rate at or below R/(N-1), so the (N-1) of
 *   them together cannot exceed R and there is no incast to avoid.
 *
 *   The cap is a PERIOD, counted from one fragment's admission (its start)
 *   to the next one's:
 *
 *     i_cfg_pace_period = (N-1) x 83.84 ns x 1.02 / 4 ns = 43   at N = 3
 *
 *   (ssrd's derive_round; 1048 bytes on the wire for a 1024-byte frame), so a
 *   receiver taking from N-1 peers sees at most 98 % of its line. Until rev104
 *   the counter was a GAP loaded when the frame's last beat left this engine,
 *   so the period was the bus time plus the gap, and the bus hands a frame
 *   over faster than the wire takes it: the first gap of (N-2) frame times
 *   spaced 4 KiB fragments 592 ns apart instead of 659, two peers overfilled
 *   a receiver's port by 12 % and its queue grew with the burst (measured
 *   2026-10-06; ssrd then subtracted the bus time). Counted from the start,
 *   the bus speed no longer enters. A frame held up by the MAC (tready low)
 *   eats into the gap after it, never into the period between starts.
 *
 *   The switch still sees a transient - all (N-1) senders are PTP-aligned, so
 *   their frames start together and the egress queue grows to (N-2) frames
 *   before the pacing gaps let it drain. At N = 3 that is one frame, 1048 B.
 *   Bounded, and small, because the pacing is per FRAGMENT and not per round;
 *   an unpaced sender would queue a whole round's payload instead.
 *
 * THE GAP BEFORE THE PAYLOAD IS NOT PADDING
 *   Every node aims its control frame at the same absolute instant, but clocks
 *   differ by up to +/- g. Take A early by g and B late by g:
 *
 *     A control frame on the wire   [-g, -g+t_ctrl]
 *     B control frame on the wire   [+g, +g+t_ctrl]
 *
 *   If A began its payload the moment its own control frame was out, it would
 *   be transmitting a whole fragment before B had even started its control
 *   frame - and at a switch egress port those bytes can queue AHEAD of B's
 *   control frame, which then lands a frame time late (~84 ns at 1 KiB) at a
 *   third node and eats into that node's control deadline.
 *
 *   So the gap has to cover the whole skew spread, 2g + t_ctrl, not just g.
 *   At guard 50 that is 27 cycles: 108 ns (ssrd's pay_gap). The alternative is
 *   sizing the deadline to absorb a whole frame, which costs commit latency
 *   every round instead (about 0.7 us at the 4 KiB frames this was written for).
 *
 * WHAT MUST GO OUT EVERY ROUND
 *   The control frame, and only the control frame. It carries the ack vector, so
 *   a node that has nothing to propose is still visibly alive and keeps its
 *   place in everyone's sound set. With nothing to propose, no payload frame is
 *   sent at all.
 *
 * THE CONTROL FRAME LOOKS BACK ONLY
 *   It carries i_tx_ack - ssr_presence_tracker's counts for round cur - D (the
 *   round just ended without a pipeline, docs/pipeline.md): how many fragments
 *   we hold from each peer, and how many we sent. Nothing in it is about the
 *   round it opens. That round's last payload frame left before its cutoff,
 *   which ssrd sizes so it is counted by x - settle into cur, so by the time
 *   this frame goes out the count it reports cannot change. Next to it, i_tx_sound_set:
 *   ssr_core's sound set in force, the set a receiver compares the ack over
 *   and must itself hold (docs/count_ack.md section 11).
 *
 * FRAGMENTS
 *   A frame is one page: 64 bytes of header and 960 of payload. One
 *   ssr_proposal_buffer slot is one page too, with the host's payload at offset
 *   64 and the first 64 bytes left for this module - the buffer streams rows
 *   1..15 of a slot and this module puts the header it composes in front.
 *   Fragments of a round are numbered 0, 1, 2 ... in the order they leave, at
 *   most i_cfg_frags_per_round of them: no more than the pages each (round,
 *   node) region of the host's payload ring holds.
 *
 * A FRAGMENT IS ADMITTED ON ITS FIRST BEAT
 *   A fragment starts only when the buffer is already offering the slot's first
 *   beat, and that beat is taken into the holding register in the same cycle.
 *   From then on the slot is on the wire as far as the buffer is concerned, so
 *   a flush cannot pull it out from under a header that has already been
 *   composed for it.
 *
 * MULTI-BEAT
 *   beat 0      the 64-byte header (see ssr_packet.vh for why it is padded)
 *   beat 1..N   the payload, taken from ssr_proposal_buffer one beat at a time
 *
 *   Because the header is exactly one beat, frame beat k is buffer beat k-1 byte
 *   for byte and there is no barrel shifter anywhere on this path. That is the
 *   entire reason the header carries 34 bytes of padding; the alternative is a
 *   64-byte rotator plus a carry register here and the same again in ssr_rx_engine.
 *
 * THE PAYLOAD LENGTH BELONGS TO ssr_proposal_buffer, NOT TO THIS MODULE
 *   Both the length (i_buf_tx_len) and the end of the payload (i_buf_tx_last)
 *   come from the buffer. This module holds no slot-geometry parameter that has
 *   to be kept equal to the buffer's - P_MAX_PAYLOAD_BYTES is an upper bound for
 *   sizing counters, never a value the logic depends on.
 *
 *   That matters because the two used to be independent parameters that nothing
 *   forced to agree. Configure them differently and the failure was silent: this
 *   module would stop asking for rows at its own count, the buffer would never
 *   see the handshake on the beat it calls last, head_pop_fire would never fire,
 *   the slot would never be released, and the ring would wedge a few proposals
 *   later with no counter moving anywhere. Taking both facts from the buffer
 *   removes the class of bug rather than detecting it.
 *
 *   It also makes variable-length slots work without touching this file.
 *
 * WHY THE PAYLOAD BEAT IS REGISTERED RATHER THAN PASSED THROUGH
 *   AXI-Stream forbids deasserting TVALID before the handshake completes, and
 *   this module does not want to depend on how the buffer's valid behaves. The
 *   one-deep holding register below decouples the two: it accepts a beat
 *   whenever it is free, and holds it on the wire until the MAC takes it.
 *
 *   The register takes the frame's FIRST beat at admission (S_IDLE), before the
 *   header beat goes out, so the first payload beat follows the header with no gap.
 *   ssr_proposal_buffer streams one beat per cycle, so a fragment is 16 back-to-back
 *   beats - well inside the pace period between two starts.
 */

module ssr_tx_engine #(
    // Broadcast by default. One frame reaches every peer (the switch replicates
    // it), so each frame is sent once, not N-1 times; set it to a multicast
    // group if the segment is shared with anything else.
    parameter [47:0]  P_DST_MAC       = 48'hFF_FF_FF_FF_FF_FF,

    // Upper bound on a fragment's PAYLOAD, for counter widths and for spotting
    // a buffer that offers more than a frame holds. NOT the length of a frame -
    // that is i_buf_tx_len, decided per slot by ssr_proposal_buffer. Must equal
    // SSR_FRAG_BYTES (960: a page less the header), checked below. Defaulted
    // to match so the module elaborates standalone.
    parameter integer P_MAX_PAYLOAD_BYTES = 960,

    parameter integer AXIS_DATA_WIDTH = 512,
    parameter integer AXIS_KEEP_WIDTH = AXIS_DATA_WIDTH/8,
    // TX_TAG_WIDTH + 1 in Corundum: bit 0 is "bad frame", the rest is the
    // transmit tag. The old module declared this 1 bit wide and silently
    // truncated it.
    parameter integer AXIS_USER_WIDTH = 17,

    // Rides in tuser[AXIS_USER_WIDTH-1:1] and comes back on the transmit
    // completion. ssr_tx_mux matches it to tell this node's own frames from
    // the host's and keep their completions out of the interface's descriptor
    // accounting. Top bit clear: Corundum sets it on every host frame - see
    // ssr_tx_mux.v, WHICH TAG IS OURS.
    parameter [15:0]  P_TX_CPL_TAG    = 16'h4000,

    parameter integer DMA_LEN_WIDTH   = 16,
    parameter integer RAM_SEG_COUNT   = 2,
    parameter integer RAM_SEG_DATA_WIDTH = 512
) (
    input  wire                             clk,
    input  wire                             rst,

    // ---- from ssr_csr (0x040): who we are and how a round is paced ----------
    // Final numbers from ssrd, still while the core is enabled. Node identity
    // used to be a parameter here, one bitstream per node; now one bitstream
    // serves the cluster and ssrd tells each card who it is.
    input  wire [7:0]                       i_cfg_node_id,
    input  wire [47:0]                      i_cfg_src_mac,
    // Most fragments this node sends in one round: at most the pages each (round,
    // node) region of the host's payload ring holds. ssr_rx_engine refuses a
    // frag_idx at or past it, so every node in the cluster runs one value.
    input  wire [7:0]                       i_cfg_frags_per_round,
    // Cycles to wait after our own control frame before starting the payload.
    // Must cover 2g + t_ctrl - the full clock-skew spread plus one control
    // frame - or our payload can queue ahead of a late peer's control frame at
    // a switch egress. See the banner. 27 cycles = 108 ns at 250 MHz, guard 50.
    input  wire [15:0]                      i_cfg_pay_gap,
    // The rate cap: cycles from one fragment's admission to the next one's,
    // so this node's transmit rate stays at or below R/(N-1). See the banner.
    input  wire [15:0]                      i_cfg_pace_period,

    // ---- the PHC, {sec[15:0], ns[31:0]}: the latency probes -----------------
    // With i_cfg_probe set, the first payload beat of every fragment gets
    // ts_db, ts_issue (from the slot), ts_arrive (the slot's commit) and ts_tx
    // (now) at SSR_PROBE_OFF_*, 4 bytes each (ssr_packet.vh).
    // o_tx_ctrl_tod is this clock when our last control frame was composed
    // (ssr_probe).
    input  wire                             i_cfg_probe,
    input  wire [47:0]                      i_ptp_tod,
    output reg  [47:0]                      o_tx_ctrl_tod = 48'd0,

    // ---- from ssr_core -------------------------------------------
    // The pulse fires at CFG_TX_START_NS: our control frame goes out then.
    // i_tx_pay_open is high from the round boundary to the transmit cutoff;
    // a fragment may START only while it is high (see the banner).
    input  wire                             i_tx_start_pulse,
    input  wire [63:0]                      i_tx_round_id,
    input  wire [31:0]                      i_tx_run_id,
    input  wire                             i_tx_pay_open,
    // The round boundary (ssr_core's o_round_start_pulse, pure timing): a round's
    // fragments are numbered from here and carry its id, which i_tx_round_id /
    // i_tx_run_id hold from the cycle after it. And the pre-window: a fragment may
    // also start while i_tx_pay_pre_open is high, BEFORE our control frame (the
    // control frame at offset x mid-round, docs/pipeline.md "The control-frame
    // offset x"); never high when the pre-window is off.
    input  wire                             i_round_open,
    input  wire                             i_tx_pay_pre_open,

    // ---- from ssr_presence_tracker ------------------------------------------
    // Our ack vector about round cur - D, node k at [8k +: 8]. Latched
    // with the start pulse.
    input  wire [63:0]                      i_tx_ack,
    // ---- from ssr_core: our sound set in force, latched with the ack ---------
    input  wire [7:0]                       i_tx_sound_set,

    // ---- from ssr_proposal_buffer ------------------------------------------
    input  wire [RAM_SEG_DATA_WIDTH-1:0]                i_buf_rd_data,   // one beat = one RAM segment
    input  wire                                         i_buf_rd_valid,
    output wire                                         o_buf_rd_ready,
    input  wire                                         i_buf_tx_last,
    input  wire [DMA_LEN_WIDTH-1:0]                     i_buf_tx_len,
    input  wire [47:0]                                  i_buf_tx_tod,    // when the slot committed: ts_arrive
    input  wire [31:0]                                  i_buf_tx_db,     // ts_db of the slot, already a stamp
    input  wire [31:0]                                  i_buf_tx_issue,  // ts_issue of the slot, already a stamp

    // ---- to the port MAC (direct tap) -----------------------------------
    output wire [AXIS_DATA_WIDTH-1:0]       m_axis_tdata,
    output wire [AXIS_KEEP_WIDTH-1:0]       m_axis_tkeep,
    output wire                             m_axis_tvalid,
    input  wire                             m_axis_tready,
    output wire                             m_axis_tlast,
    output wire [AXIS_USER_WIDTH-1:0]       m_axis_tuser,

    // ---- our own fragments, to ssr_presence_tracker -------------------------
    // One pulse per fragment, the cycle it is admitted: it is how ack[self]
    // gets counted. Our bytes are already in our own host memory, so nothing
    // on the receive side wants the fragment itself.
    output reg                              o_local_sent,
    output reg [63:0]                       o_local_sent_round,

    // ---- statistics ------------------------------------------------------
    // Split by kind: one number covering both would have to be read twice to
    // mean anything, and the two kinds fail for completely different reasons.
    output wire [31:0]                      o_ctrl_frame_count,
    output wire [31:0]                      o_pay_frame_count,
    // Only the round's one start pulse can be missed now; a fragment that runs
    // out of window is the admission margin doing its job, not a fault.
    output wire [31:0]                      o_missed_count,
    // Rounds that ended with no fragment sent - nothing to propose.
    output wire [31:0]                      o_empty_count,
    output wire [31:0]                      o_overrun_count,
    // i_buf_tx_len and i_buf_tx_last disagreed: the buffer said N bytes and then
    // ended the slot somewhere other than beat ceil(N/64)-1. Both come from the
    // buffer, so this is a check on it rather than on a parameter mismatch.
    output wire [31:0]                      o_len_mismatch_count,
    // The buffer offered a slot larger than this link is configured to carry.
    // The frame still goes out whole - refusing it would leave the slot
    // unconsumed and wedge the ring - but the frame may exceed the MTU.
    output wire [31:0]                      o_oversize_count
);

`include "ssr_packet.vh"

localparam integer BUF_BEAT_BITS = RAM_SEG_DATA_WIDTH;   // ssr_proposal_buffer hands out one segment a beat
localparam integer BEAT_BYTES    = AXIS_KEEP_WIDTH;

initial begin
    if (SSR_HDR_BYTES != BEAT_BYTES) begin
        $error("the header must be exactly one beat: header %0d bytes, beat %0d",
               SSR_HDR_BYTES, BEAT_BYTES);
        $finish;
    end
    if (BUF_BEAT_BITS != AXIS_DATA_WIDTH) begin
        $error("ssr_proposal_buffer beat (one RAM segment, %0d bits) must match the stream (%0d)",
               BUF_BEAT_BITS, AXIS_DATA_WIDTH);
        $finish;
    end
    // One proposal slot is one fragment. If these drift apart a fragment stops
    // fitting the page its frag_idx names, and the receiver scatters the
    // bytes to the wrong places in host memory - silently, because every
    // frame is still well formed.
    if (P_MAX_PAYLOAD_BYTES != SSR_FRAG_BYTES) begin
        $error("a fragment is a page less its header: P_MAX_PAYLOAD_BYTES %0d, SSR_FRAG_BYTES %0d",
               P_MAX_PAYLOAD_BYTES, SSR_FRAG_BYTES);
        $finish;
    end
end

localparam integer FRAG_CNT_W = $clog2(SSR_MAX_FRAGS + 1);

// Header fields go on the wire most-significant byte first, while AXI-Stream
// puts byte 0 in tdata[7:0]. These put the MSB at the lowest byte offset.
function [15:0] be16(input [15:0] v); be16 = {v[7:0], v[15:8]}; endfunction
function [31:0] be32(input [31:0] v);
    be32 = {v[7:0], v[15:8], v[23:16], v[31:24]};
endfunction
function [47:0] be48(input [47:0] v);
    be48 = {v[7:0], v[15:8], v[23:16], v[31:24], v[39:32], v[47:40]};
endfunction
function [63:0] be64(input [63:0] v);
    be64 = {v[7:0], v[15:8], v[23:16], v[31:24],
            v[39:32], v[47:40], v[55:48], v[63:56]};
endfunction

// ---------------------------------------------------------------- state
localparam [1:0] S_IDLE    = 2'd0,
                 S_HDR     = 2'd1,
                 S_PAYLOAD = 2'd2;

reg [1:0]  state_reg = S_IDLE;

reg [63:0] round_id_reg = 64'd0;     // the frame on the wire's
reg [31:0] run_id_reg   = 32'd0;
// The round in progress, taken the cycle after its boundary (when ssr_core's
// i_tx_round_id / i_tx_run_id hold it): every fragment admitted in the round
// carries it, whether it goes before or after our control frame.
reg        round_open_d_reg   = 1'b0;
reg [63:0] data_round_id_reg  = 64'd0;
reg [31:0] data_run_id_reg    = 32'd0;
reg [63:0] ack_reg      = 64'd0;
reg [7:0]  sound_reg    = 8'd0;
reg [15:0] length_reg   = 16'd0;      // 0 for a header-only frame
reg        has_payload_reg = 1'b0;

// Which kind of frame is on the wire right now.
reg        is_ctrl_reg  = 1'b0;

// This round's fragments so far, and whether the round has started its payload.
reg [FRAG_CNT_W-1:0]  frag_idx_reg  = {FRAG_CNT_W{1'b0}};
reg                   pay_run_reg   = 1'b0;   // our control frame is out: payload may follow
reg                   had_round_reg = 1'b0;   // our control frame went out this round (for o_empty_count)
reg                   prev_empty_reg = 1'b0;  // ... and the round before it sent nothing, counted at our next one
reg [15:0]            gap_cnt_reg   = 16'd0;  // counts down the skew gap and the pace period

wire [15:0] frag_idx_16 = {{(16-FRAG_CNT_W){1'b0}}, frag_idx_reg};

// Derived from the length this buffer offered, latched with it so the frame's
// geometry cannot change under it once the header has gone out.
reg [15:0]                payload_beats_reg = 16'd0;
reg [AXIS_KEEP_WIDTH-1:0] last_keep_reg = {AXIS_KEEP_WIDTH{1'b1}};

reg [31:0] ctrl_frame_count_reg   = 32'd0;
reg [31:0] pay_frame_count_reg     = 32'd0;
reg [31:0] missed_count_reg        = 32'd0;
reg [31:0] empty_count_reg         = 32'd0;
reg [31:0] overrun_count_reg       = 32'd0;
reg [31:0] len_mismatch_count_reg = 32'd0;
reg [31:0] oversize_count_reg     = 32'd0;

// one-deep holding register for a payload beat
reg                       beat_valid_reg = 1'b0;
reg [AXIS_DATA_WIDTH-1:0] beat_data_reg  = {AXIS_DATA_WIDTH{1'b0}};
reg                       beat_last_reg  = 1'b0;
reg [15:0]                beat_index_reg = 16'd0;

// The control frame is unconditional. The only thing that can stop it is this
// module still being busy with a frame - which, with the cutoff and the
// pre-window sized against the round by ssrd, means something upstream has
// stalled and is worth counting.
wire ctrl_accepted = i_tx_start_pulse && (state_reg == S_IDLE);
wire ctrl_dropped  = i_tx_start_pulse && (state_reg != S_IDLE);

// A fragment starts when everything lines up: our control frame is out and
// the round has not reached its cutoff (pay_run_reg, cleared at the cutoff -
// the i_tx_pay_open term only covers the cycle before it follows) or the
// pre-window is open, the gap has run down, the round's budget is not spent,
// and the buffer is offering a slot's first beat right now.
wire pay_budget   = ({{(8-FRAG_CNT_W){1'b0}}, frag_idx_reg} < i_cfg_frags_per_round);
wire gap_done     = (gap_cnt_reg == 16'd0);
wire pay_accepted = ((pay_run_reg && i_tx_pay_open) || i_tx_pay_pre_open)
                 && gap_done && pay_budget
                 && (state_reg == S_IDLE) && !i_tx_start_pulse && i_buf_rd_valid;

// The holding register may take a beat whenever it is free, or is being emptied
// this very cycle. Combinational on m_axis_tready on purpose: registering it
// would put the handshake a cycle behind the beat it was meant to accept.
//
// ...EXCEPT ON THE FRAME'S LAST BEAT, WHICH IS NOT A FREE SLOT
//   "being emptied this very cycle" is true on the last beat's own handshake
//   too, and there is no next beat in this frame to put there. Without the
//   !beat_last_reg term this asks the buffer for a beat anyway, and if the buffer
//   is fast enough to still be offering one, that beat is POPPED - it belongs to
//   the next slot and it is gone. The damage does not stop there: the register
//   is left loaded going into S_IDLE, and the next fragment admitted emits that
//   stale beat, from the wrong slot, ahead of its own.
//
//   None of this can be seen today only because ssr_proposal_buffer restarts its
//   RAM pipeline after a slot's last beat, so i_buf_rd_valid happens to be low
//   on exactly that cycle. That is a property of the buffer's current latency,
//   not a contract, and it is the wrong thing to depend on.
//
// A fragment's first beat is taken on the cycle it is admitted (see the
// banner); the register is always empty in S_IDLE.
wire payload_space = pay_accepted
                  || ((state_reg == S_PAYLOAD)
                      && (!beat_valid_reg || (m_axis_tready && !beat_last_reg)));
assign o_buf_rd_ready = payload_space;

// ------------------------------------------------- geometry of the next frame
// A function of what the buffer is offering right now; sampled once, at
// admission, and never re-read.
wire [15:0] offered_len   = i_buf_rd_valid ? i_buf_tx_len[15:0] : 16'd0;
wire        offered_valid = i_buf_rd_valid && (offered_len != 16'd0);

wire [15:0] offered_beats = (offered_len + BEAT_BYTES[15:0] - 16'd1) / BEAT_BYTES[15:0];
wire [15:0] offered_tail  = offered_len - ((offered_beats - 16'd1) * BEAT_BYTES[15:0]);

// (1 << tail) - 1, computed one bit wide so a full 64-byte tail lands on all
// ones rather than on zero.
wire [AXIS_KEEP_WIDTH:0] offered_keep_wide =
        ({{AXIS_KEEP_WIDTH{1'b0}}, 1'b1} << offered_tail) - {{AXIS_KEEP_WIDTH{1'b0}}, 1'b1};
wire [AXIS_KEEP_WIDTH-1:0] offered_keep = offered_keep_wide[AXIS_KEEP_WIDTH-1:0];

// ---------------------------------------------------------------- header beat
reg [47:0] arrive_tod_reg = 48'd0;   // ts_arrive: the slot's commit
reg [47:0] tx_tod_reg     = 48'd0;   // ts_tx: when this frame's header was composed
reg [31:0] db_ts_reg      = 32'd0;   // ts_db and ts_issue, as the slot brought them
reg [31:0] issue_ts_reg   = 32'd0;
reg        first_pl_reg   = 1'b0;    // the frame's first payload beat is still to be loaded

// The first payload beat with the probe written in. It is usually loaded on
// the very cycle the fragment is admitted, in S_IDLE, before the registers
// above have taken their values, so S_IDLE reads the inputs. The select is
// the state, a register, and NOT pay_accepted: pay_accepted is the end of
// the cutoff compare and already drives the buffer's read; giving it 128
// more mux selects and the stamps' load enables is what put rev104's first
// build 0.14 ns over (core round offset -> pay_accepted -> buffer RAM). In
// S_IDLE a beat is only ever taken on an admission, so the two are the same.
wire        in_idle      = (state_reg == S_IDLE);
wire [47:0] probe_arrive = in_idle ? i_buf_tx_tod   : arrive_tod_reg;
wire [47:0] probe_tx     = in_idle ? i_ptp_tod      : tx_tod_reg;
wire [31:0] probe_db     = in_idle ? i_buf_tx_db    : db_ts_reg;
wire [31:0] probe_issue  = in_idle ? i_buf_tx_issue : issue_ts_reg;
reg  [AXIS_DATA_WIDTH-1:0] first_beat_stamped;
always @* begin
    first_beat_stamped = i_buf_rd_data;
    first_beat_stamped[SSR_PROBE_OFF_TS_DB    *8 +: 32] = be32(probe_db);
    first_beat_stamped[SSR_PROBE_OFF_TS_ISSUE *8 +: 32] = be32(probe_issue);
    first_beat_stamped[SSR_PROBE_OFF_TS_ARRIVE*8 +: 32] = be32(ssr_ts32(probe_arrive));
    first_beat_stamped[SSR_PROBE_OFF_TS_TX    *8 +: 32] = be32(ssr_ts32(probe_tx));
end

reg [AXIS_DATA_WIDTH-1:0] header_bits;
always @* begin
    header_bits = {AXIS_DATA_WIDTH{1'b0}};      // the reserved bytes are zero
    header_bits[SSR_OFF_DST_MAC  *8 +: 48] = be48(P_DST_MAC);
    header_bits[SSR_OFF_SRC_MAC  *8 +: 48] = be48(i_cfg_src_mac);
    header_bits[SSR_OFF_ETHERTYPE*8 +: 16] = be16(SSR_ETHERTYPE);
    header_bits[SSR_OFF_NODE_ID  *8 +:  8] = i_cfg_node_id;
    header_bits[SSR_OFF_SOUND_SET*8 +:  8] = is_ctrl_reg ? sound_reg : 8'd0;
    header_bits[SSR_OFF_RUN_ID   *8 +: 32] = be32(run_id_reg);
    header_bits[SSR_OFF_ROUND_ID *8 +: 64] = be64(round_id_reg);
    header_bits[SSR_OFF_LENGTH   *8 +: 16] = be16(length_reg);
    header_bits[SSR_OFF_KIND     *8 +:  8] = is_ctrl_reg ? SSR_KIND_CTRL : SSR_KIND_PAYLOAD;
    header_bits[SSR_OFF_FLAGS    *8 +:  8] = 8'd0;
    header_bits[SSR_OFF_FRAG_IDX *8 +: 16] = be16(is_ctrl_reg ? 16'd0 : frag_idx_16);
    // The ack is evidence about round cur - D and rides only in the
    // control frame. Eight single bytes, node k at SSR_OFF_ACK + k.
    header_bits[SSR_OFF_ACK      *8 +: 64] = is_ctrl_reg ? ack_reg : 64'd0;
end

wire header_is_last = !has_payload_reg;

assign m_axis_tdata  = (state_reg == S_HDR) ? header_bits : beat_data_reg;
// The header beat and every full payload beat are complete; only the final beat
// of a payload that is not a whole number of beats is short.
assign m_axis_tkeep  = (state_reg == S_PAYLOAD && beat_last_reg)
                     ? last_keep_reg : {AXIS_KEEP_WIDTH{1'b1}};
assign m_axis_tvalid = (state_reg == S_HDR) ? 1'b1
                     : (state_reg == S_PAYLOAD) ? beat_valid_reg : 1'b0;
assign m_axis_tlast  = (state_reg == S_HDR) ? header_is_last : beat_last_reg;
// bit 0 = 0: the frame is good. The rest is the transmit tag.
assign m_axis_tuser  = {P_TX_CPL_TAG[AXIS_USER_WIDTH-2:0], 1'b0};

assign o_ctrl_frame_count   = ctrl_frame_count_reg;
assign o_pay_frame_count    = pay_frame_count_reg;
assign o_missed_count       = missed_count_reg;
assign o_empty_count        = empty_count_reg;
assign o_overrun_count      = overrun_count_reg;
assign o_len_mismatch_count = len_mismatch_count_reg;
assign o_oversize_count     = oversize_count_reg;

// ------------------------------------------------------------- sequential
always @(posedge clk) begin
    o_local_sent <= 1'b0;

    // The next round began while a frame was still on the wire. Never acted
    // upon - truncating it would put a malformed frame on the segment - only
    // counted, as evidence that a round's paced fragments do not fit in a round
    // after all, or that the proposal path stalled.
    if (i_tx_start_pulse && (state_reg != S_IDLE))
        overrun_count_reg <= overrun_count_reg + 32'd1;

    // A new round: the last one's payload is over. Nothing is lost - a slot
    // not sent stays in the buffer for this round.
    if (i_tx_start_pulse) pay_run_reg <= 1'b0;

    // ...and the cutoff ends it first. This one is not a backstop: pay_open
    // rises again at the next BOUNDARY, x before the next start pulse, and a
    // payload still marked running would admit a fragment there - ahead of our
    // control frame, outside the pre-window, at first still with the old round's id.
    if (!i_tx_pay_open) pay_run_reg <= 1'b0;

    // The skew gap runs down whatever the FSM is doing, so the control frame's
    // own transmission time counts towards it.
    if (gap_cnt_reg != 16'd0) gap_cnt_reg <= gap_cnt_reg - 16'd1;

    if (ctrl_dropped) missed_count_reg <= missed_count_reg + 32'd1;

    // The stamps follow their inputs through S_IDLE and freeze when it is
    // left: what they hold then is the admission cycle's (the control
    // branch below overrides them for a control frame).
    if (state_reg == S_IDLE) begin
        arrive_tod_reg <= i_buf_tx_tod;
        tx_tod_reg     <= i_ptp_tod;
        db_ts_reg      <= i_buf_tx_db;
        issue_ts_reg   <= i_buf_tx_issue;
    end

    case (state_reg)
        S_IDLE: begin
            // Control first. With one pulse this is no longer a priority
            // question: pay_run_reg is only set by our own control frame leaving
            // and the pre-window ends a frame before it, so on the cycle the
            // control frame starts there is nothing to prioritise against.
            if (ctrl_accepted) begin
                round_id_reg <= i_tx_round_id;
                run_id_reg   <= i_tx_run_id;
                ack_reg      <= i_tx_ack;
                sound_reg    <= i_tx_sound_set;

                is_ctrl_reg     <= 1'b1;
                has_payload_reg <= 1'b0;      // the control frame is header-only
                length_reg      <= 16'd0;
                arrive_tod_reg  <= 48'd0;
                tx_tod_reg      <= i_ptp_tod;
                o_tx_ctrl_tod   <= i_ptp_tod;

                had_round_reg   <= 1'b1;    // for o_empty_count
                // The round before this one is over: did it send anything?
                // Counted here, with our control frame, as before rev107; the
                // boundary only noted it (the numbering restarts there).
                if (prev_empty_reg)
                    empty_count_reg <= empty_count_reg + 32'd1;
                // The fragment numbering is the round's, from its boundary
                // (below), not the control frame's: with the control frame
                // mid-round some of the round's fragments went out before it.
                gap_cnt_reg     <= i_cfg_pay_gap;

                beat_index_reg <= 16'd0;
                state_reg      <= S_HDR;
            end else if (pay_accepted) begin
                is_ctrl_reg <= 1'b0;

                // round_id and run_id are the round's, taken at its boundary:
                // every frame of a round carries the same pair, and re-reading
                // ssr_core here would let a boundary crossing mid-period
                // split one round's fragments across two round ids.
                round_id_reg      <= data_round_id_reg;
                run_id_reg        <= data_run_id_reg;
                has_payload_reg   <= offered_valid;
                length_reg        <= offered_len;
                payload_beats_reg <= offered_beats;
                last_keep_reg     <= offered_keep;
                first_pl_reg      <= !(payload_space && i_buf_rd_valid);   // not loaded this cycle?

                // THE RATE CAP, counted from this admission: the next fragment
                // may start a whole period from now (see the banner). The same
                // counter as the skew gap, which ran down before this admission
                // could happen.
                // Loaded with one less: the counter is zero, and the next
                // admission possible, exactly i_cfg_pace_period cycles later.
                gap_cnt_reg       <= (i_cfg_pace_period != 16'd0) ? i_cfg_pace_period - 16'd1 : 16'd0;

                if (offered_len > P_MAX_PAYLOAD_BYTES[15:0])
                    oversize_count_reg <= oversize_count_reg + 32'd1;

                // Counted for ack[self] now, at admission: from here the
                // fragment goes out whatever the MAC does, and it carries
                // this index.
                o_local_sent       <= 1'b1;
                o_local_sent_round <= data_round_id_reg;

                beat_index_reg <= 16'd0;
                state_reg      <= S_HDR;
            end
        end

        S_HDR: begin
            if (m_axis_tready) begin
                if (has_payload_reg) begin
                    state_reg <= S_PAYLOAD;
                end else begin
                    if (is_ctrl_reg) begin
                        ctrl_frame_count_reg <= ctrl_frame_count_reg + 32'd1;
                        // Our ack vector is on the wire. THIS is what opens the
                        // payload: no second pulse, so no second pulse to lose.
                        pay_run_reg <= 1'b1;
                    end else begin
                        pay_frame_count_reg <= pay_frame_count_reg + 32'd1;
                    end
                    state_reg <= S_IDLE;
                end
            end
        end

        S_PAYLOAD: begin
            if (beat_valid_reg && m_axis_tready) begin
                beat_valid_reg <= 1'b0;

                if (beat_last_reg) begin
                    // The buffer told us the length and then told us where the
                    // slot ends. If those two disagree the frame is still well
                    // formed, so nothing downstream would notice - count it.
                    if (beat_index_reg != payload_beats_reg - 16'd1)
                        len_mismatch_count_reg <= len_mismatch_count_reg + 32'd1;
                    pay_frame_count_reg <= pay_frame_count_reg + 32'd1;

                    // One fragment done. pay_accepted picks the next one up out
                    // of S_IDLE once the pacing period, loaded at this one's
                    // admission, has run down, while the buffer has one and the
                    // round is open.
                    frag_idx_reg <= frag_idx_reg + {{(FRAG_CNT_W-1){1'b0}}, 1'b1};

                    state_reg <= S_IDLE;
                end else begin
                    beat_index_reg <= beat_index_reg + 16'd1;
                end
            end

        end

        default: state_reg <= S_IDLE;
    endcase

    // A new round, the cycle after its boundary: take its id and start its
    // fragment numbering. Written after the FSM so it wins over a fragment's
    // last-beat increment on the same cycle - which the cutoff (a frame before
    // the round's end) rules out anyway. The round before is over: did it send
    // anything?
    round_open_d_reg <= i_round_open;
    if (round_open_d_reg) begin
        data_round_id_reg <= i_tx_round_id;
        data_run_id_reg   <= i_tx_run_id;
        // (only a round we took part in: one whose control frame we sent)
        prev_empty_reg <= had_round_reg && (frag_idx_reg == {FRAG_CNT_W{1'b0}});
        had_round_reg  <= 1'b0;
        frag_idx_reg  <= {FRAG_CNT_W{1'b0}};
    end

    // Accept the next beat into the holding register (at admission, in S_IDLE:
    // the frame's first beat). Written after the pop above so that a pop and a load in the
    // same cycle leave the register loaded, which is what keeps the stream
    // gapless.
    if (payload_space && i_buf_rd_valid) begin
        beat_data_reg  <= (i_cfg_probe && (in_idle || first_pl_reg)) ? first_beat_stamped : i_buf_rd_data;
        first_pl_reg   <= 1'b0;
        beat_last_reg  <= i_buf_tx_last;
        beat_valid_reg <= 1'b1;
    end

    if (rst) begin
        state_reg              <= S_IDLE;
        round_id_reg           <= 64'd0;
        run_id_reg             <= 32'd0;
        round_open_d_reg       <= 1'b0;
        data_round_id_reg      <= 64'd0;
        data_run_id_reg        <= 32'd0;
        ack_reg                <= 64'd0;
        sound_reg              <= 8'd0;
        length_reg             <= 16'd0;
        has_payload_reg        <= 1'b0;
        is_ctrl_reg            <= 1'b0;
        frag_idx_reg           <= {FRAG_CNT_W{1'b0}};
        pay_run_reg            <= 1'b0;
        first_pl_reg           <= 1'b0;
        had_round_reg          <= 1'b0;
        prev_empty_reg         <= 1'b0;
        gap_cnt_reg            <= 16'd0;
        o_local_sent           <= 1'b0;
        o_local_sent_round     <= 64'd0;
        payload_beats_reg      <= 16'd0;
        last_keep_reg          <= {AXIS_KEEP_WIDTH{1'b1}};
        beat_valid_reg         <= 1'b0;
        beat_data_reg          <= {AXIS_DATA_WIDTH{1'b0}};
        beat_last_reg          <= 1'b0;
        beat_index_reg         <= 16'd0;
        ctrl_frame_count_reg   <= 32'd0;
        pay_frame_count_reg    <= 32'd0;
        missed_count_reg       <= 32'd0;
        empty_count_reg        <= 32'd0;
        overrun_count_reg      <= 32'd0;
        len_mismatch_count_reg <= 32'd0;
        oversize_count_reg     <= 32'd0;
    end
end

endmodule

`resetall
