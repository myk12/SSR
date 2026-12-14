`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_verdict_dma_writer - tells the host a round is decided, once its pages are.
 *
 * WHAT IT DOES
 *   When synsus_core commits a round, wait until every payload page of that
 *   round has been written to host memory, then write one 64-byte record
 *   (synsus_verdict.vh) saying which of those pages the host may read. The
 *   core's other state changes (halt, leave, join) go into the same ring, in
 *   order, as records of their own kind.
 *
 * THE FENCE
 *   The pages went to the host as they arrived, up to D rounds and a control
 *   period before the decision (round R is decided at round R+D's control
 *   deadline). The record is the host's permission to read them, so it must
 *   not land before the last of them.
 *
 *   PCIe delivers posted writes in the order the NIC sends them (Corundum's
 *   write engine sets no relaxed ordering), so what matters is the order in
 *   which they leave the NIC, and that is not the order they were issued in:
 *   the pages go on the app's data DMA, the record on its control DMA, and the
 *   two engines meet at a mux that serves control first. A page whose
 *   descriptor still waits in the data engine would be overtaken by the
 *   record. A write's status comes back only once its last TLP has been handed
 *   to the PCIe core. So the record's descriptor is not issued until
 *   synsus_fragment_dma_writer reports the round's unit idle - every frame of
 *   R mod UNIT_COUNT staged so far has completed. Then every page of R has
 *   left before the record, and lands before it. That is the fence, and it is
 *   the only reason this module has a state machine at all.
 *
 *   Once the fence is open, the control DMA's priority keeps the record from
 *   waiting behind the NIC's own packet writes. The control DMA has its own
 *   RAM read port and its own status stream, so the record needs no ram_sel of
 *   its own and its tag is free of synsus_fragment_dma_writer's.
 *
 * THE COUNTS ARE TAKEN AT THE DECISION
 *   A commit's per-node counts and last_frag_ts are read from
 *   synsus_presence_tracker on the commit's cycle and queued with it. They are
 *   final by then (they froze at x - ack_freeze in R+D, before the deadline),
 *   and the tracker still holds R (it drops R when R + P_ROUND_DEPTH opens, and
 *   D < P_ROUND_DEPTH). Read at the fence instead, they could already be gone:
 *   a record held back by the queue or a slow fence until R + P_ROUND_DEPTH
 *   opened would carry zeros instead of the decision. landed_ts is the
 *   exception: it is read at the fence, because only then is it complete.
 *
 * THE RECORD IS A REGISTER, NOT A RAM
 *   The DMA write engine fetches its bytes from a RAM through a segmented read
 *   port. The record is one beat, so instead of a RAM this module answers that
 *   port itself from a 512-bit register. A RAM segment is one 64-byte beat
 *   (512 bits on the AU200), so the record is exactly one segment: a read
 *   command on any segment returns the whole record, whatever address it
 *   names. The descriptor always says ram_addr 0, len 64, so the engine only
 *   ever asks segment 0 of row 0. One record is in flight at a time and the
 *   register is not overwritten until its completion arrives, so the engine
 *   can read it whenever it likes.
 *
 * ONE AT A TIME
 *   A verdict is 64 bytes once per round; there is nothing to pipeline. The
 *   verdicts wait in a small queue while the one ahead is fenced and written,
 *   which covers a burst of decisions arriving while PCIe is slow. If even the
 *   queue fills, a verdict is dropped and counted (o_overflow_count). A
 *   dropped verdict never gets a seq, so seq stays contiguous: the host sees
 *   the loss as a gap in the commits' round_id.
 *
 * WHERE THE RECORD GOES
 *   ring_base + (seq mod 2^P_HOST_DEPTH_LOG2) * 64. seq is this module's record
 *   counter, in the record as well, so the host can tell a fresh entry from
 *   the one it read last time round the ring. The driver aligns the ring to its
 *   size, so the sum is the base's high bits next to seq's low ones: no adder.
 *
 * EVENTS
 *   An event has no pages, so it waits for no fence; it waits EVENT_SETTLE
 *   cycles instead, for synsus_own_log (below). A halt or a leave in the queue
 *   holds synsus_own_log's latches (o_hold) until its record has been built
 *   from them.
 *
 * COMPLETIONS
 *   This module is the only client of the control DMA's write port, so every
 *   status on it is the record in flight's, and Corundum's write engine never
 *   reports an error (dma_if_pcie_wr's status error is the constant 0). So a
 *   status completes the record, with no tag compare and no error count.
 */

module synsus_verdict_dma_writer #
(
    parameter integer DMA_ADDR_WIDTH     = 64,
    parameter integer DMA_LEN_WIDTH      = 16,
    parameter integer DMA_TAG_WIDTH      = 13,
    parameter integer RAM_SEL_WIDTH      = 1,
    parameter integer RAM_ADDR_WIDTH     = 17,
    parameter integer RAM_SEG_COUNT      = 2,
    parameter integer RAM_SEG_DATA_WIDTH = 512,
    parameter integer RAM_SEG_ADDR_WIDTH = RAM_ADDR_WIDTH - $clog2(RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH/8),

    // The descriptor's ram_sel. The control DMA's RAM read port reaches only
    // this module, so nothing routes on it.
    parameter [RAM_SEL_WIDTH-1:0] P_RAM_SEL = 0,
    // The one tag every record carries, on the control DMA's own status
    // stream, where nothing else of ours reports.
    parameter [DMA_TAG_WIDTH-1:0] P_TAG   = 0,

    // synsus_fragment_dma_writer's UNIT_COUNT: the fence is per R mod UNIT_COUNT.
    parameter integer UNIT_COUNT         = 4,
    // log2 of the host's verdict ring, in records.
    parameter integer P_HOST_DEPTH_LOG2  = 8,
    // Verdicts waiting for their turn. Power of two.
    parameter integer QUEUE_DEPTH        = 4,
    // 0: decide_ts and last_ctrl_ts read 0, and the queue's two stamp columns
    // are not built.
    parameter integer P_STAMPS           = 1,

    parameter integer UNIT_SEL_W         = (UNIT_COUNT > 1) ? $clog2(UNIT_COUNT) : 1
)
(
    input  wire                             clk,
    input  wire                             rst,

    input  wire                             i_enable,
    input  wire [DMA_ADDR_WIDTH-1:0]        i_ring_base,

    /*
     * From synsus_csr (0x040): the record's node_count and self_index fields.
     */
    input  wire [7:0]                       i_cfg_node_id,
    input  wire [7:0]                       i_cfg_node_count,

    /*
     * The PHC, {sec[15:0], ns[31:0]}: stamped into the record as the moment
     * the decision was queued, i.e. when synsus_core committed. A latency probe.
     */
    input  wire [47:0]                      i_ptp_tod,

    /*
     * From synsus_core: the decision. i_commit_set is the sound set it left in
     * force.
     */
    input  wire                             i_commit_valid,
    input  wire [63:0]                      i_commit_round_id,
    input  wire [7:0]                       i_commit_set,
    // The sound set the decision was taken under (synsus_core o_commit_used_set),
    // the one our ack vector about the round was zeroed by before it was sent:
    // the record's frag_count[k] is the tracker's count only for k in it, 0 for
    // a node dropped before this round. So what is committed is exactly the
    // vector we sent, which every witness sent too, in plain counts (the wire's
    // count + 1 / bottom encoding is not the host's business).
    input  wire [7:0]                       i_commit_used_set,
    input  wire [31:0]                      i_commit_last_ctrl_ts,   // synsus_core's last_ctrl_ts, a stamp
    /*
     * From synsus_core: its other state changes (halt, leave, join), never on a
     * commit's cycle. Queued with the commits, in order, and written as a
     * record of their kind (synsus_verdict.vh): no pages, so no fence.
     */
    input  wire                             i_event_valid,
    input  wire [1:0]                       i_event_kind,
    input  wire [7:0]                       i_event_reason,
    input  wire [63:0]                      i_event_round_id,
    input  wire [31:0]                      i_event_run_id,
    input  wire [7:0]                       i_event_set,
    input  wire [7:0]                       i_event_witness,
    input  wire [7:0]                       i_event_used_set,
    input  wire [63:0]                      i_event_row,
    input  wire [31:0]                      i_run_id,
    /*
     * Local delivery (synsus_own_log): a commit's own_first, taken with the
     * decision; an event's own_first and the counts of the rounds it leaves
     * unjudged, for the head event (o_head_*), valid once the head has waited
     * EVENT_SETTLE cycles. o_hold: a halt or leave is queued, so synsus_own_log
     * keeps its latches as they are until its record is built.
     */
    input  wire [31:0]                      i_commit_own_first,
    input  wire [31:0]                      i_event_own_first,
    input  wire [31:0]                      i_event_own_counts,
    output wire [1:0]                       o_head_kind,
    output wire [7:0]                       o_head_reason,
    output wire [63:0]                      o_head_round_id,
    output wire                             o_hold,

    /*
     * The fence, from synsus_fragment_dma_writer, and its landed_ts for the
     * head round (o_head_round_id): complete when the fence is open, which is
     * when it is read.
     */
    input  wire [UNIT_COUNT-1:0]            i_unit_idle,
    input  wire [31:0]                      i_landed_ts,

    /*
     * synsus_presence_tracker's query, for the round being committed this
     * cycle: the prefix per node, and the latest peer fragment counted.
     */
    output wire [63:0]                      o_q_round_id,
    input  wire [8*16-1:0]                  i_q_frag_count,
    input  wire [31:0]                      i_q_last_frag_ts,

    /*
     * DMA write descriptor out, completion in.
     */
    output wire [DMA_ADDR_WIDTH-1:0]        m_axis_dma_write_desc_dma_addr,
    output wire [RAM_SEL_WIDTH-1:0]         m_axis_dma_write_desc_ram_sel,
    output wire [RAM_ADDR_WIDTH-1:0]        m_axis_dma_write_desc_ram_addr,
    output wire [DMA_LEN_WIDTH-1:0]         m_axis_dma_write_desc_len,
    output wire [DMA_TAG_WIDTH-1:0]         m_axis_dma_write_desc_tag,
    output wire                             m_axis_dma_write_desc_valid,
    input  wire                             m_axis_dma_write_desc_ready,

    input  wire                             s_axis_dma_write_desc_status_valid,

    /*
     * The engine's read port, answered from the record register.
     */
    input  wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0]  dma_ram_rd_cmd_addr,
    input  wire [RAM_SEG_COUNT-1:0]                     dma_ram_rd_cmd_valid,
    output wire [RAM_SEG_COUNT-1:0]                     dma_ram_rd_cmd_ready,
    output wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0]  dma_ram_rd_resp_data,
    output wire [RAM_SEG_COUNT-1:0]                     dma_ram_rd_resp_valid,
    input  wire [RAM_SEG_COUNT-1:0]                     dma_ram_rd_resp_ready,

    output wire [63:0]                      o_seq,             // records written so far
    output wire [31:0]                      o_overflow_count   // verdicts dropped, queue full
);

`include "synsus_verdict.vh"

