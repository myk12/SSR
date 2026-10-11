`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * scar_tx - the packet broadcaster (paper, 3.1): "turns the payload supplied
 * by the consensus engine module into a suitable stream for the UDP/IP4
 * layer". One job at a time from scar_engine: a message (r, V, locked) of
 * instance c, or START / START_REQUEST, and the set of processes it goes to.
 * Each of them gets its own unicast UDP frame, in ascending id, one after
 * the other: the header beat (scar_hdr.vh), then the values of V that are
 * not heartbeats, ascending proposer id, read from the engine's value store.
 *
 * The store has one cycle of read latency, so every beat goes through one
 * stage (a header beat is formed there, a value beat is the store's output)
 * into a 4-entry FIFO in front of the port; a beat is begun only while the
 * FIFO has room for it and the one in the stage.
 */

module scar_tx #
(
    parameter integer USER_WIDTH = 17,
    parameter [15:0]  TX_TAG = 16'h4000,
    parameter [7:0]   GROUP = 8'd0          // the replication group in every frame's header (byte 51)
)
(
    input  wire                     clk,
    input  wire                     rst,

    input  wire [7:0]               i_node,
    input  wire [47:0]              i_src_mac,
    input  wire [8*48-1:0]          i_peer_mac,
    input  wire [4:0]               i_vbeats,

    input  wire                     i_start,
    input  wire [1:0]               i_kind,
    input  wire [63:0]              i_inst,
    input  wire [7:0]               i_round,
    input  wire [7:0]               i_values,
    input  wire [7:0]               i_hb,
    input  wire [7:0]               i_locked,
    input  wire [7:0]               i_dest,
    output wire                     o_busy,

    output wire                     o_rd_en,
    output wire [6:0]               o_rd_addr,
    input  wire [511:0]             i_rd_data,

    output wire [511:0]             m_axis_tdata,
    output wire [63:0]              m_axis_tkeep,
    output wire                     m_axis_tvalid,
    input  wire                     m_axis_tready,
    output wire                     m_axis_tlast,
    output wire [USER_WIDTH-1:0]    m_axis_tuser,

    output reg  [31:0]              o_cnt_frames = 32'd0
);

`include "scar_packet.vh"
`include "scar_hdr.vh"

function [3:0] pop8(input [7:0] x);
    pop8 = {3'd0, x[0]} + {3'd0, x[1]} + {3'd0, x[2]} + {3'd0, x[3]}
         + {3'd0, x[4]} + {3'd0, x[5]} + {3'd0, x[6]} + {3'd0, x[7]};
endfunction

function [2:0] low8(input [7:0] x);
    low8 = x[0] ? 3'd0 : x[1] ? 3'd1 : x[2] ? 3'd2 : x[3] ? 3'd3 :
           x[4] ? 3'd4 : x[5] ? 3'd5 : x[6] ? 3'd6 : 3'd7;
endfunction

// ---------------------------------------------------------------- the job
reg        busy = 1'b0;
reg [1:0]  kind = 2'd0;
reg [63:0] inst = 64'd0;
reg [7:0]  round = 8'd0, values = 8'd0, hb = 8'd0, locked = 8'd0;
reg [7:0]  dest = 8'd0;            // destinations not yet begun
reg [7:0]  body = 8'd0;            // value beats of every frame of this job
reg        in_frame = 1'b0;
reg [7:0]  vrem = 8'd0;            // values of this frame still to send
reg [3:0]  vb = 4'd0;
reg [511:0] hdr = 512'd0;          // the next frame's header beat, formed a cycle before it is begun
reg         hdr_ok = 1'b0;
reg [2:0]   d_idx = 3'd0;          // the next destination, taken from dest a cycle before its header:
reg         d_ok = 1'b0;           // the priority pick and the header's checksum in one cycle were 14 levels

assign o_busy = busy;

// ---------------------------------------------------------------- output FIFO
reg [513:0] fifo [0:3];            // {last, beat}
reg [2:0]   wp = 3'd0, rp = 3'd0;
wire [2:0]  count = wp - rp;
reg         stg_valid = 1'b0, stg_hdr = 1'b0, stg_last = 1'b0;
reg [511:0] stg_data = 512'd0;

wire room = (count + {2'd0, stg_valid}) < 3'd3;

wire [7:0] vmask = (kind == SCAR_T_POPUC) ? (values & ~hb) : 8'd0;
wire [2:0] vk    = low8(vrem);
wire       issue_hdr = busy && !in_frame && hdr_ok && room;
wire       issue_val = busy && in_frame && room;
wire       val_last  = (vb == i_vbeats - 5'd1) && ((vrem & ~(8'd1 << vk)) == 8'd0);

assign o_rd_en   = issue_val;
assign o_rd_addr = {vk, vb};

always @(posedge clk) begin
    if (i_start && !busy) begin
        busy   <= 1'b1;
        kind   <= i_kind;
        inst   <= i_inst;
        round  <= i_round;
        values <= i_values;
        hb     <= i_hb;
        locked <= i_locked;
        dest   <= i_dest;
        body   <= (i_kind == SCAR_T_POPUC) ? ({4'd0, pop8(i_values & ~i_hb)} * {3'd0, i_vbeats}) : 8'd0;
    end

    // the next destination, then its header, from registers only
    if (busy && !d_ok && dest != 8'd0) begin
        d_idx <= low8(dest);
        d_ok  <= 1'b1;
        dest  <= dest & ~(8'd1 << low8(dest));
    end
    if (busy && !in_frame && !hdr_ok && d_ok) begin
        hdr    <= scar_header(i_peer_mac[48*d_idx +: 48], i_src_mac, kind, i_node, {5'd0, d_idx},
                              round, values, hb, locked, {3'd0, i_vbeats}, inst, body, GROUP);
        hdr_ok <= 1'b1;
        d_ok   <= 1'b0;
    end

    // a stage beat: a header or a value (the store answers now)
    stg_valid <= issue_hdr || issue_val;
    stg_hdr   <= issue_hdr;
    if (issue_hdr) begin
        hdr_ok   <= 1'b0;
        stg_last <= (vmask == 8'd0);
        stg_data <= hdr;
        in_frame <= (vmask != 8'd0);
        vrem     <= vmask;
        vb       <= 4'd0;
        o_cnt_frames <= o_cnt_frames + 32'd1;
    end
    if (issue_val) begin
        stg_last <= val_last;
        if (vb == i_vbeats - 5'd1) begin
            vb   <= 4'd0;
            vrem <= vrem & ~(8'd1 << vk);
            if (val_last) in_frame <= 1'b0;
        end else
            vb <= vb + 4'd1;
    end

    if (stg_valid) begin
        fifo[wp[1:0]] <= {stg_last, stg_hdr ? stg_data : i_rd_data};
        wp <= wp + 3'd1;
    end
    if (m_axis_tvalid && m_axis_tready) rp <= rp + 3'd1;

    // the job is over when every frame has been begun and its beats have left the stage
    if (busy && dest == 8'd0 && !d_ok && !hdr_ok && !in_frame && !stg_valid) busy <= 1'b0;

    if (rst) begin
        busy <= 1'b0; in_frame <= 1'b0; dest <= 8'd0; hdr_ok <= 1'b0; d_ok <= 1'b0;
        stg_valid <= 1'b0; wp <= 3'd0; rp <= 3'd0;
        o_cnt_frames <= 32'd0;
    end
end

wire [513:0] head = fifo[rp[1:0]];
assign m_axis_tvalid = count != 3'd0;
assign m_axis_tdata  = head[511:0];
assign m_axis_tlast  = head[512];
assign m_axis_tkeep  = {64{1'b1}};
assign m_axis_tuser  = {TX_TAG[USER_WIDTH-2:0], 1'b0};

endmodule

`resetall
