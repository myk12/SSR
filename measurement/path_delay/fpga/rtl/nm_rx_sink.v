// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * nm_rx_sink - the end of a measurement frame's path: an interface's receive
 * stream at the if tap, where Corundum would hand the frame to its DMA engine.
 *
 * Every frame of ours is counted under its flow_id[3:0] and, unless it is a host
 * frame (flags bit NM_FLAG_HOST), taken off the stream: the host never sees the
 * generated frames, so line rate of load never reaches the host path. A host
 * frame was sent by an application and goes on to Corundum's DMA engine and back
 * to it, with every stamp (the if tap's own in slot NM_SLOT_IF_RX, written by an
 * nm_stamp in front of this module) in its payload:
 *   received  frames that got here
 *   lost      the sum of the gaps in seq: a frame with seq s above the next
 *             expected e adds s - e (every flow starts at seq 0 after a clear)
 *   late      frames with seq below e (reordered or duplicated)
 * A frame of the measured flow (flags bit 0) also becomes a record, as in
 * nicprobe: its seq, info, the stamps of the taps it passed (beat 1), the
 * CMAC's receive timestamp (tuser, ns at [1+16 +: 32]) and t_if_rx, the
 * relative clock when its first beat reached this point. The frame is
 * recognised at its first beat and the decision holds to its tlast; a frame
 * of ours is always accepted, so it never waits here.
 *
 * The table is read through i_rd_* (combinational, for nm_csr). A frame has at
 * least two beats, so one update a frame, a cycle after its first beat, is
 * done before the next frame's.
 *
 *   o_rec_data = {t_if_rx, t_sync_rx, t_direct_rx, t_mac_rx, t_direct_tx,
 *                 t_sync_tx, t_gen, info, seq}, 32 bits each, seq lowest;
 *   info = {1'b0, bad, rx_if[2:0], 3'b0, flags[7:0], len[15:0]}, len from
 *   the IPv4 total length.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module nm_rx_sink #(
    parameter DATA_WIDTH = 512,
    parameter KEEP_WIDTH = DATA_WIDTH/8,
    parameter ID_WIDTH   = 1,
    parameter DEST_WIDTH = 9,
    parameter USER_WIDTH = 49,
    parameter [2:0] IF_INDEX = 3'd0
)
(
    input  wire                   clk,
    input  wire                   rst,

    input  wire [31:0]            i_now,
    input  wire                   i_clear,

    input  wire [DATA_WIDTH-1:0]  s_axis_tdata,
    input  wire [KEEP_WIDTH-1:0]  s_axis_tkeep,
    input  wire                   s_axis_tvalid,
    output wire                   s_axis_tready,
    input  wire                   s_axis_tlast,
    input  wire [ID_WIDTH-1:0]    s_axis_tid,
    input  wire [DEST_WIDTH-1:0]  s_axis_tdest,
    input  wire [USER_WIDTH-1:0]  s_axis_tuser,

    output wire [DATA_WIDTH-1:0]  m_axis_tdata,
    output wire [KEEP_WIDTH-1:0]  m_axis_tkeep,
    output wire                   m_axis_tvalid,
    input  wire                   m_axis_tready,
    output wire                   m_axis_tlast,
    output wire [ID_WIDTH-1:0]    m_axis_tid,
    output wire [DEST_WIDTH-1:0]  m_axis_tdest,
    output wire [USER_WIDTH-1:0]  m_axis_tuser,

    // the flow table: word 1 received, 2 lost, 3 late (0 reads 0: nm_csr's arrivals)
    input  wire [3:0]             i_rd_flow,
    input  wire [1:0]             i_rd_word,
    output reg  [31:0]            o_rd_data,

    output reg                    o_rec_valid = 1'b0,
    output reg  [9*32-1:0]        o_rec_data  = 0
);

