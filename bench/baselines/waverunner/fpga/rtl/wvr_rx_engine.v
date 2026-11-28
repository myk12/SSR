`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * wvr_rx_engine - the protocol handler's receive side: Figure 4's
 * FPGA-ReceiveAppend for an APPEND, and the replies for the leader.
 *
 * An APPEND, decided on its second header beat (Figure 4, lines 17-30):
 *
 *   if not isLeader and currentTerm == term and lastLogTerm == prevLogTerm:
 *       prevLogIndex >  lastLogIndex   reply RETX_REQ (lastLogIndex)    "reply with retransmission request"
 *       prevLogIndex <  lastLogIndex   ignore                           "ignore and return"
 *       prevLogIndex == lastLogIndex   the entry goes to the host log (the whole frame, as an ENTRY
 *                                      message, with its commitIndex: "fs.host.commitIndex =
 *                                      commitIndex"); lastLogIndex++, lastLogTerm = currentTerm;
 *                                      reply APPEND_OK (lastLogIndex)
 *   else                               reply APPEND_REJECT
 *
 *   The append happens when the frame has fully and correctly arrived (the MAC
 *   flags a bad frame on its last beat). With no room in the host log the frame
 *   is dropped before the protocol sees it (paper, 4.1: "the Waverunner hardware
 *   will drop the packets before the packet parser"): no state change, no reply.
 *
 *   lastLogIndex / lastLogTerm of a follower are registers of this module.
 *   The header's first beat is kept and written to the log after the second has
 *   decided; the second is written on the next cycle, during which the stream
 *   is held (one idle cycle per accepted APPEND).
 *
 * APPEND_OK, APPEND_REJECT, RETX_REQ: passed to the leader (o_reply_*), which
 * acts on them (Figure 4, lines 33-43; 4.2; 4.4).
 *
 * A REQUEST (leader only, rev 4): the operation's beats go into the leader's
 * network request buffer (wvr_req_buffer's DMA RAM port: beat k of the
 * operation as the slot's beat k + 1, where a host request has its operation
 * too), one beat a cycle, and the slot is handed over once the frame has
 * arrived whole and correct (o_nreq_commit); a bad frame leaves the slot to
 * the next one. With the buffer full the frame is dropped and counted.
 */

module wvr_rx_engine #
(
    parameter AXIS_DATA_WIDTH = 512,
    parameter AXIS_KEEP_WIDTH = AXIS_DATA_WIDTH/8,
    parameter AXIS_USER_WIDTH = 49
)
(
    input  wire                         clk,
    input  wire                         rst,

    input  wire                         i_enable,
    input  wire                         i_is_leader,
    input  wire [7:0]                   i_node_id,
    input  wire [31:0]                  i_term,
    input  wire [47:0]                  i_load_last_index,   // taken while disabled
    input  wire [31:0]                  i_load_last_term,
    input  wire [5:0]                   i_msg_beats,         // a log slot: a longer frame is not an APPEND of this run

    input  wire [AXIS_DATA_WIDTH-1:0]   s_axis_tdata,
    input  wire                         s_axis_tvalid,
    output wire                         s_axis_tready,
    input  wire                         s_axis_tlast,
    input  wire [AXIS_USER_WIDTH-1:0]   s_axis_tuser,

    // ---- the follower's log state
    output reg  [47:0]                  o_last_index = 48'd0,
    output reg  [31:0]                  o_last_term  = 32'd0,

    // ---- to wvr_mcdma: the ENTRY message (the frame)
    input  wire                         i_log_room,
    output reg                          o_log_valid = 1'b0,
    output reg  [511:0]                 o_log_data = 512'd0,
    output reg                          o_log_commit = 1'b0,
    output reg                          o_log_drop = 1'b0,

    // ---- replies, to wvr_tx_engine's queue
    output reg                          o_reply = 1'b0,
    output reg  [7:0]                   o_reply_type = 8'd0,
    output reg  [7:0]                   o_reply_dst = 8'd0,
    output reg  [47:0]                  o_reply_index = 48'd0,

    // ---- replies received, to the leader
    output reg                          o_ack = 1'b0,
    output reg  [7:0]                   o_ack_type = 8'd0,
    output reg  [7:0]                   o_ack_src = 8'd0,
    output reg  [31:0]                  o_ack_term = 32'd0,
    output reg  [47:0]                  o_ack_index = 48'd0,

    // ---- REQUESTs, to the leader's network request buffer
    input  wire                         i_nreq_room,
    output reg                          o_nreq_wvalid = 1'b0,
    output wire [511:0]                 o_nreq_wdata,        // = o_log_data (the beat, registered)
    output reg  [5:0]                   o_nreq_wbeat = 6'd0,
    output reg                          o_nreq_commit = 1'b0,

    output reg  [31:0]                  o_cnt_appended = 32'd0,
    output reg  [31:0]                  o_cnt_ignored = 32'd0,
    output reg  [31:0]                  o_cnt_retx_req = 32'd0,
    output reg  [31:0]                  o_cnt_rejected = 32'd0,
    output reg  [31:0]                  o_cnt_no_room = 32'd0,
    output reg  [31:0]                  o_cnt_bad = 32'd0,
    output reg  [31:0]                  o_cnt_replies_in = 32'd0,
    output reg  [31:0]                  o_cnt_req_in = 32'd0,
    output reg  [31:0]                  o_cnt_req_drop = 32'd0
);

`include "wvr_packet.vh"

