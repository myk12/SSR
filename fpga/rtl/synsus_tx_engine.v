`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_tx_engine - turns one consensus round into the frames it puts on the wire.
 *
 * ONE PULSE, A CUTOFF, AND A RATE CAP
 *   synsus_core says "your round begins" once per round, and this module plays the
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
 *   A frame is three states at most (rev111, docs/simplify.md): S_IDLE ->
 *   S_CTRL -> S_IDLE for the control frame, the header-only one, and S_IDLE ->
 *   S_PHDR -> S_PBODY -> S_IDLE for a fragment. The state says which kind is
 *   on the wire; until rev110p flags did (is_ctrl, has_payload, first_pl).
 *
 *   The payload is started by our own control frame COMPLETING, not by a second
 *   pulse from the core. That is what makes the order structural rather than
 *   arranged: there is no instant at which a fragment could be admitted before
 *   the round's ack vector has left, and no second pulse that could be missed
 *   while the FSM was busy. The one exception is the pre-window (rev107): with
 *   the control frame mid-round, synsus_core's i_tx_pay_pre_open lets fragments go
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
 *   (synsusd's derive_round; 1048 bytes on the wire for a 1024-byte frame), so a
 *   receiver taking from N-1 peers sees at most 98 % of its line. Until rev104
 *   the counter was a GAP loaded when the frame's last beat left this engine,
 *   so the period was the bus time plus the gap, and the bus hands a frame
 *   over faster than the wire takes it: the first gap of (N-2) frame times
 *   spaced 4 KiB fragments 592 ns apart instead of 659, two peers overfilled
 *   a receiver's port by 12 % and its queue grew with the burst (measured
 *   2026-10-06; synsusd then subtracted the bus time). Counted from the start,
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
 *   At guard 50 that is 27 cycles: 108 ns (synsusd's pay_gap). The alternative is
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
 *   It carries i_tx_ack - synsus_presence_tracker's counts for round cur - D (the
 *   round just ended without a pipeline, docs/pipeline.md): how many fragments
 *   we hold from each peer, and how many we sent. Nothing in it is about the
 *   round it opens. That round's last payload frame left before its cutoff,
 *   which synsusd sizes so it is counted by x - settle into cur, so by the time
 *   this frame goes out the count it reports cannot change. The vector arrives
 *   encoded as sent (synsus_dataplane's sent_ack, docs/count_ack.md section 13):
 *   count + 1 for each member of our sound set, 0 outside it. Byte 15, which
 *   carried that set until rev111, is zero.
 *
 * FRAGMENTS
 *   A frame is one page: 64 bytes of header and 960 of payload. One
 *   synsus_proposal_buffer slot is one page too, with the host's payload at offset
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
 *   beat 0      the 64-byte header (see synsus_packet.vh for why it is padded)
 *   beat 1..N   the payload, taken from synsus_proposal_buffer one beat at a time
 *
 *   Because the header is exactly one beat, frame beat k is buffer beat k-1 byte
 *   for byte and there is no barrel shifter anywhere on this path. That is the
 *   entire reason the header carries 34 bytes of padding; the alternative is a
 *   64-byte rotator plus a carry register here and the same again in synsus_rx_engine.
 *
 * THE END OF A SLOT BELONGS TO synsus_proposal_buffer, NOT TO THIS MODULE
 *   The payload ends where the buffer says it does (i_buf_tx_last); this module
 *   counts no beats of its own. The two used to keep independent counts that
 *   nothing forced to agree, and if they differed the failure was silent: this
 *   module would stop asking for rows at its own count, the buffer would never
 *   see the handshake on the beat it calls last, the slot would never be
 *   released, and the ring would wedge a few proposals later with no counter
 *   moving anywhere. Taking the end from the buffer removes the class of bug.
 *
 *   A fragment is a whole page, always: its payload is SYNSUS_FRAG_BYTES and every
 *   beat is full. Until rev110p the buffer also handed over a per-slot length
 *   (for variable-length slots, never used: it was the constant 960) and this
 *   module derived beats, the last beat's keep and two error counters from it.
 *
 * WHY THE PAYLOAD BEAT IS REGISTERED RATHER THAN PASSED THROUGH
 *   AXI-Stream forbids deasserting TVALID before the handshake completes, and
 *   this module does not want to depend on how the buffer's valid behaves. The
 *   one-deep holding register below decouples the two: it accepts a beat
 *   whenever it is free, and holds it on the wire until the MAC takes it.
 *
 *   The register takes the frame's FIRST beat at admission (S_IDLE), before the
 *   header beat goes out, so the first payload beat follows the header with no gap.
 *   synsus_proposal_buffer streams one beat per cycle, so a fragment is 16 back-to-back
 *   beats - well inside the pace period between two starts.
 */

module synsus_tx_engine #(
    // Broadcast by default. One frame reaches every peer (the switch replicates
    // it), so each frame is sent once, not N-1 times; set it to a multicast
    // group if the segment is shared with anything else.
    parameter [47:0]  P_DST_MAC       = 48'hFF_FF_FF_FF_FF_FF,

    parameter integer AXIS_DATA_WIDTH = 512,
    parameter integer AXIS_KEEP_WIDTH = AXIS_DATA_WIDTH/8,
    // TX_TAG_WIDTH + 1 in Corundum: bit 0 is "bad frame", the rest is the
    // transmit tag. The old module declared this 1 bit wide and silently
    // truncated it.
    parameter integer AXIS_USER_WIDTH = 17,

    // Rides in tuser[AXIS_USER_WIDTH-1:1] and comes back on the transmit
    // completion. synsus_tx_mux matches it to tell this node's own frames from
    // the host's and keep their completions out of the interface's descriptor
    // accounting. Top bit clear: Corundum sets it on every host frame - see
    // synsus_tx_mux.v, WHICH TAG IS OURS.
    parameter [15:0]  P_TX_CPL_TAG    = 16'h4000,

    parameter integer RAM_SEG_COUNT   = 2,
    parameter integer RAM_SEG_DATA_WIDTH = 512
) (
    input  wire                             clk,
    input  wire                             rst,

    // ---- from synsus_csr (0x040): who we are and how a round is paced ----------
    // Final numbers from synsusd, still while the core is enabled. Node identity
    // used to be a parameter here, one bitstream per node; now one bitstream
    // serves the cluster and synsusd tells each card who it is.
    input  wire [7:0]                       i_cfg_node_id,
    input  wire [47:0]                      i_cfg_src_mac,
    // Most fragments this node sends in one round: at most the pages each (round,
    // node) region of the host's payload ring holds. synsus_rx_engine refuses a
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
    // (now) at SYNSUS_PROBE_OFF_*, 4 bytes each (synsus_packet.vh).
    // o_tx_ctrl_ns is this clock's ns when our last control frame was composed
    // (synsus_probe).
    input  wire                             i_cfg_probe,
    input  wire [47:0]                      i_ptp_tod,
    output reg  [31:0]                      o_tx_ctrl_ns = 32'd0,

    // ---- from synsus_core -------------------------------------------
    // The pulse fires at CFG_TX_START_NS: our control frame goes out then.
    // i_tx_pay_open is high from the round boundary to the transmit cutoff;
    // a fragment may START only while it is high (see the banner).
    input  wire                             i_tx_start_pulse,
    input  wire [63:0]                      i_tx_round_id,
    input  wire [31:0]                      i_tx_run_id,
    input  wire                             i_tx_pay_open,
    // The round boundary (synsus_core's o_round_start_pulse, pure timing): a round's
    // fragments are numbered from here and carry its id, which i_tx_round_id /
    // i_tx_run_id hold from the cycle after it. And the pre-window: a fragment may
    // also start while i_tx_pay_pre_open is high, BEFORE our control frame (the
    // control frame at offset x mid-round, docs/pipeline.md "The control-frame
    // offset x"); never high when the pre-window is off.
    input  wire                             i_round_open,
    input  wire                             i_tx_pay_pre_open,

    // ---- from synsus_presence_tracker ------------------------------------------
    // Our ack vector about round cur - D, node k at [8k +: 8]. Latched
    // with the start pulse.
    input  wire [63:0]                      i_tx_ack,

    // ---- from synsus_proposal_buffer ------------------------------------------
    input  wire [RAM_SEG_DATA_WIDTH-1:0]                i_buf_rd_data,   // one beat = one RAM segment
    input  wire                                         i_buf_rd_valid,
    output wire                                         o_buf_rd_ready,
    input  wire                                         i_buf_tx_last,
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

    // ---- our own fragments, to synsus_presence_tracker -------------------------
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
    // Rounds that ended with no fragment sent - nothing to propose.
    output wire [31:0]                      o_empty_count,
    // The round's start pulse came while a frame was still on the wire (its
    // control frame was missed). TX_MISSED and TX_OVERRUN read this one count:
    // they were two counters of the same condition, left from the design with
    // a second pulse that opened the payload.
    output wire [31:0]                      o_overrun_count
);

`include "synsus_packet.vh"

