// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * nm_stamp - writes when a measurement frame passed this point of the card
 * into the frame (nm_packet.vh), on one of Corundum's Ethernet taps (direct or
 * sync, transmit or receive). nicprobe's np_stamp with nicmeas's match, a
 * 48-bit slot and the slot's valid bit.
 *
 * A pass-through with no added latency: tvalid / tready / tlast / tkeep /
 * tuser go straight through, and tdata changes combinationally on one beat of
 * a measurement frame only. At a frame's first beat the module samples i_now
 * (the relative PTP clock's ns in whatever clock domain the tap is in) and
 * decides whether the frame is ours (ethertype, IP protocol, UDP port, magic,
 * and at least two beats); the sample is taken at the beat's HANDSHAKE, so a
 * beat that waits is stamped when it moves on. One beat later it writes
 * {16'b0, sample} into slot SLOT and ORs the slot's bit into the valid
 * bitmap. Every other frame passes untouched, so the taps need no enable and
 * no register crosses into the MAC clocks.
 *
 * o_hit pulses (registered) for every frame of ours, with its flow_id[3:0]:
 * the sync receive tap counts arrivals with it (nm_csr). On the MAC clocks it
 * is left open.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module nm_stamp #(
    parameter DATA_WIDTH = 512,
    parameter KEEP_WIDTH = DATA_WIDTH/8,
    parameter USER_WIDTH = 1,
    parameter integer SLOT = 0
)
(
    input  wire                   clk,
    input  wire                   rst,

    input  wire [31:0]            i_now,

    input  wire [DATA_WIDTH-1:0]  s_axis_tdata,
    input  wire [KEEP_WIDTH-1:0]  s_axis_tkeep,
    input  wire                   s_axis_tvalid,
    output wire                   s_axis_tready,
    input  wire                   s_axis_tlast,
    input  wire [USER_WIDTH-1:0]  s_axis_tuser,

    output reg  [DATA_WIDTH-1:0]  m_axis_tdata,
    output wire [KEEP_WIDTH-1:0]  m_axis_tkeep,
    output wire                   m_axis_tvalid,
    input  wire                   m_axis_tready,
    output wire                   m_axis_tlast,
    output wire [USER_WIDTH-1:0]  m_axis_tuser,

    output reg                    o_hit  = 1'b0,
    output reg  [3:0]             o_flow = 4'd0
);

`include "nm_packet.vh"

localparam integer B = NM_OFF_SLOT0 + 6*SLOT + 2 - KEEP_WIDTH;   // the slot's low 32 bits within beat 1
localparam integer V = NM_OFF_VALID - KEEP_WIDTH;                // the valid bitmap within beat 1

initial begin
    if (KEEP_WIDTH != 64 || SLOT < 0 || SLOT > 9) begin
        $error("nm_stamp: 64-byte beats and a slot 0..9 expected");
        $finish;
    end
end

function [31:0] be32(input [31:0] v);
    be32 = {v[7:0], v[15:8], v[23:16], v[31:24]};
endfunction
function [15:0] rd16(input [DATA_WIDTH-1:0] d, input integer off);
    rd16 = {d[off*8 +: 8], d[(off+1)*8 +: 8]};
endfunction
function [31:0] rd32(input [DATA_WIDTH-1:0] d, input integer off);
    rd32 = {d[off*8 +: 8], d[(off+1)*8 +: 8], d[(off+2)*8 +: 8], d[(off+3)*8 +: 8]};
endfunction

assign s_axis_tready = m_axis_tready;
assign m_axis_tkeep  = s_axis_tkeep;
assign m_axis_tvalid = s_axis_tvalid;
assign m_axis_tlast  = s_axis_tlast;
assign m_axis_tuser  = s_axis_tuser;

wire xfer = s_axis_tvalid && m_axis_tready;

reg [1:0]  beat_reg = 2'd0;   // the beat on the bus: 0, 1, then 2 for the rest of the frame
reg        ours_reg = 1'b0;
reg [31:0] now_reg  = 32'd0;

wire is_ours = rd16(s_axis_tdata, NM_OFF_ETHERTYPE) == NM_ETHERTYPE
            && s_axis_tdata[NM_OFF_IP_PROTO*8 +: 8] == NM_IP_PROTO
            && rd16(s_axis_tdata, NM_OFF_UDP_DPORT) == NM_UDP_PORT
            && rd32(s_axis_tdata, NM_OFF_MAGIC) == NM_MAGIC;

always @(posedge clk) begin
    o_hit <= 1'b0;
    if (xfer) begin
        if (s_axis_tlast)
            beat_reg <= 2'd0;
        else if (beat_reg != 2'd2)
            beat_reg <= beat_reg + 2'd1;
        if (beat_reg == 2'd0) begin
            ours_reg <= is_ours && !s_axis_tlast;
            now_reg  <= i_now;
            o_hit    <= is_ours && !s_axis_tlast;
            o_flow   <= s_axis_tdata[(NM_OFF_FLOW+1)*8 +: 4];   // flow_id is big-endian: bits 3:0 in its second byte
        end
    end
    if (rst) begin
        beat_reg <= 2'd0;
        ours_reg <= 1'b0;
        o_hit    <= 1'b0;
    end
end

always @* begin
    m_axis_tdata = s_axis_tdata;
    if (ours_reg && beat_reg == 2'd1) begin
        m_axis_tdata[(B-2)*8 +: 16] = 16'd0;
        m_axis_tdata[B*8 +: 32]     = be32(now_reg);
        m_axis_tdata[V*8 +: 32]     = s_axis_tdata[V*8 +: 32] | be32(32'd1 << SLOT);
    end
end

endmodule

`resetall