localparam [2:0] S_B0 = 3'd0, S_B1 = 3'd1, S_HOLD = 3'd2, S_PAY = 3'd3, S_SKIP = 3'd4, S_END = 3'd5,
                 S_REQ = 3'd6, S_REQ_END = 3'd7;
reg [2:0] state_reg = S_B0;

assign s_axis_tready = (state_reg != S_HOLD) && (state_reg != S_END) && (state_reg != S_REQ_END);
assign o_nreq_wdata  = o_log_data;
wire fire = s_axis_tvalid && s_axis_tready;

reg [511:0] b0_reg = 512'd0, b1_reg = 512'd0;
reg         bad_reg = 1'b0;
reg [7:0]   src_reg = 8'd0;
reg [5:0]   nbeats_reg = 6'd0;      // beats written to the log for this frame

wire [1023:0] h = {s_axis_tdata, b0_reg};      // on the second beat
wire [7:0]  h_magic  = h[8*WVR_OFF_MAGIC  +: 8];
wire [7:0]  h_type   = h[8*WVR_OFF_TYPE   +: 8];
wire [7:0]  h_src    = h[8*WVR_OFF_SRC    +: 8];
wire [7:0]  h_dst    = h[8*WVR_OFF_DST    +: 8];
wire [31:0] h_term   = h[8*WVR_OFF_TERM   +: 32];
wire [47:0] h_index  = h[8*WVR_OFF_INDEX  +: 48];
wire [31:0] h_pterm  = h[8*WVR_OFF_PTERM  +: 32];

wire h_ours   = (h_magic == WVR_MAGIC) && (h_dst == i_node_id) && i_enable;
wire h_append = h_ours && (h_type == WVR_T_APPEND);
wire h_reply  = h_ours && (h_type == WVR_T_OK || h_type == WVR_T_REJECT || h_type == WVR_T_RETX);
wire h_req    = h_ours && (h_type == WVR_T_REQUEST);
wire f_cond   = !i_is_leader && (h_term == i_term) && (o_last_term == h_pterm);

