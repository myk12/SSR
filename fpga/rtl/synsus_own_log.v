`resetall
`timescale 1ns / 1ps
`default_nettype none
/*
 * synsus_own_log - which proposal-ring entries each round sent, for local delivery.
 *
 * WHY THE HOST NEEDS IT
 *   The NIC never writes a node's own fragments back to its host: they are in
 *   host memory already, in the proposal ring the NIC read them from. So the
 *   host delivers them from there, and must be told WHICH entries a decided
 *   round holds. frag_count[self] says how many; this module supplies where
 *   they start. Own fragments go out in ring order and every fragment of round
 *   R starts between R's boundary and R+1's (synsus_tx_engine numbers them from
 *   the boundary; the cutoff is a frame before the next one), so R's entries
 *   are one run:
 *
 *       own_first(R) .. own_first(R) + sent(R) - 1
 *
 *   and own_first(R+1) = own_first(R) + sent(R). A commit's frag_count[self]
 *   IS sent(R): a node commits a round only with a quorum of witnesses whose
 *   rows equal its own, and its own row counts every fragment it started.
 *   So a commit record needs only own_first.
 *
 *   A halt or a leave leaves up to D+1 rounds the node sent in but never
 *   judged itself; their outcome comes from the control plane later, and the
 *   host has to know each one's entries until then. The event's record says
 *   so: own_first of the first such round U and how many each of U..U+3 sent.
 *
 * NEXT
 *   The ring index of the next entry to start on the wire, from what the
 *   proposal path already counts: the reader's consumer (entries whole in the
 *   buffer), less the committed slots not yet gone, plus one while the head
 *   slot is streaming (its first beat leaves on the cycle synsus_tx_engine
 *   admits it). A flush moves the consumer to the producer and drops the
 *   slots, so NEXT follows it with no rule of its own.
 *
 * OWN_FIRST(R)
 *   NEXT, latched at R's boundary into slot R mod 4 (D <= 3, so a round's slot
 *   is overwritten at R+4's boundary, after R+D's decision: a commit takes
 *   its own_first from here when it is decided, synsus_verdict_dma_writer queues
 *   it with the round).
 *
 * THE EVENT'S ROUNDS
 *       HALT, an evaluation's (reasons 1-5)  about round H at H+D's deadline:
 *                                            U = H, the last sending round L = H+D
 *       HALT, a time fault (reason 6)        in the open round O: U = O-D, L = O
 *       LEAVE                                silent from B: U = B-D, L = B-1
 *       JOIN                                 none; own_first = own_first(E), where the run starts
 *   sent(r) = own_first(r+1) - own_first(r) for r < L, NEXT - own_first(L)
 *   for L, 0 past L. A round U+i the host has a commit for is simply known
 *   already (a time fault after O's deadline: O-D was committed).
 *
 *   A halt or leave freezes the latches (i_hold, from the writer: such an
 *   event is still queued) so that the slots U..L are still those rounds'
 *   when the record is built, however long it waits; nothing commits meanwhile
 *   (the core is halted, or stopped). The writer also waits a few cycles
 *   before it builds the event, for a fragment admitted on the halt's own
 *   cycle to reach NEXT.
 *
 *   A JOIN reads E's slot, not NEXT: by the time its record is built, E's
 *   first fragments may already have started (with the control frame
 *   mid-round they may start 16 ns into E). E's slot was latched at E's
 *   boundary, before any of them. No hold is pending then: the control plane
 *   reads a halt's or leave's record before it starts the activation.
 */
module synsus_own_log #
(
    parameter integer SLOT_CNT_W = 8      // synsus_proposal_buffer's o_buf_slot_count
)
(
    input  wire                     clk,
    input  wire                     rst,
    // the proposal path
    input  wire [31:0]              i_consumer,        // synsus_proposal_dma_reader
    input  wire [SLOT_CNT_W-1:0]    i_committed,       // synsus_proposal_buffer: slots whole, not yet gone
    input  wire                     i_head_started,    // ... and the head one is on the wire
    // synsus_core's round boundary: the new round's id is on i_round_id that cycle
    input  wire                     i_round_start,
    input  wire [63:0]              i_round_id,
    input  wire [1:0]               i_cfg_pipe_depth,  // D
    input  wire                     i_hold,            // a halt or leave is waiting for its record
    // a commit, at its decision: own_first of the round
    input  wire [63:0]              i_commit_round_id,
    output wire [31:0]              o_commit_first,
    // an event, when its record is built
    input  wire [1:0]               i_event_kind,      // SYNSUSV_KIND_*[1:0]
    input  wire [7:0]               i_event_reason,
    input  wire [63:0]              i_event_round_id,
    // registered: valid the cycle after the event's fields are, which the
    // writer's settle wait covers (and keeps this arithmetic off its record path)
    output reg  [31:0]              o_event_first = 32'd0,
    output reg  [31:0]              o_event_counts = 32'd0,   // sent(U) in [31:24] .. sent(U+3) in [7:0]: record bytes 48..51
    output wire [31:0]              o_next
);

`include "synsus_verdict.vh"

