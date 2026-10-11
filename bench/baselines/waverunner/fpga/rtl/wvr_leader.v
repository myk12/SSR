`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * wvr_leader - the leader's half of Waverunner's protocol handler and its
 * packet generator (paper, 4.2, Figure 4).
 *
 * A REQUEST (FPGA-AppendEntry, Figure 4 lines 2-12), in the pseudocode's order:
 *
 *   prevLogIndex = lastLogIndex; prevLogTerm = lastLogTerm
 *   push(host.log, entry)          the ENTRY message: header + operation into wvr_mcdma
 *   lastLogIndex++; lastLogTerm = currentTerm
 *   send APPEND <op, prevLogIndex, prevLogTerm, currentTerm, commitIndex>
 *     to all except self           one unicast frame per follower, each written whole
 *                                  into wvr_retx_ring, which sends it
 *
 *   one request at a time, one beat a cycle; the operation is read out of
 *   wvr_req_buffer once for the log and once per follower.
 *
 * AN APPEND_OK (FPGA-ReceiveAppendAck, lines 33-43):
 *
 *   if currentTerm == term and matchIndex[id] < lastLogIndex:
 *       matchIndex[id] = lastLogIndex
 *       if commitIndex < lastLogIndex and (majority - 1) elements of matchIndex >= lastLogIndex:
 *           commitIndex = lastLogIndex; host.commitIndex = commitIndex   (a COMMIT message)
 *   a different term: halt and notify the host (a HALT message)
 *   (matchIndex[id] >= lastLogIndex: a duplicate acknowledgement, ignored, 4.2)
 *
 * AN APPEND_REJECT: to the software through the log (a REJECT message), "without
 * additional processing" (4.2).
 *
 * A RETX_REQ: wvr_retx_ring retransmits everything it holds (4.4). If the
 * follower's next entry is no longer held (the ring has wrapped past it), the
 * hardware halts and leaves recovery to software ("the hardware triggers a
 * conventional Raft failure recovery in software").
 *
 * matchIndex[] starts at 0, as in the paper's Figure 14. COMMIT, REJECT and
 * HALT messages wait in a queue for the generator, between requests.
 */

module wvr_leader #
(
    parameter integer SLOT_PTR_W = 5
)
(
    input  wire                     clk,
    input  wire                     rst,

    input  wire                     i_enable,
    input  wire                     i_is_leader,
    input  wire [7:0]               i_node_id,
    input  wire [7:0]               i_node_count,
    input  wire [7:0]               i_quorum,              // floor(N/2) + 1
    input  wire [31:0]              i_term,
    input  wire [47:0]              i_load_last_index,
    input  wire [31:0]              i_load_last_term,
    input  wire [47:0]              i_load_commit,
    input  wire [15:0]              i_op_bytes,
    input  wire [47:0]              i_src_mac,
    input  wire [8*48-1:0]          i_peer_mac,

    output reg                      o_clear = 1'b0,        // on enabling: empty the buffers

    // ---- wvr_req_buffer
    input  wire                     i_req_avail,
    input  wire [SLOT_PTR_W-1:0]    i_req_slot,            // the oldest request's slot
    output wire                     o_rd_start,
    output wire [SLOT_PTR_W-1:0]    o_rd_slot,
    output wire [5:0]               o_rd_beats,
    input  wire [511:0]             i_rd_data,
    input  wire                     i_rd_valid,
    input  wire                     i_rd_last,
    output wire                     o_rd_ready,
    output wire                     o_release,

    // ---- wvr_mcdma: the log
    input  wire                     i_log_room,
    output wire                     o_log_valid,
    output wire [511:0]             o_log_data,
    output wire                     o_log_commit,

    // ---- wvr_retx_ring
    output wire                     o_ring_valid,
    input  wire                     i_ring_ready,
    output wire [511:0]             o_ring_data,
    output wire                     o_ring_last,
    output wire [47:0]              o_ring_index,
    output reg                      o_ring_retx = 1'b0,
    input  wire                     i_ring_wrapped,
    input  wire [47:0]              i_ring_oldest,

    // ---- replies received (wvr_rx_engine)
    input  wire                     i_ack,
    input  wire [7:0]               i_ack_type,
    input  wire [7:0]               i_ack_src,
    input  wire [31:0]              i_ack_term,
    input  wire [47:0]              i_ack_index,

    // ---- state
    output wire                     o_running,
    output reg                      o_halted = 1'b0,
    output reg  [7:0]               o_fault = 8'd0,
    output reg  [47:0]              o_last_index = 48'd0,
    output reg  [31:0]              o_last_term = 32'd0,
    output reg  [47:0]              o_commit = 48'd0,
    output wire [8*48-1:0]          o_match,

    output reg  [31:0]              o_cnt_requests = 32'd0,
    output reg  [31:0]              o_cnt_commits = 32'd0,
    output reg  [31:0]              o_cnt_rejects = 32'd0,
    output reg  [31:0]              o_cnt_retx = 32'd0,
    output reg  [31:0]              o_cnt_msg_drops = 32'd0
);

`include "wvr_packet.vh"
`include "wvr_hdr.vh"

localparam [7:0] F_TERM = 8'd1, F_BEYOND = 8'd2;

reg en_q = 1'b0;
wire start = i_enable && !en_q;
assign o_running = i_enable && i_is_leader && !o_halted;

// ---------------------------------------------------------------- the message queue
localparam integer QLOG = 8;
reg [7:0]  mq_type [0:(1<<QLOG)-1];
reg [7:0]  mq_src  [0:(1<<QLOG)-1];
reg [47:0] mq_val  [0:(1<<QLOG)-1];
reg [QLOG:0] mq_wr = 0, mq_rd = 0;
wire mq_empty = (mq_wr == mq_rd);
wire mq_full  = (mq_wr - mq_rd) == (1 << QLOG);

reg        push;
reg [7:0]  push_type, push_src;
reg [47:0] push_val;
// The queue is written a cycle after the acknowledgement decided it, and its
// head is read into registers: neither the matchIndex comparison nor the
// queue's memory sits in front of the header function (timing).
reg        push_q = 1'b0;
reg [7:0]  push_type_q = 8'd0, push_src_q = 8'd0;
reg [47:0] push_val_q = 48'd0;
reg        head_ok_q = 1'b0;
reg [7:0]  head_type_q = 8'd0, head_src_q = 8'd0;
reg [47:0] head_val_q = 48'd0;

// ---------------------------------------------------------------- matchIndex and the acknowledgements
reg [47:0] match_reg [0:7];
genvar gm;
generate for (gm = 0; gm < 8; gm = gm + 1) begin : g_match
    assign o_match[48*gm +: 48] = match_reg[gm];
end endgenerate

// followers holding the acknowledged index, counting the one that just acknowledged
wire [7:0] holds;
genvar gh;
generate for (gh = 0; gh < 8; gh = gh + 1) begin : g_holds
    assign holds[gh] = (gh < i_node_count) && (gh != i_node_id)
                    && (((gh == i_ack_src) ? i_ack_index : match_reg[gh]) >= i_ack_index);
end endgenerate
wire [3:0] cnt = holds[0] + holds[1] + holds[2] + holds[3] + holds[4] + holds[5] + holds[6] + holds[7];

// ---------------------------------------------------------------- the generator
localparam [3:0] G_IDLE = 4'd0, G_MSG0 = 4'd1, G_MSG1 = 4'd2, G_MSG_END = 4'd3,
                 G_LOG0 = 4'd4, G_LOG1 = 4'd5, G_LOGP = 4'd6, G_LOG_END = 4'd7,
                 G_F0 = 4'd8, G_F1 = 4'd9, G_FP = 4'd10, G_DONE = 4'd11;
reg [3:0]  g_reg = G_IDLE;
reg [1023:0] hdr_reg = 1024'd0;
reg [47:0] prev_idx_reg = 48'd0;
reg [31:0] prev_term_reg = 32'd0;
reg [SLOT_PTR_W-1:0] slot_reg = {SLOT_PTR_W{1'b0}};
reg [2:0]  f_reg = 3'd0;

wire [15:0] op_m1 = i_op_bytes - 16'd1;
wire [5:0]  op_beats = op_m1[11:6] + 6'd1;

// the next follower after f (or the first, from -1): 8 means none
function [3:0] next_follower(input [3:0] from, input [7:0] count, input [7:0] self);
    integer k;
    begin
        next_follower = 4'd8;
        for (k = 7; k >= 0; k = k - 1)
            if (k > from && k < count && k != self) next_follower = k;
    end
endfunction
wire [3:0] f_next = next_follower({1'b0, f_reg}, i_node_count, i_node_id);
wire [3:0] f0     = (i_node_id != 8'd0) ? 4'd0 : next_follower(4'd0, i_node_count, i_node_id);

wire [1023:0] hdr_entry = wvr_header(i_src_mac, i_src_mac, WVR_T_APPEND, i_node_id, i_node_id, i_op_bytes,
                                     i_term, o_last_index, o_last_term, o_commit, 8'd0);
function [1023:0] hdr_to(input [2:0] f);
    hdr_to = wvr_header(i_peer_mac[48*f +: 48], i_src_mac, WVR_T_APPEND, i_node_id, {5'd0, f}, i_op_bytes,
                        i_term, prev_idx_reg, prev_term_reg, o_commit, 8'd0);
endfunction

assign o_log_valid  = (g_reg == G_MSG0) || (g_reg == G_MSG1) || (g_reg == G_LOG0) || (g_reg == G_LOG1)
                   || (g_reg == G_LOGP && i_rd_valid);
assign o_log_data   = (g_reg == G_MSG0 || g_reg == G_LOG0) ? hdr_reg[511:0]
                    : (g_reg == G_MSG1 || g_reg == G_LOG1) ? hdr_reg[1023:512] : i_rd_data;
assign o_log_commit = (g_reg == G_MSG_END) || (g_reg == G_LOG_END);

assign o_ring_valid = (g_reg == G_F0) || (g_reg == G_F1) || (g_reg == G_FP && i_rd_valid);
assign o_ring_data  = (g_reg == G_F0) ? hdr_reg[511:0] : (g_reg == G_F1) ? hdr_reg[1023:512] : i_rd_data;
assign o_ring_last  = (g_reg == G_FP) && i_rd_last;
assign o_ring_index = prev_idx_reg + 48'd1;

assign o_rd_start = (g_reg == G_LOG1) || (g_reg == G_F1 && i_ring_ready);
assign o_rd_slot  = slot_reg;
assign o_rd_beats = op_beats;
assign o_rd_ready = (g_reg == G_LOGP) || (g_reg == G_FP && i_ring_ready);
assign o_release  = (g_reg == G_DONE);

integer m;
always @(posedge clk) begin
    en_q        <= i_enable;
    o_clear     <= 1'b0;
    o_ring_retx <= 1'b0;

    // ---- the acknowledgements
    push = 1'b0; push_type = 8'd0; push_src = 8'd0; push_val = 48'd0;
    if (start) begin
        o_last_index <= i_load_last_index;
        o_last_term  <= i_load_last_term;
        o_commit     <= i_load_commit;
        o_halted     <= 1'b0;
        o_fault      <= 8'd0;
        o_clear      <= 1'b1;
        for (m = 0; m < 8; m = m + 1) match_reg[m] <= 48'd0;
    end else if (i_enable && i_is_leader && i_ack && !o_halted) begin
        case (i_ack_type)
            WVR_T_OK:
                if (i_ack_term != i_term) begin
                    o_halted <= 1'b1; o_fault <= F_TERM;
                    push = 1'b1; push_type = WVR_T_HALT; push_val = {40'd0, F_TERM};
                end else if (match_reg[i_ack_src[2:0]] < i_ack_index) begin
                    match_reg[i_ack_src[2:0]] <= i_ack_index;
                    if (o_commit < i_ack_index && cnt >= i_quorum - 8'd1) begin
                        o_commit      <= i_ack_index;
                        o_cnt_commits <= o_cnt_commits + 32'd1;
                        push = 1'b1; push_type = WVR_T_COMMIT; push_val = i_ack_index;
                    end
                end
            WVR_T_REJECT: begin
                o_cnt_rejects <= o_cnt_rejects + 32'd1;
                push = 1'b1; push_type = WVR_T_REJECT; push_src = i_ack_src;
            end
            WVR_T_RETX: begin
                o_cnt_retx <= o_cnt_retx + 32'd1;
                if (i_ring_wrapped && i_ack_index + 48'd1 <= i_ring_oldest) begin
                    o_halted <= 1'b1; o_fault <= F_BEYOND;
                    push = 1'b1; push_type = WVR_T_HALT; push_val = {40'd0, F_BEYOND};
                end else
                    o_ring_retx <= 1'b1;
            end
            default: ;
        endcase
    end
    push_q      <= push;
    push_type_q <= push_type;
    push_src_q  <= push_src;
    push_val_q  <= push_val;
    if (push_q) begin
        if (mq_full) o_cnt_msg_drops <= o_cnt_msg_drops + 32'd1;
        else begin
            mq_type[mq_wr[QLOG-1:0]] <= push_type_q;
            mq_src[mq_wr[QLOG-1:0]]  <= push_src_q;
            mq_val[mq_wr[QLOG-1:0]]  <= push_val_q;
            mq_wr <= mq_wr + 1'b1;
        end
    end
    head_ok_q   <= !mq_empty && !(g_reg == G_IDLE && head_ok_q);
    head_type_q <= mq_type[mq_rd[QLOG-1:0]];
    head_src_q  <= mq_src[mq_rd[QLOG-1:0]];
    head_val_q  <= mq_val[mq_rd[QLOG-1:0]];

    // ---- the generator
    case (g_reg)
        G_IDLE: begin
            // the header is formed every cycle here; the conditions only choose the next state
            hdr_reg <= head_ok_q ? wvr_header(i_src_mac, i_src_mac, head_type_q,
                                              (head_type_q == WVR_T_REJECT) ? head_src_q : i_node_id,
                                              i_node_id, 16'd0, i_term, o_last_index, o_last_term, head_val_q,
                                              (head_type_q == WVR_T_HALT) ? head_val_q[7:0] : 8'd0)
                                 : hdr_entry;
            prev_idx_reg  <= o_last_index;
            prev_term_reg <= o_last_term;
            slot_reg      <= i_req_slot;
            if (i_enable && i_is_leader && !start && i_log_room) begin
                if (head_ok_q) begin
                    mq_rd <= mq_rd + 1'b1;
                    g_reg <= G_MSG0;
                end else if (!o_halted && i_req_avail)
                    g_reg <= G_LOG0;
            end
        end
        G_MSG0:    g_reg <= G_MSG1;
        G_MSG1:    g_reg <= G_MSG_END;
        G_MSG_END: g_reg <= G_IDLE;
        G_LOG0:    g_reg <= G_LOG1;
        G_LOG1:    g_reg <= G_LOGP;
        G_LOGP:    if (i_rd_valid && i_rd_last) g_reg <= G_LOG_END;
        G_LOG_END: begin
            o_last_index   <= o_last_index + 48'd1;
            o_last_term    <= i_term;
            o_cnt_requests <= o_cnt_requests + 32'd1;
            if (f0 == 4'd8) g_reg <= G_DONE;
            else begin
                f_reg   <= f0[2:0];
                hdr_reg <= hdr_to(f0[2:0]);
                g_reg   <= G_F0;
            end
        end
        G_F0: if (i_ring_ready) g_reg <= G_F1;
        G_F1: if (i_ring_ready) g_reg <= G_FP;
        G_FP: if (i_rd_valid && i_rd_last && i_ring_ready) begin
            if (f_next == 4'd8) g_reg <= G_DONE;
            else begin
                f_reg   <= f_next[2:0];
                hdr_reg <= hdr_to(f_next[2:0]);
                g_reg   <= G_F0;
            end
        end
        G_DONE: g_reg <= G_IDLE;
        default: g_reg <= G_IDLE;
    endcase
    if (start) g_reg <= G_IDLE;

    if (rst) begin
        en_q <= 1'b0;
        g_reg <= G_IDLE;
        mq_wr <= 0;
        mq_rd <= 0;
        push_q <= 1'b0;
        head_ok_q <= 1'b0;
        o_halted <= 1'b0;
        o_fault  <= 8'd0;
        o_cnt_requests <= 32'd0;
        o_cnt_commits  <= 32'd0;
        o_cnt_rejects  <= 32'd0;
        o_cnt_retx     <= 32'd0;
        o_cnt_msg_drops <= 32'd0;
    end
end

endmodule

`resetall