localparam integer BUF_BEAT_BITS = RAM_SEG_DATA_WIDTH;   // synsus_proposal_buffer hands out one segment a beat
localparam integer BEAT_BYTES    = AXIS_KEEP_WIDTH;

initial begin
    if (SYNSUS_HDR_BYTES != BEAT_BYTES) begin
        $error("the header must be exactly one beat: header %0d bytes, beat %0d",
               SYNSUS_HDR_BYTES, BEAT_BYTES);
        $finish;
    end
    if (BUF_BEAT_BITS != AXIS_DATA_WIDTH) begin
        $error("synsus_proposal_buffer beat (one RAM segment, %0d bits) must match the stream (%0d)",
               BUF_BEAT_BITS, AXIS_DATA_WIDTH);
        $finish;
    end
    // A fragment is whole beats: every beat's keep is all ones.
    if (SYNSUS_FRAG_BYTES % BEAT_BYTES != 0) begin
        $error("a fragment (%0d bytes) must be whole beats of %0d", SYNSUS_FRAG_BYTES, BEAT_BYTES);
        $finish;
    end
end

localparam integer FRAG_CNT_W = $clog2(SYNSUS_MAX_FRAGS + 1);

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
localparam [1:0] S_IDLE  = 2'd0,    // nothing on the wire (tvalid low)
                 S_CTRL  = 2'd1,    // the control frame: one header beat, tlast
                 S_PHDR  = 2'd2,    // a fragment's header beat
                 S_PBODY = 2'd3;    // its payload, from the holding register

