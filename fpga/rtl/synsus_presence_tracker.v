`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_presence_tracker - how many of each node's fragments we hold, per round.
 *
 * WHAT IT IS FOR
 *   Every node's control frame of round R+D (D = i_cfg_pipe_depth) carries an
 *   ACK VECTOR about round R: for each peer k, how many of k's fragments it
 *   holds, and for itself, how many it sent. This module keeps those counts
 *   and makes our vector from them. Its readers:
 *
 *     o_sent_ack    our vector about round open - D, as it goes on the wire
 *                   (OUR ACK VECTOR). synsus_tx_engine sends it in our control
 *                   frame, and synsus_rx_engine trusts a peer only if the
 *                   peer's vector equals it.
 *     o_self_row    the same counts as plain numbers, 0 outside the sound set:
 *                   synsus_core keeps it as our row of a halt record.
 *     query         the counts and last_frag_ts of round i_q_round_id, for the
 *                   verdict record (synsus_verdict_dma_writer).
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
 * WHEN A ROUND COUNTS
 *   Round R opens at its boundary (i_open). From then on:
 *     - our own fragments of R count while R is the open round: we send R's
 *       fragments only in R;
 *     - a peer's fragments of R count while R is one of the D newest rounds,
 *       and in R+D until i_ack_open falls at x - ack_freeze (x = our control
 *       frame's offset in the round): the last of them may still be in flight.
 *   Then R's counts are final. Three readers must see one value: our ack about
 *   R, which leaves at x in R+D; the peers' comparisons against it, in R+D's
 *   control period; and R's verdict record, written after R+D's deadline. A
 *   fragment of R stored later is not counted and goes to o_late_count.
 *
 *   synsus_rx_engine refuses, at its header, a payload frame of a round outside
 *   this window; what can still be late here is a frame taken just before the
 *   window closed whose last beat is stored just after it. The transmit cutoff
 *   (CFG_PAY_CUTOFF_NS) keeps that from happening; the counter shows if it did.
 *
 * THE FIRST CYCLE OF A ROUND
 *   i_open is synsus_core's registered round-start pulse. On the first cycle of
 *   round R+1 the core's round id and i_ack_open already describe R+1, while
 *   open_round_reg still names R and moves at the end of that cycle. A fragment
 *   stored on that cycle is judged against R, the round open until then. So
 *   i_ack_open is registered once here, to describe the same round as
 *   open_round_reg: taken directly, it would read R+1's "round R+1-D still
 *   counts" against R and count a fragment of R-D, whose ack left at x in R.
 *   The copy freezes the counts one cycle after the core's level falls, and
 *   our ack vector is one more cycle behind: both well inside the ack freeze.
 *
 * OUR ACK VECTOR
 *   Entry k of the vector on the wire is
 *       0               k outside our sound set (i_sound_set)
 *       count(k) + 1    k a member: its heartbeat (our control frame or its
 *                       own, always counted) plus its fragments we hold (for
 *                       ourselves: those we sent)
 *   so a member's entry is never 0, and two vectors are equal exactly when the
 *   two senders believe the same sound set AND hold the same counts of its
 *   members: the set needs no byte of its own. (With a plain 0 for "outside" a
 *   member that sent nothing would read like an excluded node, two different
 *   sets could match, and the recovery rule would no longer be safe.) Counts
 *   are at most P_MAX_FRAGS = 128, so count + 1 fits the byte.
 *
 *   The sound set is the one our evaluation of round cur - D - 1 left: that
 *   evaluation is at the deadline of the round before this one (deadline +
 *   settle < T, synsusd's derive_round), so the set does not move between the
 *   boundary and our control frame at x, nor before the deadline that closes
 *   the peers' control frames for this round; it moves at this round's
 *   evaluation, after the last reader. Both vectors are combinational from the
 *   counts' register and the set: synsus_rx_engine judges a frame against the
 *   value on its header beat, and another register would hand it the previous
 *   round's vector for a cycle after every boundary.
 *
 *   o_self_row is what synsus_core reads at its evaluation, still under the old
 *   set. What is committed is the same: synsus_verdict_dma_writer zeroes the
 *   query's counts by the set the decision was taken under. So records and
 *   registers keep plain counts.
 *
 * ROUND SLOTS
 *   P_ROUND_DEPTH slots, a power of two, indexed by the low bits of the round id;
 *   each holds the full id to tell a hit from a wrap. Opening a round clears its
 *   slot, which is the only eviction. Round R is read up to R+D and by the verdict
 *   writer after R+D's deadline, so the depth must exceed D: at least 4 slots, as
 *   CFG_PIPE_DEPTH reaches 3. More slots give a verdict held back by a slow PCIe
 *   more time to find its round.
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
     * From synsus_csr: our node id and D (CFG_PIPE_DEPTH, 1..3). Written while
     * the core is disabled, constant while it runs.
     */
    input  wire [7:0]               i_cfg_node_id,
    input  wire [1:0]               i_cfg_pipe_depth,
    // synsus_core's o_ack_open: high from a boundary until x - ack_freeze, while
    // round cur - D still counts. Never high with x at the ack freeze.
    input  wire                     i_ack_open,

    /*
     * A round begins: synsus_core's o_round_start_pulse and o_round_id. Pure
     * timing, not gated by the protocol, so the round a node joins in is open.
     */
    input  wire                     i_open,
    input  wire [63:0]              i_open_round_id,

    /*
     * One of our own fragments left: synsus_tx_engine's o_local_sent.
     */
    input  wire                     i_local_sent,
    input  wire [63:0]              i_local_round_id,

    /*
     * A peer's fragment: synsus_fragment_stage's o_staged says it was stored
     * whole, on the cycle after its last beat. Whose it is, which round and
     * which fragment are synsus_rx_engine's tag, which it holds from the
     * frame's sof until the next frame's: on the o_staged cycle it still names
     * this frame, so it is read there, as the stage reads it.
     */
    input  wire [7:0]               i_pl_node_id,
    input  wire [63:0]              i_pl_round_id,
    input  wire [15:0]              i_pl_frag_idx,
    input  wire                     i_pl_commit,

    /*
     * Our ack vector about round open - D, node k at [8k +: 8] (OUR ACK
     * VECTOR), under synsus_core's sound set in force. The counts are zero
     * until that round has been held.
     */
    input  wire [7:0]               i_sound_set,
    output wire [63:0]              o_sent_ack,
    output wire [63:0]              o_self_row,

    /*
     * The query: the counts of a round for synsus_verdict_dma_writer, all 0
     * for a round not held.
     */
    input  wire [63:0]              i_q_round_id,
    output wire [8*16-1:0]          o_q_frag_count,    // node k at [16k +: 16]
    // When the latest peer fragment of the round was counted, as a 4-byte
    // stamp (synsus_packet.vh), 0 if none was. Its margin to the ack freeze is
    // what the configured prop leaves.
    output wire [31:0]              o_q_last_frag_ts,
    input  wire [47:0]              i_ptp_tod,

    output wire [31:0]              o_late_count       // fragments for a round no longer counting
);

localparam integer DEPTH = P_ROUND_DEPTH;
localparam integer CW    = $clog2(P_MAX_FRAGS + 1);   // a count's width
wire [2:0] self_id = i_cfg_node_id[2:0];

initial begin
    if (P_NODE_MAX < 2 || P_NODE_MAX > 8 || P_MAX_FRAGS < 1 || P_MAX_FRAGS > 128) begin
        $error("synsus_presence_tracker: P_NODE_MAX (%0d) must be 2..8 and P_MAX_FRAGS (%0d) 1..128 (instance %m)", P_NODE_MAX, P_MAX_FRAGS);
        $finish;
    end
    if (DEPTH < 4) begin
        $error("synsus_presence_tracker: P_ROUND_DEPTH (%0d) must be at least 4 - CFG_PIPE_DEPTH reaches 3 and round R is read in R+3 (instance %m)", DEPTH);
        $finish;
    end
    if ((1 << SLOT_W) != DEPTH) begin
        $error("synsus_presence_tracker: P_ROUND_DEPTH (%0d) must be a power of two (instance %m)", DEPTH);
        $finish;
    end
end

// ---------------------------------------------------------------- the slots
// Counts are addressed as {slot, node} and are CW bits: synsus_rx_engine refuses
// a frag_idx at or past the fragments-per-round setting (<= P_MAX_FRAGS), and
// synsus_tx_engine never sends more than that. A node at or past the node count
// never counts - synsus_rx_engine refuses its frames - so its entries stay zero;
// past P_NODE_MAX nothing is written at all, so synthesis keeps no flip-flop for
// them. slot_last_ts is the round's last_frag_ts, 0 until a peer fragment counts.
reg              slot_valid   [0:DEPTH-1];
reg  [63:0]      slot_round   [0:DEPTH-1];
reg  [31:0]      slot_last_ts [0:DEPTH-1];
reg  [CW-1:0]    count        [0:DEPTH*8-1];

integer init_i;
initial begin
    for (init_i = 0; init_i < DEPTH; init_i = init_i + 1) begin
        slot_valid[init_i]   = 1'b0;
        slot_round[init_i]   = 64'd0;
        slot_last_ts[init_i] = 32'd0;
    end
    for (init_i = 0; init_i < DEPTH*8; init_i = init_i + 1)
        count[init_i] = {CW{1'b0}};
end

reg        open_valid_reg = 1'b0;
reg [63:0] open_round_reg = 64'd0;
reg        ack_open_reg   = 1'b0;    // i_ack_open, describing open_round_reg's round
wire [SLOT_W-1:0] open_slot = open_round_reg[SLOT_W-1:0];
wire [SLOT_W-1:0] new_slot  = i_open_round_id[SLOT_W-1:0];

// ---------------------------------------------------------------- fragments
// A peer's fragment counts into its own round's slot while that round is one of
// the D newest (open - pl_round < D), or D back while ack_open_reg is high, the
// slot still holding it. With D = 1 and x at the ack freeze this is the open
// round alone.
wire [63:0]       pl_age   = open_round_reg - i_pl_round_id;
wire [SLOT_W-1:0] pl_slot  = i_pl_round_id[SLOT_W-1:0];
wire       pl_open  = open_valid_reg
                   && ((pl_age < {62'd0, i_cfg_pipe_depth})
                       || (ack_open_reg && (pl_age == {62'd0, i_cfg_pipe_depth})))
                   && slot_valid[pl_slot] && (slot_round[pl_slot] == i_pl_round_id);
wire [CW-1:0] pl_have = count[pl_slot*8 + i_pl_node_id[2:0]];
// The next fragment in order, and only that one.
wire       pl_count = i_pl_commit && pl_open && (i_pl_frag_idx == {{(16-CW){1'b0}}, pl_have});
wire       pl_kept  = i_pl_node_id < P_NODE_MAX;   // always, for a node the rx engine took
wire       pl_late  = i_pl_commit && !pl_open;

wire       self_open  = open_valid_reg && (i_local_round_id == open_round_reg);
wire       self_count = i_local_sent && self_open;
wire       self_late  = i_local_sent && !self_open;

reg [31:0] late_count_reg = 32'd0;

// ---------------------------------------------------------------- update
// Opening round R+1 clears the slot of round R+1-DEPTH, after the counts are
// written (the later assignment wins). Nothing is lost: against open R that
// round is DEPTH-1 >= D old, and ack_open_reg is low on this cycle (it still
// describes R's end), so the age test has refused it.
integer k;
always @(posedge clk) begin
    ack_open_reg <= i_ack_open;

    if (pl_count) begin
        if (pl_kept) count[pl_slot*8 + i_pl_node_id[2:0]] <= pl_have + 1'b1;
        slot_last_ts[pl_slot] <= {2'b10, i_ptp_tod[29:0]};
    end
    if (self_count && self_id < P_NODE_MAX)   // always (synsusd: the id is below the count)
        count[open_slot*8 + self_id] <= count[open_slot*8 + self_id] + 1'b1;
    late_count_reg <= late_count_reg + {31'd0, pl_late} + {31'd0, self_late};

    if (i_open) begin
        open_valid_reg         <= 1'b1;
        open_round_reg         <= i_open_round_id;
        slot_valid[new_slot]   <= 1'b1;
        slot_round[new_slot]   <= i_open_round_id;
        slot_last_ts[new_slot] <= 32'd0;
        for (k = 0; k < P_NODE_MAX; k = k + 1)
            count[new_slot*8+k] <= {CW{1'b0}};
    end

    if (rst) begin
        for (k = 0; k < DEPTH; k = k + 1) slot_valid[k] <= 1'b0;
        open_valid_reg <= 1'b0;
        ack_open_reg   <= 1'b0;
        late_count_reg <= 32'd0;
    end
end

// ---------------------------------------------------------------- our ack
// The counts of round open - D, read again every cycle rather than captured at
// the boundary: it keeps counting into the open round until the ack freeze,
// and a fragment counted on the boundary cycle is in it. So it carries the
// value the query reports for that round. Registered here; the sound set is
// applied after the register (OUR ACK VECTOR).
wire [63:0]       prev_round = open_round_reg - {62'd0, i_cfg_pipe_depth};
wire [SLOT_W-1:0] prev_slot  = prev_round[SLOT_W-1:0];
wire              prev_hit   = open_valid_reg && slot_valid[prev_slot] && (slot_round[prev_slot] == prev_round);

reg [63:0] prev_counts_reg = 64'd0;

genvar ga;
generate
    for (ga = 0; ga < 8; ga = ga + 1) begin : g_ack
        if (ga < P_NODE_MAX) begin : g_kept
            always @(posedge clk) begin
                prev_counts_reg[ga*8 +: 8] <= prev_hit ? {{(8-CW){1'b0}}, count[prev_slot*8 + ga]} : 8'd0;
                if (rst) prev_counts_reg[ga*8 +: 8] <= 8'd0;
            end
        end else begin : g_none
            always @(posedge clk) prev_counts_reg[ga*8 +: 8] <= 8'd0;
        end
        assign o_self_row[ga*8 +: 8] = i_sound_set[ga] ? prev_counts_reg[ga*8 +: 8]        : 8'd0;
        assign o_sent_ack[ga*8 +: 8] = i_sound_set[ga] ? prev_counts_reg[ga*8 +: 8] + 8'd1 : 8'd0;
    end
endgenerate

// ---------------------------------------------------------------- the query
wire [SLOT_W-1:0] q_slot = i_q_round_id[SLOT_W-1:0];
wire              q_hit  = slot_valid[q_slot] && (slot_round[q_slot] == i_q_round_id);

genvar gn;
generate
    for (gn = 0; gn < 8; gn = gn + 1) begin : g_q
        assign o_q_frag_count[gn*16 +: 16] =
            (q_hit && gn < P_NODE_MAX) ? {{(16-CW){1'b0}}, count[q_slot*8 + gn]} : 16'd0;
    end
endgenerate

assign o_q_last_frag_ts = q_hit ? slot_last_ts[q_slot] : 32'd0;
assign o_late_count     = late_count_reg;

endmodule

`resetall
