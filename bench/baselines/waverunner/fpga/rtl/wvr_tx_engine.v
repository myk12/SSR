`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * wvr_tx_engine - the frames a node sends, onto synsus_tx_mux.
 *
 *   APPENDs (leader): as they come out of wvr_retx_ring, header and operation
 *   stored whole there by the packet generator; only the last beat's keep is
 *   added here.
 *
 *   replies (Figure 4: APPEND_OK, APPEND_REJECT, the retransmission request):
 *   header-only, two beats, built here from a queue the receive side fills,
 *   one entry per reply. A reply that finds the queue full is dropped and
 *   counted (the sender's loss handling covers it, as for a lost frame).
 *
 * One frame at a time; at a frame boundary a waiting reply goes first.
 */

module wvr_tx_engine #
(
    parameter AXIS_DATA_WIDTH = 512,
    parameter AXIS_KEEP_WIDTH = AXIS_DATA_WIDTH/8,
    parameter AXIS_USER_WIDTH = 17,
    parameter [15:0] P_TX_CPL_TAG = 16'h4000,
    parameter integer QLOG = 8
)
(
    input  wire                         clk,
    input  wire                         rst,

    input  wire [47:0]                  i_src_mac,
    input  wire [8*48-1:0]              i_peer_mac,
    input  wire [7:0]                   i_node_id,
    input  wire [31:0]                  i_term,
    input  wire [15:0]                  i_op_bytes,

    // ---- APPENDs, from wvr_retx_ring
    input  wire                         i_ring_valid,
    output wire                         o_ring_ready,
    input  wire [511:0]                 i_ring_data,
    input  wire                         i_ring_last,

    // ---- replies, from wvr_rx_engine
    input  wire                         i_reply,
    input  wire [7:0]                   i_reply_type,
    input  wire [7:0]                   i_reply_dst,
    input  wire [47:0]                  i_reply_index,

    // ---- to synsus_tx_mux
    output wire [AXIS_DATA_WIDTH-1:0]   m_axis_tdata,
    output wire [AXIS_KEEP_WIDTH-1:0]   m_axis_tkeep,
    output wire                         m_axis_tvalid,
    input  wire                         m_axis_tready,
    output wire                         m_axis_tlast,
    output wire [AXIS_USER_WIDTH-1:0]   m_axis_tuser,

    output reg  [31:0]                  o_cnt_appends = 32'd0,
    output reg  [31:0]                  o_cnt_replies = 32'd0,
    output reg  [31:0]                  o_cnt_reply_drops = 32'd0
);

`include "wvr_packet.vh"
`include "wvr_hdr.vh"

// ---- the reply queue
reg [7:0]  q_type [0:(1<<QLOG)-1];
reg [7:0]  q_dst  [0:(1<<QLOG)-1];
reg [47:0] q_idx  [0:(1<<QLOG)-1];
reg [QLOG:0] q_wr = 0, q_rd = 0;
wire q_empty = (q_wr == q_rd);
wire q_full  = (q_wr - q_rd) == (1 << QLOG);

localparam [1:0] S_IDLE = 2'd0, S_REPLY = 2'd1, S_RING = 2'd2;
reg [1:0]    state_reg = S_IDLE;
reg [1023:0] hdr_reg = 1024'd0;
reg          rbeat_reg = 1'b0;

wire [7:0]  qt = q_type[q_rd[QLOG-1:0]];
wire [7:0]  qd = q_dst[q_rd[QLOG-1:0]];
wire [47:0] qi = q_idx[q_rd[QLOG-1:0]];

// the APPEND's last beat: (128 + op) bytes in i_frame_beats beats
wire [5:0] tail_bytes = i_op_bytes[5:0];
wire [AXIS_KEEP_WIDTH-1:0] last_keep = (tail_bytes == 6'd0) ? {AXIS_KEEP_WIDTH{1'b1}}
                                     : ({AXIS_KEEP_WIDTH{1'b1}} >> (AXIS_KEEP_WIDTH - tail_bytes));

assign m_axis_tdata  = (state_reg == S_RING) ? i_ring_data : (rbeat_reg ? hdr_reg[1023:512] : hdr_reg[511:0]);
assign m_axis_tkeep  = (state_reg == S_RING && i_ring_last) ? last_keep : {AXIS_KEEP_WIDTH{1'b1}};
assign m_axis_tvalid = (state_reg == S_REPLY) || (state_reg == S_RING && i_ring_valid);
assign m_axis_tlast  = (state_reg == S_REPLY) ? rbeat_reg : i_ring_last;
assign m_axis_tuser  = {P_TX_CPL_TAG[AXIS_USER_WIDTH-2:0], 1'b0};
assign o_ring_ready  = (state_reg == S_RING) && m_axis_tready;

wire fire = m_axis_tvalid && m_axis_tready;

always @(posedge clk) begin
    if (i_reply) begin
        if (q_full) o_cnt_reply_drops <= o_cnt_reply_drops + 32'd1;
        else begin
            q_type[q_wr[QLOG-1:0]] <= i_reply_type;
            q_dst[q_wr[QLOG-1:0]]  <= i_reply_dst;
            q_idx[q_wr[QLOG-1:0]]  <= i_reply_index;
            q_wr <= q_wr + 1'b1;
        end
    end

    case (state_reg)
        S_IDLE: begin
            rbeat_reg <= 1'b0;
            if (!q_empty) begin
                hdr_reg   <= wvr_header(i_peer_mac[48*qd[2:0] +: 48], i_src_mac, qt, i_node_id, qd, 16'd0,
                                        i_term, qi, 32'd0, 48'd0, 8'd0);
                q_rd      <= q_rd + 1'b1;
                state_reg <= S_REPLY;
            end else if (i_ring_valid)
                state_reg <= S_RING;
        end
        S_REPLY: if (fire) begin
            rbeat_reg <= 1'b1;
            if (rbeat_reg) begin
                state_reg     <= S_IDLE;
                o_cnt_replies <= o_cnt_replies + 32'd1;
            end
        end
        S_RING: if (fire && i_ring_last) begin
            state_reg     <= S_IDLE;
            o_cnt_appends <= o_cnt_appends + 32'd1;
        end
        default: state_reg <= S_IDLE;
    endcase

    if (rst) begin
        state_reg <= S_IDLE;
        q_wr <= 0;
        q_rd <= 0;
        o_cnt_appends <= 32'd0;
        o_cnt_replies <= 32'd0;
        o_cnt_reply_drops <= 32'd0;
    end
end

endmodule

`resetall