reg [1:0]  state_reg = S_IDLE;

// The frame on the wire's round and run, taken when it is admitted: the
// control frame at its start pulse, a fragment at its first beat. Both read
// synsus_core's i_tx_round_id / i_tx_run_id, which hold the round in progress
// from the cycle after its boundary; no admission comes earlier than 16 ns
// into the round (the pre-window's start, synsus_core), so every frame of a round
// carries that round's id. Until rev110p a second copy was taken at the
// boundary for the fragments; it was always the same number.
reg [63:0] round_id_reg = 64'd0;
reg [31:0] run_id_reg   = 32'd0;
reg        round_open_d_reg = 1'b0;
reg [63:0] ack_reg      = 64'd0;

// This round's fragments so far, and whether the round has started its payload.
reg [FRAG_CNT_W-1:0]  frag_idx_reg  = {FRAG_CNT_W{1'b0}};
reg                   pay_run_reg   = 1'b0;   // our control frame is out: payload may follow
reg                   had_round_reg = 1'b0;   // our control frame went out this round (for o_empty_count)
reg                   prev_empty_reg = 1'b0;  // ... and the round before it sent nothing, counted at our next one
reg [7:0]             gap_cnt_reg   = 8'd0;   // counts down the skew gap and the pace period (both [7:0], synsus_csr)

wire [15:0] frag_idx_16 = {{(16-FRAG_CNT_W){1'b0}}, frag_idx_reg};

reg [31:0] ctrl_frame_count_reg   = 32'd0;
reg [31:0] pay_frame_count_reg     = 32'd0;
reg [31:0] empty_count_reg         = 32'd0;
reg [31:0] overrun_count_reg       = 32'd0;

// one-deep holding register for a payload beat
reg                       beat_valid_reg = 1'b0;
reg [AXIS_DATA_WIDTH-1:0] beat_data_reg  = {AXIS_DATA_WIDTH{1'b0}};
reg                       beat_last_reg  = 1'b0;

// The control frame is unconditional. The only thing that can stop it is this
// module still being busy with a frame - which, with the cutoff and the
// pre-window sized against the round by synsusd, means something upstream has
// stalled and is worth counting.
wire ctrl_accepted = i_tx_start_pulse && (state_reg == S_IDLE);

// A fragment starts when everything lines up: our control frame is out and
// the round has not reached its cutoff (pay_run_reg, cleared at the cutoff -
// the i_tx_pay_open term only covers the cycle before it follows) or the
// pre-window is open, the gap has run down, the round's budget is not spent,
// and the buffer is offering a slot's first beat right now.
wire pay_budget   = ({{(8-FRAG_CNT_W){1'b0}}, frag_idx_reg} < i_cfg_frags_per_round);
wire gap_done     = (gap_cnt_reg == 8'd0);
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
//   None of this can be seen today only because synsus_proposal_buffer restarts its
//   RAM pipeline after a slot's last beat, so i_buf_rd_valid happens to be low
//   on exactly that cycle. That is a property of the buffer's current latency,
//   not a contract, and it is the wrong thing to depend on.
//
// A fragment's first beat is taken on the cycle it is admitted (see the
// banner); the register is always empty in S_IDLE.
wire payload_space = pay_accepted
                  || ((state_reg == S_PBODY)
                      && (!beat_valid_reg || (m_axis_tready && !beat_last_reg)));
assign o_buf_rd_ready = payload_space;

// ---------------------------------------------------------------- header beat
// The first payload beat with the probe written in: the slot's ts_db,
// ts_issue and ts_arrive, and now as ts_tx. It is loaded on the cycle the
// fragment is admitted, in S_IDLE, so the inputs are the admission cycle's.
// The select is the state, a register, and NOT pay_accepted: pay_accepted is
// the end of the cutoff compare and already drives the buffer's read; giving
// it 128 more mux selects is what put rev104's first build 0.14 ns over (core
// round offset -> pay_accepted -> buffer RAM). In S_IDLE a beat is only ever
// taken on an admission, so the two are the same. (Until rev110p four
// registers followed these inputs through S_IDLE for a first beat loaded
// later; it never was.)
wire in_idle = (state_reg == S_IDLE);
reg  [AXIS_DATA_WIDTH-1:0] first_beat_stamped;
always @* begin
    first_beat_stamped = i_buf_rd_data;
    first_beat_stamped[SYNSUS_PROBE_OFF_TS_DB    *8 +: 32] = be32(i_buf_tx_db);
    first_beat_stamped[SYNSUS_PROBE_OFF_TS_ISSUE *8 +: 32] = be32(i_buf_tx_issue);
    first_beat_stamped[SYNSUS_PROBE_OFF_TS_ARRIVE*8 +: 32] = be32(synsus_ts32(i_buf_tx_tod));
    first_beat_stamped[SYNSUS_PROBE_OFF_TS_TX    *8 +: 32] = be32(synsus_ts32(i_ptp_tod));
end

wire is_ctrl = (state_reg == S_CTRL);
reg [AXIS_DATA_WIDTH-1:0] header_bits;
always @* begin
    header_bits = {AXIS_DATA_WIDTH{1'b0}};      // the reserved bytes are zero
    header_bits[SYNSUS_OFF_DST_MAC  *8 +: 48] = be48(P_DST_MAC);
    header_bits[SYNSUS_OFF_SRC_MAC  *8 +: 48] = be48(i_cfg_src_mac);
    header_bits[SYNSUS_OFF_ETHERTYPE*8 +: 16] = be16(SYNSUS_ETHERTYPE);
    header_bits[SYNSUS_OFF_NODE_ID  *8 +:  8] = i_cfg_node_id;
    header_bits[SYNSUS_OFF_RUN_ID   *8 +: 32] = be32(run_id_reg);
    header_bits[SYNSUS_OFF_ROUND_ID *8 +: 64] = be64(round_id_reg);
    header_bits[SYNSUS_OFF_LENGTH   *8 +: 16] = be16(is_ctrl ? 16'd0 : SYNSUS_FRAG_BYTES[15:0]);
    header_bits[SYNSUS_OFF_KIND     *8 +:  8] = is_ctrl ? SYNSUS_KIND_CTRL : SYNSUS_KIND_PAYLOAD;
    header_bits[SYNSUS_OFF_FLAGS    *8 +:  8] = 8'd0;
    header_bits[SYNSUS_OFF_FRAG_IDX *8 +: 16] = be16(is_ctrl ? 16'd0 : frag_idx_16);
    // The ack is evidence about round cur - D and rides only in the
    // control frame. Eight single bytes, node k at SYNSUS_OFF_ACK + k.
    header_bits[SYNSUS_OFF_ACK      *8 +: 64] = is_ctrl ? ack_reg : 64'd0;
end

wire in_body = (state_reg == S_PBODY);
assign m_axis_tdata  = in_body ? beat_data_reg : header_bits;
assign m_axis_tkeep  = {AXIS_KEEP_WIDTH{1'b1}};
assign m_axis_tvalid = in_body ? beat_valid_reg : !in_idle;
assign m_axis_tlast  = in_body ? beat_last_reg : is_ctrl;
// bit 0 = 0: the frame is good. The rest is the transmit tag.
assign m_axis_tuser  = {P_TX_CPL_TAG[AXIS_USER_WIDTH-2:0], 1'b0};

assign o_ctrl_frame_count   = ctrl_frame_count_reg;
assign o_pay_frame_count    = pay_frame_count_reg;
assign o_empty_count        = empty_count_reg;
assign o_overrun_count      = overrun_count_reg;

// ------------------------------------------------------------- sequential
always @(posedge clk) begin
    o_local_sent <= 1'b0;

    // The next round began while a frame was still on the wire. Never acted
    // upon - truncating it would put a malformed frame on the segment - only
    // counted, as evidence that a round's paced fragments do not fit in a round
    // after all, or that the proposal path stalled.
    if (i_tx_start_pulse && !in_idle)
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
    if (gap_cnt_reg != 8'd0) gap_cnt_reg <= gap_cnt_reg - 8'd1;

    case (state_reg)
        S_IDLE: begin
            // Control first. With one pulse this is no longer a priority
            // question: pay_run_reg is only set by our own control frame leaving
            // and the pre-window ends a frame before it, so on the cycle the
            // control frame starts there is nothing to prioritise against.
            if (ctrl_accepted) begin
                round_id_reg  <= i_tx_round_id;
                run_id_reg    <= i_tx_run_id;
                ack_reg       <= i_tx_ack;
                o_tx_ctrl_ns  <= i_ptp_tod[31:0];

                had_round_reg <= 1'b1;    // for o_empty_count
                // The round before this one is over: did it send anything?
                // Counted here, with our control frame, as before rev107; the
                // boundary only noted it (the numbering restarts there).
                if (prev_empty_reg)
                    empty_count_reg <= empty_count_reg + 32'd1;
                // The fragment numbering is the round's, from its boundary
                // (below), not the control frame's: with the control frame
                // mid-round some of the round's fragments went out before it.
                gap_cnt_reg   <= i_cfg_pay_gap[7:0];
                state_reg     <= S_CTRL;
            end else if (pay_accepted) begin
                round_id_reg <= i_tx_round_id;
                run_id_reg   <= i_tx_run_id;

                // THE RATE CAP, counted from this admission: the next fragment
                // may start a whole period from now (see the banner). The same
                // counter as the skew gap, which ran down before this admission
                // could happen.
                // Loaded with one less: the counter is zero, and the next
                // admission possible, exactly i_cfg_pace_period cycles later.
                gap_cnt_reg  <= (i_cfg_pace_period[7:0] != 8'd0) ? i_cfg_pace_period[7:0] - 8'd1 : 8'd0;

                // Counted for ack[self] now, at admission: from here the
                // fragment goes out whatever the MAC does, and it carries
                // this index.
                o_local_sent       <= 1'b1;
                o_local_sent_round <= i_tx_round_id;
                state_reg          <= S_PHDR;
            end
        end

        S_CTRL: begin
            if (m_axis_tready) begin
                ctrl_frame_count_reg <= ctrl_frame_count_reg + 32'd1;
                // Our ack vector is on the wire. THIS is what opens the
                // payload: no second pulse, so no second pulse to lose.
                pay_run_reg <= 1'b1;
                state_reg   <= S_IDLE;
            end
        end

        S_PHDR: begin
            if (m_axis_tready) state_reg <= S_PBODY;
        end

        S_PBODY: begin
            if (beat_valid_reg && m_axis_tready) begin
                beat_valid_reg <= 1'b0;
                if (beat_last_reg) begin
                    pay_frame_count_reg <= pay_frame_count_reg + 32'd1;
                    // One fragment done. pay_accepted picks the next one up out
                    // of S_IDLE once the pacing period, loaded at this one's
                    // admission, has run down, while the buffer has one and the
                    // round is open.
                    frag_idx_reg <= frag_idx_reg + {{(FRAG_CNT_W-1){1'b0}}, 1'b1};
                    state_reg    <= S_IDLE;
                end
            end
        end
    endcase

    // A new round, the cycle after its boundary: start its fragment numbering.
    // Written after the FSM so it wins over a fragment's last-beat increment on
    // the same cycle - which the cutoff (a frame before the round's end) rules
    // out anyway. The round before is over: did it send anything?
    round_open_d_reg <= i_round_open;
    if (round_open_d_reg) begin
        // (only a round we took part in: one whose control frame we sent)
        prev_empty_reg <= had_round_reg && (frag_idx_reg == {FRAG_CNT_W{1'b0}});
        had_round_reg  <= 1'b0;
        frag_idx_reg   <= {FRAG_CNT_W{1'b0}};
    end

    // Accept the next beat into the holding register (at admission, in S_IDLE:
    // the frame's first beat). Written after the pop above so that a pop and a load in the
    // same cycle leave the register loaded, which is what keeps the stream
    // gapless.
    if (payload_space && i_buf_rd_valid) begin
        beat_data_reg  <= (i_cfg_probe && in_idle) ? first_beat_stamped : i_buf_rd_data;
        beat_last_reg  <= i_buf_tx_last;
        beat_valid_reg <= 1'b1;
    end

    if (rst) begin
        state_reg              <= S_IDLE;
        round_id_reg           <= 64'd0;
        run_id_reg             <= 32'd0;
        round_open_d_reg       <= 1'b0;
        ack_reg                <= 64'd0;
        frag_idx_reg           <= {FRAG_CNT_W{1'b0}};
        pay_run_reg            <= 1'b0;
        had_round_reg          <= 1'b0;
        prev_empty_reg         <= 1'b0;
        gap_cnt_reg            <= 8'd0;
        o_local_sent           <= 1'b0;
        o_local_sent_round     <= 64'd0;
        beat_valid_reg         <= 1'b0;
        beat_data_reg          <= {AXIS_DATA_WIDTH{1'b0}};
        beat_last_reg          <= 1'b0;
        ctrl_frame_count_reg   <= 32'd0;
        pay_frame_count_reg    <= 32'd0;
        empty_count_reg        <= 32'd0;
        overrun_count_reg      <= 32'd0;
    end
end

endmodule

`resetall
