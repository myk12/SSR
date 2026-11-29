// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * nm_cpl_split - takes the generated frames' transmit completions out of a port's
 * completion stream (the sync tap) and keeps their timestamps.
 *
 * The CMAC time-stamps every frame it sends (two-step, cmac_gty_wrapper) and
 * Corundum returns {timestamp, tag} for it. A generated frame's tag is {2'b01, seq[13:0]}
 * (nm_packet.vh): its completion goes to o_cap_* and NOT on to the interface,
 * which would otherwise retire a descriptor that was never posted. Every
 * other completion passes untouched. The timestamp is Corundum's relative
 * format, ns at [16 +: 32] (PTP_TS_FMT_TOD = 0, the AU200 build's).
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module nm_cpl_split #(
    parameter TS_WIDTH  = 48,
    parameter TAG_WIDTH = 16
)
(
    input  wire                   clk,
    input  wire                   rst,

    input  wire [TS_WIDTH-1:0]    s_axis_cpl_ts,
    input  wire [TAG_WIDTH-1:0]   s_axis_cpl_tag,
    input  wire                   s_axis_cpl_valid,
    output wire                   s_axis_cpl_ready,

    output wire [TS_WIDTH-1:0]    m_axis_cpl_ts,
    output wire [TAG_WIDTH-1:0]   m_axis_cpl_tag,
    output wire                   m_axis_cpl_valid,
    input  wire                   m_axis_cpl_ready,

    output reg                    o_cap_valid = 1'b0,
    output reg  [TAG_WIDTH-3:0]   o_cap_seq   = 0,
    output reg  [31:0]            o_cap_ts_ns = 32'd0
);

`include "nm_packet.vh"

initial begin
    if (TS_WIDTH != 48 || TAG_WIDTH != 16) begin
        $error("nm_cpl_split: 48-bit relative timestamps and 16-bit tags expected");
        $finish;
    end
end

wire ours = s_axis_cpl_tag[TAG_WIDTH-1 -: 2] == NM_TAG_MARK;

assign m_axis_cpl_ts    = s_axis_cpl_ts;
assign m_axis_cpl_tag   = s_axis_cpl_tag;
assign m_axis_cpl_valid = s_axis_cpl_valid && !ours;
assign s_axis_cpl_ready = ours || m_axis_cpl_ready;

always @(posedge clk) begin
    o_cap_valid <= s_axis_cpl_valid && ours;
    o_cap_seq   <= s_axis_cpl_tag[TAG_WIDTH-3:0];
    o_cap_ts_ns <= s_axis_cpl_ts[16 +: 32];
    if (rst)
        o_cap_valid <= 1'b0;
end

endmodule

`resetall