`include "nm_packet.vh"

initial begin
    if (KEEP_WIDTH != 64 || USER_WIDTH < 1 + 48) begin
        $error("nm_rx_sink: 64-byte beats and a 48-bit receive timestamp in tuser expected");
        $finish;
    end
end

function [31:0] rd32(input [DATA_WIDTH-1:0] d, input integer off);
    rd32 = {d[off*8 +: 8], d[(off+1)*8 +: 8], d[(off+2)*8 +: 8], d[(off+3)*8 +: 8]};
endfunction
function [15:0] rd16(input [DATA_WIDTH-1:0] d, input integer off);
    rd16 = {d[off*8 +: 8], d[(off+1)*8 +: 8]};
endfunction
// a slot's low 32 bits, from beat 1
function [31:0] slot(input [DATA_WIDTH-1:0] d, input integer k);
    slot = rd32(d, NM_OFF_SLOT0 + 6*k + 2 - KEEP_WIDTH);
endfunction

reg       sop_reg  = 1'b1;   // the next beat is a frame's first
reg       ours_reg = 1'b0;   // the frame on the bus is ours
reg       meas_reg = 1'b0;   // ... and of the measured flow
reg       host_reg = 1'b0;   // ... and a host frame (passed on, not taken)
reg [1:0] beat_reg = 2'd0;   // 0, 1, then 2 for the rest

wire hdr_ours = rd16(s_axis_tdata, NM_OFF_ETHERTYPE) == NM_ETHERTYPE
             && s_axis_tdata[NM_OFF_IP_PROTO*8 +: 8] == NM_IP_PROTO
             && rd16(s_axis_tdata, NM_OFF_UDP_DPORT) == NM_UDP_PORT
             && rd32(s_axis_tdata, NM_OFF_MAGIC) == NM_MAGIC;
wire ours_now = sop_reg ? hdr_ours : ours_reg;
wire host_now = sop_reg ? s_axis_tdata[(NM_OFF_FLAGS+1)*8 + NM_FLAG_HOST] : host_reg;
wire take_now = ours_now && !host_now;     // taken off the stream here

assign m_axis_tdata  = s_axis_tdata;
assign m_axis_tkeep  = s_axis_tkeep;
assign m_axis_tvalid = s_axis_tvalid && !take_now;
assign m_axis_tlast  = s_axis_tlast;
assign m_axis_tid    = s_axis_tid;
assign m_axis_tdest  = s_axis_tdest;
assign m_axis_tuser  = s_axis_tuser;
assign s_axis_tready = take_now || m_axis_tready;

wire xfer = s_axis_tvalid && s_axis_tready;

// ---------------------------------------------------------------- the flow table
reg [31:0] rx_cnt   [0:NM_FLOWS-1];
reg [31:0] lost_cnt [0:NM_FLOWS-1];
reg [31:0] late_cnt [0:NM_FLOWS-1];
reg [31:0] exp_seq  [0:NM_FLOWS-1];
integer f;
initial for (f = 0; f < NM_FLOWS; f = f + 1) begin
    rx_cnt[f] = 0; lost_cnt[f] = 0; late_cnt[f] = 0; exp_seq[f] = 0;
end

always @* begin
    case (i_rd_word)
        2'd1:    o_rd_data = rx_cnt[i_rd_flow];
        2'd2:    o_rd_data = lost_cnt[i_rd_flow];
        2'd3:    o_rd_data = late_cnt[i_rd_flow];
        default: o_rd_data = 32'd0;
    endcase
end

reg        upd_reg  = 1'b0;
reg [3:0]  upd_flow = 4'd0;
reg [31:0] upd_seq  = 32'd0;

always @(posedge clk) begin
    if (upd_reg) begin
        rx_cnt[upd_flow] <= rx_cnt[upd_flow] + 32'd1;
        if (upd_seq >= exp_seq[upd_flow]) begin
            lost_cnt[upd_flow] <= lost_cnt[upd_flow] + (upd_seq - exp_seq[upd_flow]);
            exp_seq[upd_flow]  <= upd_seq + 32'd1;
        end else
            late_cnt[upd_flow] <= late_cnt[upd_flow] + 32'd1;
    end
    if (i_clear)
        for (f = 0; f < NM_FLOWS; f = f + 1) begin
            rx_cnt[f] <= 0; lost_cnt[f] <= 0; late_cnt[f] <= 0; exp_seq[f] <= 0;
        end
end

// ---------------------------------------------------------------- frames and records
reg [31:0] seq_reg = 32'd0, info_reg = 32'd0, mac_rx_reg = 32'd0, if_rx_reg = 32'd0;
reg [31:0] gen_reg = 32'd0, sync_tx_reg = 32'd0, direct_tx_reg = 32'd0, direct_rx_reg = 32'd0, sync_rx_reg = 32'd0;

always @(posedge clk) begin
    o_rec_valid <= 1'b0;
    upd_reg     <= 1'b0;
    if (xfer) begin
        sop_reg <= s_axis_tlast;
        if (s_axis_tlast)
            beat_reg <= 2'd0;
        else if (beat_reg != 2'd2)
            beat_reg <= beat_reg + 2'd1;

        if (sop_reg) begin
            ours_reg   <= hdr_ours;
            meas_reg   <= s_axis_tdata[(NM_OFF_FLAGS+1)*8] && !s_axis_tdata[(NM_OFF_FLAGS+1)*8 + NM_FLAG_HOST];
            host_reg   <= s_axis_tdata[(NM_OFF_FLAGS+1)*8 + NM_FLAG_HOST];
            upd_reg    <= hdr_ours;
            upd_flow   <= s_axis_tdata[(NM_OFF_FLOW+1)*8 +: 4];
            upd_seq    <= rd32(s_axis_tdata, NM_OFF_SEQ_LO);
            seq_reg    <= rd32(s_axis_tdata, NM_OFF_SEQ_LO);
            info_reg   <= {1'b0, s_axis_tuser[0], IF_INDEX, 3'd0, s_axis_tdata[(NM_OFF_FLAGS+1)*8 +: 8],
                           rd16(s_axis_tdata, NM_OFF_IP_LEN) + 16'd14};
            mac_rx_reg <= s_axis_tuser[1 + 16 +: 32];
            if_rx_reg  <= i_now;
        end
        // beat 1 carries the stamps
        if (ours_now && beat_reg == 2'd1) begin
            gen_reg       <= slot(s_axis_tdata, NM_SLOT_GEN);
            sync_tx_reg   <= slot(s_axis_tdata, NM_SLOT_SYNC_TX);
            direct_tx_reg <= slot(s_axis_tdata, NM_SLOT_DIRECT_TX);
            direct_rx_reg <= slot(s_axis_tdata, NM_SLOT_DIRECT_RX);
            sync_rx_reg   <= slot(s_axis_tdata, NM_SLOT_SYNC_RX);
        end
        // the record leaves at a measured frame's tlast (from beat 1 on: a
        // frame of ours has at least two beats, the second of which is the
        // tlast of a 128-B frame)
        if (ours_now && meas_reg && s_axis_tlast && beat_reg != 2'd0) begin
            o_rec_valid <= 1'b1;
            o_rec_data  <= {if_rx_reg,
                            (beat_reg == 2'd1) ? slot(s_axis_tdata, NM_SLOT_SYNC_RX)   : sync_rx_reg,
                            (beat_reg == 2'd1) ? slot(s_axis_tdata, NM_SLOT_DIRECT_RX) : direct_rx_reg,
                            mac_rx_reg,
                            (beat_reg == 2'd1) ? slot(s_axis_tdata, NM_SLOT_DIRECT_TX) : direct_tx_reg,
                            (beat_reg == 2'd1) ? slot(s_axis_tdata, NM_SLOT_SYNC_TX)   : sync_tx_reg,
                            (beat_reg == 2'd1) ? slot(s_axis_tdata, NM_SLOT_GEN)       : gen_reg,
                            info_reg, seq_reg};
        end
    end
    if (rst) begin
        sop_reg     <= 1'b1;
        ours_reg    <= 1'b0;
        meas_reg    <= 1'b0;
        beat_reg    <= 2'd0;
        o_rec_valid <= 1'b0;
        upd_reg     <= 1'b0;
    end
end

endmodule

`resetall
