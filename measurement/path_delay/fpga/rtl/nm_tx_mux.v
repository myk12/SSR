// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * nm_tx_mux - merges the generator's frames into one of Corundum's
 * transmit streams (an interface's at the if tap, or a port's at the sync tap).
 *
 * Frame-locked: a source holds the output from its first beat to its tlast,
 * so frames never interleave. Between frames the host's stream goes first: the
 * generated frames are stamped when they get the output (nm_gen takes t_gen at its first
 * beat's handshake), so a wait here is outside every measured segment, while
 * holding back host frames would change the NIC's own traffic.
 *
 * Only a generated frame carries ID/DEST: it goes to queue 0 / port 0
 * of the interface, as Synsus's frames do.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module nm_tx_mux #(
    parameter DATA_WIDTH = 512,
    parameter KEEP_WIDTH = DATA_WIDTH/8,
    parameter ID_WIDTH   = 1,
    parameter DEST_WIDTH = 1,
    parameter USER_WIDTH = 17
)
(
    input  wire                   clk,
    input  wire                   rst,

    // the host's stream, from Corundum
    input  wire [DATA_WIDTH-1:0]  s_axis_host_tdata,
    input  wire [KEEP_WIDTH-1:0]  s_axis_host_tkeep,
    input  wire                   s_axis_host_tvalid,
    output wire                   s_axis_host_tready,
    input  wire                   s_axis_host_tlast,
    input  wire [ID_WIDTH-1:0]    s_axis_host_tid,
    input  wire [DEST_WIDTH-1:0]  s_axis_host_tdest,
    input  wire [USER_WIDTH-1:0]  s_axis_host_tuser,

    // the generator's
    input  wire [DATA_WIDTH-1:0]  s_axis_gen_tdata,
    input  wire [KEEP_WIDTH-1:0]  s_axis_gen_tkeep,
    input  wire                   s_axis_gen_tvalid,
    output wire                   s_axis_gen_tready,
    input  wire                   s_axis_gen_tlast,
    input  wire [USER_WIDTH-1:0]  s_axis_gen_tuser,

    // to Corundum
    output wire [DATA_WIDTH-1:0]  m_axis_tdata,
    output wire [KEEP_WIDTH-1:0]  m_axis_tkeep,
    output wire                   m_axis_tvalid,
    input  wire                   m_axis_tready,
    output wire                   m_axis_tlast,
    output wire [ID_WIDTH-1:0]    m_axis_tid,
    output wire [DEST_WIDTH-1:0]  m_axis_tdest,
    output wire [USER_WIDTH-1:0]  m_axis_tuser
);

localparam SEL_HOST = 1'b0, SEL_GEN = 1'b1;

reg busy_reg = 1'b0;   // a frame holds the output
reg sel_reg  = SEL_HOST;

// between frames: the host if it has a beat, else the generator
wire sel = busy_reg ? sel_reg : (s_axis_host_tvalid ? SEL_HOST : SEL_GEN);

assign m_axis_tdata  = (sel == SEL_GEN) ? s_axis_gen_tdata  : s_axis_host_tdata;
assign m_axis_tkeep  = (sel == SEL_GEN) ? s_axis_gen_tkeep  : s_axis_host_tkeep;
assign m_axis_tvalid = (sel == SEL_GEN) ? s_axis_gen_tvalid : s_axis_host_tvalid;
assign m_axis_tlast  = (sel == SEL_GEN) ? s_axis_gen_tlast  : s_axis_host_tlast;
assign m_axis_tid    = (sel == SEL_GEN) ? {ID_WIDTH{1'b0}}   : s_axis_host_tid;
assign m_axis_tdest  = (sel == SEL_GEN) ? {DEST_WIDTH{1'b0}} : s_axis_host_tdest;
assign m_axis_tuser  = (sel == SEL_GEN) ? s_axis_gen_tuser  : s_axis_host_tuser;

assign s_axis_host_tready = (sel == SEL_HOST) && m_axis_tready;
assign s_axis_gen_tready  = (sel == SEL_GEN)  && m_axis_tready;

always @(posedge clk) begin
    if (m_axis_tvalid && m_axis_tready) begin
        busy_reg <= !m_axis_tlast;
        sel_reg  <= sel;
    end
    if (rst) begin
        busy_reg <= 1'b0;
        sel_reg  <= SEL_HOST;
    end
end

endmodule

`resetall
