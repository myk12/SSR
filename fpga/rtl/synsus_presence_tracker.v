`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_presence_tracker - how many of each node's fragments we hold, per round.
 *
 * WHAT IT IS FOR
 *   Every node's control frame of round R+D (at offset x) carries an ACK VECTOR
 *   about round R: for each peer k, how many of k's fragments it holds, and
 *   for itself, how many it sent (docs/count_ack.md). This module keeps those
 *   counts. It is the only place in the design that knows a count:
 *
 *     o_prev_ack    our vector about the round D before the open one (D =
 *                   i_cfg_pipe_depth, 1 without a pipeline). It goes
 *                   out in our control frame (synsus_tx_engine) and is what a
 *                   peer's vector must equal to be trusted (synsus_rx_engine's
 *                   last rung).
 *     query B       counts and DMA health of a round, for the verdict record
 *                   (synsus_verdict_dma_writer).
 *
 *   synsus_core never sees a count: it only learns, per peer per round, whether
 *   the peer was trusted.
 *
 * WHAT IS COUNTED
 *   A peer's fragment counts when it has been stored whole (synsus_fragment_stage's
 *   o_staged) AND its frag_idx is the next one we expect from that node: the
 *   count is a PREFIX. One lost fragment stops it there, and anything after the
 *   gap - or a repeat - is not counted. On one link frames stay in order, so a
 *   gap is a loss; counting a later fragment would let one loss and one
 *   duplicate add up to "all of them".
 *
 *   Our own fragments count when synsus_tx_engine starts them (o_local_sent): our
 *   bytes are in our own host memory already, nothing has to land.
 *
 * ONLY THE D NEWEST ROUNDS COUNT
 *   A round opens at its boundary (synsus_core's o_round_start_pulse, ungated -
 *   pure timing) and keeps counting peers' fragments until D boundaries later
 *   (D = i_cfg_pipe_depth: its fragments may still be on the way, docs/
 *   pipeline.md; our own count only while it is the open round, which is
 *   when we send it). Anything that arrives for an older round is not counted
 *   and is charged to o_late_count - unless it is D rounds old and our control
 *   frame, at offset x in the round, has not left yet (i_ack_open, synsus_core;
 *   docs/pipeline.md "The control-frame offset x"). That is what freezes round
 *   R's counts at the boundary into R+D (x - settle into it with i_ack_open):
 *   our ack about R goes out at x, peers compare against it through R+D's
 *   control period, and
 *   the verdict for R is written after that - all three must see one value.
 *   synsus_rx_engine already refuses a payload frame from a round outside that
 *   window; what can still be late here is a fragment admitted just before the
 *   window closes whose last beat is stored just after it. The transmit cutoff
 *   (CFG_PAY_CUTOFF_NS, synsusd's derive_round) is sized so that does not happen;
 *   this counter is how you would see that it did.
 *
 * DMA ERRORS
 *   None: Corundum's write engine never reports one (dma_if_pcie_wr's status
 *   error is the constant 0). Until rev110p a reported error set a FAILED bit
 *   per (round, node), withdrawn from the record's present_set; present_set is
 *   now the members of a round still held.
 *
 * ROUND SLOTS
 *   P_ROUND_DEPTH slots, a power of two, indexed by the low bits of the round id
 *   and holding the full id to tell a hit from a wrap. Round R is still needed
 *   in R+D (the ack, and its decision) and by the verdict writer after that,
 *   possibly late if its pages are still draining. Opening a round clears its
 *   slot, which is the only eviction, so D <= P_ROUND_DEPTH - 1: with four
 *   slots, D = 3 holds R..R+3 and R is read in R+3 (synsus_csr clamps D).
 */

module synsus_presence_tracker #
(
    parameter integer P_ROUND_DEPTH = 4,
    // The build's ceilings (synsus_dataplane P_NODE_MAX, P_REGION_SHIFT_MAX): no
    // count is kept for a node past P_NODE_MAX, and a count holds up to
    // P_MAX_FRAGS (the largest region's pages; synsusd keeps CFG_FRAGS_PER_ROUND
    // within it, and synsus_rx_engine refuses a frag_idx at or past that).
    parameter integer P_NODE_MAX    = 8,
    parameter integer P_MAX_FRAGS   = 128,
    parameter integer SLOT_W        = (P_ROUND_DEPTH > 1) ? $clog2(P_ROUND_DEPTH) : 1
)
(
    input  wire                     clk,
    input  wire                     rst,

    /*
     * From synsus_csr (0x040): who we are and how many we are. Final numbers
     * from synsusd, still while the core is enabled.
     */
    input  wire [7:0]               i_cfg_node_id,
    input  wire [7:0]               i_cfg_node_count,
    input  wire [1:0]               i_cfg_pipe_depth,     // D, 1..3
    // synsus_core's o_ack_open: high from a boundary until our control frame's offset
    // x less the settle. While it is, round open - D still counts (its ack leaves
    // at x). Never high with the control frame at the round's start.
    input  wire                     i_ack_open,

    /*
     * A round begins: synsus_core's o_round_start_pulse and o_round_id.
     */
    input  wire                     i_open,
    input  wire [63:0]              i_open_round_id,

    /*
     * One of our own fragments left: synsus_tx_engine's o_local_sent.
     */
    input  wire                     i_local_sent,
    input  wire [63:0]              i_local_round_id,

    /*
     * A peer's fragment: synsus_rx_engine's o_pl_sof carries whose, which round and
     * which fragment; synsus_fragment_stage's o_staged, some beats later, says it was
     * stored whole. Frames do not interleave on one stream, so one latch covers
     * the gap.
     */
    input  wire                     i_pl_sof,
    input  wire [7:0]               i_pl_node_id,
    input  wire [63:0]              i_pl_round_id,
    input  wire [15:0]              i_pl_frag_idx,
    input  wire                     i_pl_commit,

    /*
     * Our ack vector about round open - D, node k at [8k +: 8].
     * Registered; zero until that round has been held.
     */
    output reg  [63:0]              o_prev_ack,

    /*
     * Query B: the record for synsus_verdict_dma_writer.
     */
    input  wire [63:0]              i_qb_round_id,
    output wire                     o_qb_hit,
    output wire [7:0]               o_qb_present,      // the members, if the round is held
    output wire [8*16-1:0]          o_qb_frag_count,   // node k at [16k +: 16]
    // last_frag_ts: when the latest peer fragment of the queried round was
    // counted (4-byte stamp, synsus_packet.vh), 0 if none was. Its margin to the
    // boundary into R+D (x - settle into it with i_ack_open) is the margin
    // prop leaves (docs/rev104.md 4.4).
    output wire [31:0]              o_qb_last_frag_ts,
    input  wire [47:0]              i_ptp_tod,

    output wire [31:0]              o_late_count       // fragments for a round no longer counting
);

localparam integer DEPTH       = P_ROUND_DEPTH;
localparam integer CW          = $clog2(P_MAX_FRAGS + 1);   // a count's width
localparam [7:0]   NODE_MAX_MASK = (1 << P_NODE_MAX) - 1;
wire [7:0]   MEMBER_MASK = ((8'd1 << i_cfg_node_count[3:0]) - 8'd1) & NODE_MAX_MASK;
wire [2:0]   SELF        = i_cfg_node_id[2:0];

initial begin
    if (P_NODE_MAX < 2 || P_NODE_MAX > 8 || P_MAX_FRAGS < 1 || P_MAX_FRAGS > 128) begin
        $error("synsus_presence_tracker: P_NODE_MAX (%0d) must be 2..8 and P_MAX_FRAGS (%0d) 1..128 (instance %m)", P_NODE_MAX, P_MAX_FRAGS);
        $finish;
    end
    if (DEPTH < 2) begin
        $error("synsus_presence_tracker: P_ROUND_DEPTH (%0d) must be at least 2 - a round's ack is sent in the round after it (instance %m)", DEPTH);
        $finish;
    end
    if ((1 << SLOT_W) != DEPTH) begin
        $error("synsus_presence_tracker: P_ROUND_DEPTH (%0d) must be a power of two (instance %m)", DEPTH);
        $finish;
    end
end

// ---------------------------------------------------------------- the slots
// One entry per (slot, node), addressed as {slot, node}. Counts are CW bits:
// synsus_rx_engine refuses a frag_idx at or past the fragments-per-round setting
// (<= P_MAX_FRAGS), and synsus_tx_engine never sends more than that. A node at or past
// the node count never counts - synsus_rx_engine refuses its frames - so its
// entries stay zero; past P_NODE_MAX nothing is written at all, so synthesis
// keeps no flip-flop for them (until rev110p 8 bits for each of 8 nodes).
reg              slot_valid [0:DEPTH-1];
reg  [63:0]      slot_round [0:DEPTH-1];
reg  [CW-1:0]    count      [0:DEPTH*8-1];

integer init_i;
initial begin
    for (init_i = 0; init_i < DEPTH; init_i = init_i + 1) begin
        slot_valid[init_i] = 1'b0;
        slot_round[init_i] = 64'd0;
    end
    for (init_i = 0; init_i < DEPTH*8; init_i = init_i + 1) begin
        count[init_i]  = {CW{1'b0}};
    end
end

reg        open_valid_reg = 1'b0;
reg [63:0] open_round_reg = 64'd0;
wire [SLOT_W-1:0] open_slot = open_round_reg[SLOT_W-1:0];
wire [SLOT_W-1:0] new_slot  = i_open_round_id[SLOT_W-1:0];

// ---------------------------------------------------------------- fragments
reg  [7:0]  pl_node_reg  = 8'd0;
reg  [63:0] pl_round_reg = 64'd0;
reg  [15:0] pl_idx_reg   = 16'd0;

always @(posedge clk) begin
    if (i_pl_sof) begin
        pl_node_reg  <= i_pl_node_id;
        pl_round_reg <= i_pl_round_id;
        pl_idx_reg   <= i_pl_frag_idx;
    end
end

// A peer's fragment counts into its own round's slot while that round is one of
// the D newest (open - pl_round < D), or the round D back before our control
// frame's offset closes it (i_ack_open), the slot still holding it. With D = 1
// and the control frame at the round's start this is the open round alone.
wire [63:0]       pl_age   = open_round_reg - pl_round_reg;
wire [SLOT_W-1:0] pl_slot  = pl_round_reg[SLOT_W-1:0];
wire       pl_open  = open_valid_reg
                   && ((pl_age < {62'd0, i_cfg_pipe_depth})
                       || (i_ack_open && (pl_age == {62'd0, i_cfg_pipe_depth})))
                   && slot_valid[pl_slot] && (slot_round[pl_slot] == pl_round_reg);
wire [CW-1:0] pl_have = count[pl_slot*8 + pl_node_reg[2:0]];
// The next fragment in order, and only that one.
wire       pl_count = i_pl_commit && pl_open && (pl_idx_reg == {{(16-CW){1'b0}}, pl_have});
wire       pl_kept  = pl_node_reg < P_NODE_MAX;   // always, for a node the rx engine took
wire       pl_late  = i_pl_commit && !pl_open;

wire       self_open  = open_valid_reg && (i_local_round_id == open_round_reg);
wire       self_count = i_local_sent && self_open;
wire       self_late  = i_local_sent && !self_open;

// ---------------------------------------------------------------- counters
reg [31:0] late_count_reg     = 32'd0;

// ---------------------------------------------------------------- update
// ORDER MATTERS: an opening clears its slot after the counts are written, so a
// count for the round being evicted - four rounds old, which the open-round
// test already refuses - could never survive into the new one anyway. The
// open round moves at the same edge, so a fragment landing on the boundary
// cycle is counted into the round it belongs to, which is still the open one.
// when each round's latest peer fragment was counted
reg [29:0] slot_last_ns  [0:DEPTH-1];
reg        slot_last_any [0:DEPTH-1];
integer li;
initial for (li = 0; li < DEPTH; li = li + 1) begin
    slot_last_ns[li]  = 30'd0;
    slot_last_any[li] = 1'b0;
end

integer k;
always @(posedge clk) begin
    if (pl_count) begin
        if (pl_kept) count[pl_slot*8 + pl_node_reg[2:0]] <= pl_have + 1'b1;
        slot_last_ns[pl_slot]  <= i_ptp_tod[29:0];
        slot_last_any[pl_slot] <= 1'b1;
    end
    if (self_count && SELF < P_NODE_MAX)   // always (synsusd: the id is below the count)
        count[open_slot*8 + SELF] <= count[open_slot*8 + SELF] + 1'b1;
    late_count_reg <= late_count_reg + {31'd0, pl_late} + {31'd0, self_late};

    if (i_open) begin
        open_valid_reg       <= 1'b1;
        open_round_reg       <= i_open_round_id;
        slot_valid[new_slot] <= 1'b1;
        slot_round[new_slot] <= i_open_round_id;
        slot_last_any[new_slot] <= 1'b0;
        for (k = 0; k < P_NODE_MAX; k = k + 1)
            count[new_slot*8+k]  <= {CW{1'b0}};
    end

    if (rst) begin
        for (k = 0; k < DEPTH; k = k + 1) slot_valid[k] <= 1'b0;
        open_valid_reg     <= 1'b0;
        late_count_reg     <= 32'd0;
    end
end

// ---------------------------------------------------------------- our ack
// The round D before the open one: its counts are final once i_ack_open has
// fallen (at the boundary into the open round when the control frame leaves at
// the round's start), its last fragments due before then. Re-read every cycle rather
// than snapshotted at the boundary, so a fragment counted on the boundary cycle
// itself is in it - the same value query B will report for that round.
wire [63:0]       prev_round = open_round_reg - {62'd0, i_cfg_pipe_depth};
wire [SLOT_W-1:0] prev_slot  = prev_round[SLOT_W-1:0];
wire              prev_hit   = open_valid_reg && slot_valid[prev_slot] && (slot_round[prev_slot] == prev_round);

genvar ga;
generate
    for (ga = 0; ga < 8; ga = ga + 1) begin : g_ack
        if (ga < P_NODE_MAX) begin : g_kept
            always @(posedge clk) begin
                o_prev_ack[ga*8 +: 8] <= prev_hit ? {{(8-CW){1'b0}}, count[prev_slot*8 + ga]} : 8'd0;
                if (rst) o_prev_ack[ga*8 +: 8] <= 8'd0;
            end
        end else begin : g_none
            always @(posedge clk) o_prev_ack[ga*8 +: 8] <= 8'd0;
        end
    end
endgenerate

// ---------------------------------------------------------------- query B
wire [SLOT_W-1:0] qb_slot = i_qb_round_id[SLOT_W-1:0];
wire              qb_hit  = slot_valid[qb_slot] && (slot_round[qb_slot] == i_qb_round_id);
assign o_qb_hit = qb_hit;

genvar gn;
generate
    for (gn = 0; gn < 8; gn = gn + 1) begin : g_qb
        assign o_qb_present[gn] = qb_hit && MEMBER_MASK[gn];
        assign o_qb_frag_count[gn*16 +: 16] =
            (qb_hit && gn < P_NODE_MAX) ? {{(16-CW){1'b0}}, count[qb_slot*8 + gn]} : 16'd0;
    end
endgenerate

assign o_qb_last_frag_ts = (qb_hit && slot_last_any[qb_slot]) ? {2'b10, slot_last_ns[qb_slot]} : 32'd0;

assign o_late_count     = late_count_reg;

endmodule

`resetall
