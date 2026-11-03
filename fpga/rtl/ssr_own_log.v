`resetall
`timescale 1ns / 1ps
`default_nettype none
/*
 * ssr_own_log - which proposal-ring entries each round sent, for local delivery
 * (docs/local_delivery.md).
 *
 * WHY THE HOST NEEDS IT
 *   The NIC never writes a node's own fragments back to its host: they are in
 *   host memory already, in the proposal ring the NIC read them from. So the
 *   host delivers them from there, and must be told WHICH entries a decided
 *   round holds. frag_count[self] says how many; this module supplies where
 *   they start. Own fragments go out in ring order and every fragment of round
 *   R starts between R's boundary and R+1's (ssr_tx_engine numbers them from
 *   the boundary; the cutoff is a frame before the next one), so R's entries
 *   are one run:
 *
 *       own_first(R) .. own_first(R) + sent(R) - 1
 *
 *   and own_first(R+1) = own_first(R) + sent(R). A commit's frag_count[self]
 *   IS sent(R): a node commits a round only with a quorum of witnesses whose
 *   rows equal its own, and its own row counts every fragment it started
 *   (count_ack.md section 2). So a commit record needs only own_first.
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
 *   slot is streaming (its first beat leaves on the cycle ssr_tx_engine
 *   admits it). A flush moves the consumer to the producer and drops the
 *   slots, so NEXT follows it with no rule of its own.
 *
 * OWN_FIRST(R)
 *   NEXT, latched at R's boundary into slot R mod 4 (D <= 3, so a round's slot
 *   is overwritten at R+4's boundary, after R+D's decision: a commit takes
 *   its own_first from here when it is decided, ssr_verdict_dma_writer queues
 *   it with the round).
 *
 * THE EVENT'S ROUNDS
 *       HALT, an evaluation's (reasons 1-5)  about round H at H+D's deadline:
 *                                            U = H, the last sending round L = H+D
 *       HALT, a time fault (reason 6)        in the open round O: U = O-D, L = O
 *       LEAVE                                silent from B: U = B-D, L = B-1
 *       JOIN                                 none; own_first = NEXT, where the run starts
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
 */
module ssr_own_log #
(
    parameter integer SLOT_CNT_W = 8      // ssr_proposal_buffer's o_buf_slot_count
)
(
    input  wire                     clk,
    input  wire                     rst,
    // the proposal path
    input  wire [31:0]              i_consumer,        // ssr_proposal_dma_reader
    input  wire [SLOT_CNT_W-1:0]    i_committed,       // ssr_proposal_buffer: slots whole, not yet gone
    input  wire                     i_head_started,    // ... and the head one is on the wire
    // ssr_core's round boundary: the new round's id is on i_round_id that cycle
    input  wire                     i_round_start,
    input  wire [63:0]              i_round_id,
    input  wire [1:0]               i_cfg_pipe_depth,  // D
    input  wire                     i_hold,            // a halt or leave is waiting for its record
    // a commit, at its decision: own_first of the round
    input  wire [63:0]              i_commit_round_id,
    output wire [31:0]              o_commit_first,
    // an event, when its record is built
    input  wire [1:0]               i_event_kind,      // SSRV_KIND_*
    input  wire [7:0]               i_event_reason,
    input  wire [63:0]              i_event_round_id,
    // registered: valid the cycle after the event's fields are, which the
    // writer's settle wait covers (and keeps this arithmetic off its record path)
    output reg  [31:0]              o_event_first = 32'd0,
    output reg  [31:0]              o_event_counts = 32'd0,   // sent(U) in [31:24] .. sent(U+3) in [7:0]: record bytes 48..51
    output wire [31:0]              o_next
);

localparam [1:0] KIND_HALT  = 2'd1;
localparam [1:0] KIND_LEAVE = 2'd2;
localparam [1:0] KIND_JOIN  = 2'd3;
localparam [7:0] HALT_TIME_FAULT = 8'd6;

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

wire [63:0] d64 = {62'd0, i_cfg_pipe_depth};
reg  [63:0] u, l, r;
reg  [31:0] cnt;
reg  [31:0] ev_first, ev_counts;
reg  [1:0]  rs, rn;      // slots of r and r+1, two bits so r+1 wraps (in an index expression it would not)
integer k;
always @* begin
    case (i_event_kind)
        KIND_HALT: begin
            if (i_event_reason == HALT_TIME_FAULT) begin u = i_event_round_id - d64; l = i_event_round_id;       end
            else                                   begin u = i_event_round_id;       l = i_event_round_id + d64; end
        end
        KIND_LEAVE: begin u = i_event_round_id - d64; l = i_event_round_id - 64'd1; end
        default:    begin u = i_event_round_id;       l = i_event_round_id - 64'd1; end   // no rounds
    endcase
    ev_first  = (i_event_kind == KIND_JOIN) ? next_reg : first_reg[u[1:0]];
    ev_counts = 32'd0;
    for (k = 0; k < 4; k = k + 1) begin
        r  = u + k;
        rs = r[1:0];
        rn = rs + 2'd1;
        if (i_event_kind == KIND_JOIN || r > l)  cnt = 32'd0;
        else if (r == l)                         cnt = next_reg - first_reg[rs];
        else                                     cnt = first_reg[rn] - first_reg[rs];
        ev_counts[(3-k)*8 +: 8] = cnt[7:0];
    end
end

always @(posedge clk) begin
    o_event_first  <= ev_first;
    o_event_counts <= ev_counts;
end

endmodule

`resetall
