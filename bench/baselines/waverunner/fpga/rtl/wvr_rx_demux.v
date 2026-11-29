`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * wvr_rx_demux - Waverunner's packet parser in front of the NIC (paper, 4.1,
 * Figure 3 step 2): IPv4 / UDP to port 5555 goes to the protocol handler,
 * everything else to the host's DMA path untouched. synsus_rx_demux's shape
 * (route decided on the first beat, held to tlast, no registers on the data
 * path) with Waverunner's match instead of an ethertype. When acceleration is
 * disabled (i_enable low) every frame goes to the host, as the paper's parser
 * does.
 */

module wvr_rx_demux #
(
    parameter integer AXIS_DATA_WIDTH = 512,
    parameter integer AXIS_KEEP_WIDTH = AXIS_DATA_WIDTH/8,
    parameter integer AXIS_USER_WIDTH = 49,
    parameter integer AXIS_ID_WIDTH   = 1,
    parameter integer AXIS_DEST_WIDTH = 9
)
(
    input  wire                         clk,
    input  wire                         rst,
    input  wire                         i_enable,

    input  wire [AXIS_DATA_WIDTH-1:0]   s_axis_tdata,
    input  wire [AXIS_KEEP_WIDTH-1:0]   s_axis_tkeep,
    input  wire                         s_axis_tvalid,
    output wire                         s_axis_tready,
    input  wire                         s_axis_tlast,
    input  wire [AXIS_ID_WIDTH-1:0]     s_axis_tid,
    input  wire [AXIS_DEST_WIDTH-1:0]   s_axis_tdest,
    input  wire [AXIS_USER_WIDTH-1:0]   s_axis_tuser,

    output wire [AXIS_DATA_WIDTH-1:0]   m_axis_wvr_tdata,
    output wire [AXIS_KEEP_WIDTH-1:0]   m_axis_wvr_tkeep,
    output wire                         m_axis_wvr_tvalid,
    input  wire                         m_axis_wvr_tready,
    output wire                         m_axis_wvr_tlast,
    output wire [AXIS_USER_WIDTH-1:0]   m_axis_wvr_tuser,

    output wire [AXIS_DATA_WIDTH-1:0]   m_axis_dma_tdata,
    output wire [AXIS_KEEP_WIDTH-1:0]   m_axis_dma_tkeep,
    output wire                         m_axis_dma_tvalid,
    input  wire                         m_axis_dma_tready,
    output wire                         m_axis_dma_tlast,
    output wire [AXIS_ID_WIDTH-1:0]     m_axis_dma_tid,
    output wire [AXIS_DEST_WIDTH-1:0]   m_axis_dma_tdest,
    output wire [AXIS_USER_WIDTH-1:0]   m_axis_dma_tuser
);

`include "wvr_packet.vh"

reg in_frame_reg = 1'b0;
reg to_wvr_reg   = 1'b0;

wire raft_match = i_enable
    && {s_axis_tdata[8*12 +: 8], s_axis_tdata[8*13 +: 8]} == WVR_ETHERTYPE
    && s_axis_tdata[8*14 +: 8] == 8'h45 && s_axis_tdata[8*23 +: 8] == 8'd17
    && {s_axis_tdata[8*36 +: 8], s_axis_tdata[8*37 +: 8]} == WVR_UDP_PORT;
wire to_wvr = in_frame_reg ? to_wvr_reg : raft_match;

assign m_axis_wvr_tdata  = s_axis_tdata;
assign m_axis_wvr_tkeep  = s_axis_tkeep;
assign m_axis_wvr_tvalid = s_axis_tvalid && to_wvr;
assign m_axis_wvr_tlast  = s_axis_tlast;
assign m_axis_wvr_tuser  = s_axis_tuser;

assign m_axis_dma_tdata  = s_axis_tdata;
assign m_axis_dma_tkeep  = s_axis_tkeep;
assign m_axis_dma_tvalid = s_axis_tvalid && !to_wvr;
assign m_axis_dma_tlast  = s_axis_tlast;
assign m_axis_dma_tid    = s_axis_tid;
assign m_axis_dma_tdest  = s_axis_tdest;
assign m_axis_dma_tuser  = s_axis_tuser;

assign s_axis_tready = to_wvr ? m_axis_wvr_tready : m_axis_dma_tready;

always @(posedge clk) begin
    if (s_axis_tvalid && s_axis_tready) begin
        in_frame_reg <= !s_axis_tlast;
        if (!in_frame_reg) to_wvr_reg <= raft_match;
    end
    if (rst) begin
        in_frame_reg <= 1'b0;
        to_wvr_reg   <= 1'b0;
    end
end

endmodule

`resetall