always @(posedge clk) begin
    o_log_valid  <= 1'b0;
    o_log_commit <= 1'b0;
    o_log_drop   <= 1'b0;
    o_reply      <= 1'b0;
    o_ack        <= 1'b0;
    o_nreq_wvalid <= 1'b0;
    o_nreq_commit <= 1'b0;

    case (state_reg)
        S_B0: if (fire) begin
            b0_reg  <= s_axis_tdata;
            bad_reg <= s_axis_tuser[0];
            state_reg <= s_axis_tlast ? S_B0 : S_B1;     // a one-beat frame is not ours
        end

        S_B1: if (fire) begin
            state_reg <= s_axis_tlast ? S_B0 : S_SKIP;
            // the wide registers load whatever the decision below is (timing)
            o_log_data  <= b0_reg;
            b1_reg      <= s_axis_tdata;
            if (h_append) begin
                if (f_cond) begin
                    if (h_index > o_last_index) begin
                        o_reply <= 1'b1; o_reply_type <= WVR_T_RETX; o_reply_dst <= h_src; o_reply_index <= o_last_index;
                        o_cnt_retx_req <= o_cnt_retx_req + 32'd1;
                    end else if (h_index < o_last_index) begin
                        o_cnt_ignored <= o_cnt_ignored + 32'd1;
                    end else if (!i_log_room) begin
                        o_cnt_no_room <= o_cnt_no_room + 32'd1;
                    end else if (!s_axis_tlast) begin
                        // the entry: header beats to the log, the operation after them
                        o_log_valid <= 1'b1;
                        nbeats_reg  <= 6'd2;
                        src_reg     <= h_src;
                        bad_reg     <= bad_reg | s_axis_tuser[0];
                        state_reg   <= S_HOLD;
                    end
                end else begin
                    o_reply <= 1'b1; o_reply_type <= WVR_T_REJECT; o_reply_dst <= h_src; o_reply_index <= o_last_index;
                    o_cnt_rejected <= o_cnt_rejected + 32'd1;
                end
            end else if (h_req && i_is_leader) begin
                if (i_nreq_room && !s_axis_tlast) begin
                    nbeats_reg <= 6'd0;
                    bad_reg    <= bad_reg | s_axis_tuser[0];
                    state_reg  <= S_REQ;
                end else
                    o_cnt_req_drop <= o_cnt_req_drop + 32'd1;
            end else if (h_reply && i_is_leader) begin
                o_ack       <= 1'b1;
                o_ack_type  <= h_type;
                o_ack_src   <= h_src;
                o_ack_term  <= h_term;
                o_ack_index <= h_index;
                o_cnt_replies_in <= o_cnt_replies_in + 32'd1;
            end
        end

        S_HOLD: begin
            o_log_valid <= 1'b1;
            o_log_data  <= b1_reg;
            state_reg   <= S_PAY;
        end

        S_PAY: if (fire) begin
            o_log_data <= s_axis_tdata;
            if (nbeats_reg < i_msg_beats) begin
                o_log_valid <= 1'b1;
                nbeats_reg  <= nbeats_reg + 6'd1;
            end else
                bad_reg <= 1'b1;            // longer than this run's APPEND
            if (s_axis_tuser[0]) bad_reg <= 1'b1;
            if (s_axis_tlast) state_reg <= S_END;
        end

        S_END: begin
            if (!bad_reg) begin
                o_log_commit   <= 1'b1;
                o_last_index   <= o_last_index + 48'd1;
                o_last_term    <= i_term;
                o_reply        <= 1'b1;
                o_reply_type   <= WVR_T_OK;
                o_reply_dst    <= src_reg;
                o_reply_index  <= o_last_index + 48'd1;
                o_cnt_appended <= o_cnt_appended + 32'd1;
            end else begin
                o_log_drop <= 1'b1;
                o_cnt_bad  <= o_cnt_bad + 32'd1;
            end
            state_reg <= S_B0;
        end

        S_REQ: if (fire) begin
            o_log_data <= s_axis_tdata;
            if (nbeats_reg < 6'd31) begin
                o_nreq_wvalid <= 1'b1;
                o_nreq_wbeat  <= nbeats_reg + 6'd1;
                nbeats_reg    <= nbeats_reg + 6'd1;
            end else
                bad_reg <= 1'b1;            // longer than a slot
            if (s_axis_tuser[0]) bad_reg <= 1'b1;
            if (s_axis_tlast) state_reg <= S_REQ_END;
        end

        S_REQ_END: begin
            if (!bad_reg) begin
                o_nreq_commit <= 1'b1;
                o_cnt_req_in  <= o_cnt_req_in + 32'd1;
            end else
                o_cnt_req_drop <= o_cnt_req_drop + 32'd1;
            state_reg <= S_B0;
        end

        S_SKIP: if (fire && s_axis_tlast) state_reg <= S_B0;

        default: state_reg <= S_B0;
    endcase

    if (!i_enable) begin
        o_last_index <= i_load_last_index;
        o_last_term  <= i_load_last_term;
    end
    if (rst) begin
        state_reg <= S_B0;
        o_last_index <= 48'd0;
        o_last_term  <= 32'd0;
        o_cnt_appended <= 32'd0;
        o_cnt_ignored  <= 32'd0;
        o_cnt_retx_req <= 32'd0;
        o_cnt_rejected <= 32'd0;
        o_cnt_no_room  <= 32'd0;
        o_cnt_bad      <= 32'd0;
        o_cnt_replies_in <= 32'd0;
        o_cnt_req_in   <= 32'd0;
        o_cnt_req_drop <= 32'd0;
    end
end

endmodule

`resetall