localparam integer RECORD_BITS = SYNSUSV_RECORD_BYTES * 8;
localparam integer QW = (QUEUE_DEPTH > 1) ? $clog2(QUEUE_DEPTH) : 1;

localparam [1:0] KIND_COMMIT = SYNSUSV_KIND_COMMIT[1:0];
localparam [1:0] KIND_HALT   = SYNSUSV_KIND_HALT[1:0];
localparam [1:0] KIND_LEAVE  = SYNSUSV_KIND_LEAVE[1:0];

initial begin
    if (RAM_SEG_DATA_WIDTH != RECORD_BITS) begin
        $error("synsus_verdict_dma_writer: the record is one RAM segment, so RAM_SEG_DATA_WIDTH (%0d) must be %0d (instance %m)",
               RAM_SEG_DATA_WIDTH, RECORD_BITS);
        $finish;
    end
    if ((1 << QW) != QUEUE_DEPTH) begin
        $error("synsus_verdict_dma_writer: QUEUE_DEPTH (%0d) must be a power of two (instance %m)", QUEUE_DEPTH);
        $finish;
    end
end

function [15:0] be16(input [15:0] v); be16 = {v[7:0], v[15:8]}; endfunction
function [31:0] be32(input [31:0] v);
    be32 = {v[7:0], v[15:8], v[23:16], v[31:24]};