localparam [1:0] KIND_HALT  = SYNSUSV_KIND_HALT[1:0];
localparam [1:0] KIND_LEAVE = SYNSUSV_KIND_LEAVE[1:0];
localparam [7:0] HALT_TIME_FAULT = 8'd6;   // synsus_core's HALT_TIME_FAULT

reg [31:0] next_reg = 32'd0;
reg [31:0] first_reg [0:3];
integer fi;
initial for (fi = 0; fi < 4; fi = fi + 1) first_reg[fi] = 32'd0;

always @(posedge clk) begin
    next_reg <= i_consumer - {{(32-SLOT_CNT_W){1'b0}}, i_committed} + {31'd0, i_head_started};
    if (i_round_start && !i_hold)
        first_reg[i_round_id[1:0]] <= next_reg;
    if (rst)
        next_reg <= 32'd0;
end

assign o_next         = next_reg;
assign o_commit_first = first_reg[i_commit_round_id[1:0]];

// The rounds an event leaves open are U .. U+n (the table above): U = the
// event's round, or that less D for a time fault and a leave; n = D for a halt
// (both kinds), D-1 for a leave; none for a join, whose U is E. Only their
// slots (round mod 4) and each count's low byte are needed, so the arithmetic
// is 2 and 8 bits wide: U's slot is the round's low two bits less D modulo 4,
// which is U's own for every round id >= D (round ids count the PHC's time in
// rounds).
wire       ev_leave = (i_event_kind == KIND_LEAVE);
wire       ev_none  = (i_event_kind != KIND_HALT) && !ev_leave;
wire       ev_back  = ev_leave || (!ev_none && i_event_reason == HALT_TIME_FAULT);   // U = round - D
wire [1:0] u2       = i_event_round_id[1:0] - (ev_back ? i_cfg_pipe_depth : 2'd0);
wire [2:0] n        = {1'b0, i_cfg_pipe_depth} - (ev_leave ? 3'd1 : 3'd0);
reg  [7:0]  cnt;
reg  [31:0] ev_first, ev_counts;
reg  [1:0]  rs, rn;      // slots of U+k and U+k+1, two bits so they wrap (in an index expression they would not)
integer k;
always @* begin
    ev_first  = first_reg[u2];
    ev_counts = 32'd0;
    for (k = 0; k < 4; k = k + 1) begin
        rs = u2 + k;
        rn = rs + 2'd1;
        if (ev_none || k > n)  cnt = 8'd0;
        else if (k == n)       cnt = next_reg[7:0] - first_reg[rs][7:0];
        else                   cnt = first_reg[rn][7:0] - first_reg[rs][7:0];
        ev_counts[(3-k)*8 +: 8] = cnt;
    end
end

always @(posedge clk) begin
    o_event_first  <= ev_first;
    o_event_counts <= ev_counts;
end

endmodule

`resetall