endfunction
function [63:0] be64(input [63:0] v);
    be64 = {v[7:0], v[15:8], v[23:16], v[31:24],
            v[39:32], v[47:40], v[55:48], v[63:56]};
endfunction

// ---------------------------------------------------------------- the queue
// One row per verdict. Columns used by one kind only are 0 for the other.
reg [63:0]  q_round  [0:QUEUE_DEPTH-1];
reg [7:0]   q_set    [0:QUEUE_DEPTH-1];
reg [7:0]   q_used   [0:QUEUE_DEPTH-1];
reg [31:0]  q_run    [0:QUEUE_DEPTH-1];
reg [47:0]  q_tod    [0:QUEUE_DEPTH-1];
reg [1:0]   q_kind   [0:QUEUE_DEPTH-1];
reg [7:0]   q_reason [0:QUEUE_DEPTH-1];
reg [7:0]   q_wit    [0:QUEUE_DEPTH-1];   // an event's witnesses
reg [127:0] q_cnt    [0:QUEUE_DEPTH-1];   // frag_count[k] at [16k +: 16], as the record has it
reg [31:0]  q_own    [0:QUEUE_DEPTH-1];   // a commit's own_first
reg [31:0]  q_lfrag  [0:QUEUE_DEPTH-1];   // a commit's last_frag_ts
reg [31:0]  q_ctrl   [0:QUEUE_DEPTH-1];   // a commit's last_ctrl_ts
reg [QW:0]  q_wr_reg = 0, q_rd_reg = 0;   // one extra bit tells full from empty

wire [QW:0] q_count = q_wr_reg - q_rd_reg;
wire        q_empty = (q_count == 0);
wire        q_full  = q_count[QW];

// A commit and an event never come on one cycle (synsus_core's contract).
wire in_valid = i_commit_valid || i_event_valid;
wire q_push = in_valid && !q_full;
wire q_drop = in_valid &&  q_full;

// The tracker is asked about the round being committed, on its cycle.
assign o_q_round_id = i_commit_round_id;

// The counts a row keeps. A commit's are the tracker's, zeroed outside the set
// it was decided under: the vector we sent, in plain counts. A halt's are its
// own row the same way (synsus_presence_tracker's o_self_row, frozen by
// synsus_core; the control plane's recovery reads it). Other events have none.
reg [127:0] in_cnt;
integer ck;
always @* begin
    for (ck = 0; ck < SYNSUSV_MAX_NODES; ck = ck + 1)
        in_cnt[ck*16 +: 16] =
            i_event_valid ? ((i_event_kind == KIND_HALT) ? {8'd0, i_event_row[ck*8 +: 8]} : 16'd0)
                          : (i_commit_used_set[ck] ? i_q_frag_count[ck*16 +: 16] : 16'd0);
end

wire [QW-1:0] head  = q_rd_reg[QW-1:0];
wire [63:0] head_round  = q_round[head];
wire [7:0]  head_set    = q_set[head];
wire [7:0]  head_used   = q_used[head];
wire [31:0] head_run    = q_run[head];
wire [47:0] head_tod    = q_tod[head];
wire [1:0]  head_kind   = q_kind[head];
wire [7:0]  head_reason = q_reason[head];
wire [7:0]  head_wit    = q_wit[head];
wire [127:0] head_cnt   = q_cnt[head];
wire [31:0] head_own    = q_own[head];
wire [31:0] head_lfrag  = q_lfrag[head];
wire [31:0] head_ctrl   = q_ctrl[head];
wire        head_event  = (head_kind != KIND_COMMIT);

// Local delivery: the head event's rounds go to synsus_own_log, and a halt or
// leave holds its latches from the cycle it is pushed until its record is built.
// EVENT_SETTLE: a fragment admitted on the event's own cycle shows in
// synsus_proposal_buffer's o_head_started one cycle later, in synsus_own_log's
// NEXT two cycles later and in its registered event outputs three; 8 leaves
// margin.
localparam integer EVENT_SETTLE = 8;
reg  [3:0]  settle_reg   = 4'd0;
reg  [QW:0] hold_cnt_reg = 0;
wire push_hold = q_push && i_event_valid && (i_event_kind == KIND_HALT || i_event_kind == KIND_LEAVE);
wire head_hold = (head_kind == KIND_HALT || head_kind == KIND_LEAVE);
assign o_head_kind     = head_kind;
assign o_head_reason   = head_reason;
assign o_head_round_id = head_round;
assign o_hold          = (hold_cnt_reg != 0) || push_hold;

// ---------------------------------------------------------------- the FSM
localparam [1:0] S_IDLE  = 2'd0,   // nothing queued, or disabled
                 S_FENCE = 2'd1,   // head waits for its round's pages
                 S_DESC  = 2'd2,   // descriptor offered to the engine
                 S_WAIT  = 2'd3;   // descriptor taken; waiting for its completion

reg [1:0]  state_reg = S_IDLE;
reg [63:0] seq_reg   = 64'd0;

wire [UNIT_SEL_W-1:0] head_unit = head_round[UNIT_SEL_W-1:0];
// An event has no pages: its fence is the settle wait.
wire fence_open = head_event ? (settle_reg == 4'd0) : i_unit_idle[head_unit];
wire build      = (state_reg == S_FENCE) && fence_open;   // the record is composed this cycle
wire pop_hold   = build && head_hold;

// A commit's present_set: every member (synsus_verdict.vh).
wire [7:0] member_mask = (8'd1 << i_cfg_node_count[3:0]) - 8'd1;

// ---------------------------------------------------------------- the record
reg [RECORD_BITS-1:0] record_reg = {RECORD_BITS{1'b0}};

// Composed from the head and, for a commit, the fragment writer's landed_ts,
// as one flat vector, byte k at [k*8 +: 8]. Big-endian inside each multi-byte
// field.
reg [RECORD_BITS-1:0] record_next;
integer rk;
always @* begin
    record_next = {RECORD_BITS{1'b0}};
    record_next[SYNSUSV_OFF_ROUND_ID*8    +: 64] = be64(head_round);
    record_next[SYNSUSV_OFF_SEQ*8         +: 64] = be64(seq_reg);
    record_next[SYNSUSV_OFF_RUN_ID*8      +: 32] = be32(head_run);
    record_next[SYNSUSV_OFF_COMMIT_SET*8  +: 8]  = head_set;
    record_next[SYNSUSV_OFF_PRESENT_SET*8 +: 8]  = head_event ? head_wit : member_mask;
    record_next[SYNSUSV_OFF_KIND*8        +: 8]  = {6'd0, head_kind};
    record_next[SYNSUSV_OFF_REASON*8      +: 8]  = head_reason;
    record_next[SYNSUSV_OFF_USED_SET*8    +: 8]  = head_used;
    record_next[SYNSUSV_OFF_NODE_COUNT*8  +: 8]  = i_cfg_node_count;
    record_next[SYNSUSV_OFF_SELF_INDEX*8  +: 8]  = i_cfg_node_id;
    record_next[SYNSUSV_OFF_OWN_FIRST*8    +: 32] = be32(head_event ? i_event_own_first : head_own);
    record_next[SYNSUSV_OFF_DECIDE_TS*8    +: 32] = P_STAMPS ? be32({2'b10, head_tod[29:0]}) : 32'd0;
    // an event's 48..51: sent(U) .. sent(U+3), one byte each (synsus_verdict.vh)
    record_next[SYNSUSV_OFF_LANDED_TS*8    +: 32] = head_event ? be32(i_event_own_counts) : be32(i_landed_ts);
    record_next[SYNSUSV_OFF_LAST_FRAG_TS*8 +: 32] = be32(head_lfrag);
    record_next[SYNSUSV_OFF_LAST_CTRL_TS*8 +: 32] = P_STAMPS ? be32(head_ctrl) : 32'd0;
    for (rk = 0; rk < SYNSUSV_MAX_NODES; rk = rk + 1)
        record_next[(SYNSUSV_OFF_FRAG_COUNTS + 2*rk)*8 +: 16] = be16(head_cnt[rk*16 +: 16]);
end

// ---------------------------------------------------------------- descriptor
reg                      desc_valid_reg = 1'b0;
reg [DMA_ADDR_WIDTH-1:0] desc_addr_reg  = {DMA_ADDR_WIDTH{1'b0}};

assign m_axis_dma_write_desc_dma_addr = desc_addr_reg;
assign m_axis_dma_write_desc_ram_sel  = P_RAM_SEL;
assign m_axis_dma_write_desc_ram_addr = {RAM_ADDR_WIDTH{1'b0}};
assign m_axis_dma_write_desc_len      = SYNSUSV_RECORD_BYTES[DMA_LEN_WIDTH-1:0];
assign m_axis_dma_write_desc_tag      = P_TAG;
assign m_axis_dma_write_desc_valid    = desc_valid_reg;

wire desc_taken = desc_valid_reg && m_axis_dma_write_desc_ready;

wire cpl_hit = s_axis_dma_write_desc_status_valid;

wire [DMA_ADDR_WIDTH-1:0] ring_addr =
    {i_ring_base[DMA_ADDR_WIDTH-1:P_HOST_DEPTH_LOG2+6], seq_reg[P_HOST_DEPTH_LOG2-1:0], 6'd0};

reg [31:0] overflow_count_reg = 32'd0;

// ---------------------------------------------------------------- sequential
always @(posedge clk) begin
    if (q_push) begin
        q_round[q_wr_reg[QW-1:0]]  <= i_event_valid ? i_event_round_id : i_commit_round_id;
        q_set[q_wr_reg[QW-1:0]]    <= i_event_valid ? i_event_set      : i_commit_set;
        q_used[q_wr_reg[QW-1:0]]   <= i_event_valid ? i_event_used_set : i_commit_used_set;
        q_run[q_wr_reg[QW-1:0]]    <= i_event_valid ? i_event_run_id   : i_run_id;
        q_tod[q_wr_reg[QW-1:0]]    <= i_ptp_tod;
        q_kind[q_wr_reg[QW-1:0]]   <= i_event_valid ? i_event_kind     : KIND_COMMIT;
        q_reason[q_wr_reg[QW-1:0]] <= i_event_valid ? i_event_reason   : 8'd0;
        q_wit[q_wr_reg[QW-1:0]]    <= i_event_valid ? i_event_witness  : 8'd0;
        q_cnt[q_wr_reg[QW-1:0]]    <= in_cnt;
        q_own[q_wr_reg[QW-1:0]]    <= i_event_valid ? 32'd0 : i_commit_own_first;
        q_lfrag[q_wr_reg[QW-1:0]]  <= i_event_valid ? 32'd0 : i_q_last_frag_ts;
        q_ctrl[q_wr_reg[QW-1:0]]   <= i_event_valid ? 32'd0 : i_commit_last_ctrl_ts;
        q_wr_reg <= q_wr_reg + 1;
    end
    if (q_drop) overflow_count_reg <= overflow_count_reg + 32'd1;
    hold_cnt_reg <= hold_cnt_reg + push_hold - pop_hold;

    case (state_reg)
        S_IDLE: begin
            if (!q_empty && i_enable) state_reg <= S_FENCE;
            settle_reg <= EVENT_SETTLE[3:0];
        end

        S_FENCE: begin
            if (settle_reg != 4'd0) settle_reg <= settle_reg - 4'd1;
            if (fence_open) begin
                record_reg     <= record_next;
                desc_addr_reg  <= ring_addr;
                desc_valid_reg <= 1'b1;
                state_reg <= S_DESC;
            end
        end

        S_DESC: begin
            if (desc_taken) begin
                desc_valid_reg <= 1'b0;
                state_reg <= S_WAIT;
            end
        end

        S_WAIT: begin
            if (cpl_hit) begin
                seq_reg  <= seq_reg + 64'd1;
                q_rd_reg <= q_rd_reg + 1;
                state_reg <= S_IDLE;
            end
        end
    endcase

    if (rst) begin
        q_wr_reg           <= 0;
        q_rd_reg           <= 0;
        hold_cnt_reg       <= 0;
        settle_reg         <= 4'd0;
        state_reg          <= S_IDLE;
        seq_reg            <= 64'd0;
        desc_valid_reg     <= 1'b0;
        overflow_count_reg <= 32'd0;
    end
end

// ---------------------------------------------------------------- read port
// One response valid per segment. A command is accepted when it is free or
// being drained this cycle; the address is not looked at. The data is
// record_reg itself: it is written only when the fence opens (S_FENCE), and the
// engine reads only between taking that record's descriptor and completing it
// (S_DESC, S_WAIT), so it cannot change under a read.
genvar gs;
generate
    for (gs = 0; gs < RAM_SEG_COUNT; gs = gs + 1) begin : g_seg
        reg  resp_valid_reg = 1'b0;
        wire cmd_ready = !resp_valid_reg || dma_ram_rd_resp_ready[gs];
        wire cmd_fire  = dma_ram_rd_cmd_valid[gs] && cmd_ready;

        always @(posedge clk) begin
            if (cmd_fire)                         resp_valid_reg <= 1'b1;
            else if (dma_ram_rd_resp_ready[gs])   resp_valid_reg <= 1'b0;
            if (rst) resp_valid_reg <= 1'b0;
        end

        assign dma_ram_rd_cmd_ready[gs]  = cmd_ready;
        assign dma_ram_rd_resp_valid[gs] = resp_valid_reg;
        assign dma_ram_rd_resp_data[gs*RAM_SEG_DATA_WIDTH +: RAM_SEG_DATA_WIDTH] = record_reg;
    end
endgenerate

assign o_seq            = seq_reg;
assign o_overflow_count = overflow_count_reg;

endmodule

`resetall
