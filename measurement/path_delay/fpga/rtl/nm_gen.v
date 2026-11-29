// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * nm_gen - the frame generator (nm_packet.vh), nicprobe's np_gen with a UDP
 * template and a back-to-back mode.
 *
 * Beat 0 is the host tool's 42-byte template (Ethernet, IPv4 with its total
 * length and checksum already computed for i_len, UDP with checksum 0) and the
 * header: magic, version, header length, seq, flags, flow_id. Beat 1 carries
 * t_gen in slot 0 and its valid bit: the relative clock when beat 0 was
 * ACCEPTED downstream, i.e. when the frame entered Corundum's stream. The rest
 * of the frame is zero for the taps to fill.
 *
 * Two ways to send:
 *   i_period > 0  every i_period core cycles plus a random 0..i_jitter_mask,
 *                 i_burst frames back to back (nicprobe's schedule, for the
 *                 measured flow and for load below line rate); the backlog is
 *                 kept up to 65535 frames and o_missed counts what overflowed
 *   i_period = 0  frames back to back for as long as the stream takes them:
 *                 the load at line rate. The sync tap's 512 bits at 250 MHz
 *                 are 128 Gb/s, so the MAC's back-pressure sets the rate.
 * i_count > 0 stops after that many frames. The transmit tag in tuser is
 * {2'b01, seq[13:0]}, which brings the CMAC's transmit timestamp back to
 * nm_cpl_split. Clearing i_enable stops new frames at once and lets the one on
 * the bus end; seq and the counters restart with the next enable.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module nm_gen #(
    parameter DATA_WIDTH = 512,
    parameter KEEP_WIDTH = DATA_WIDTH/8,
    parameter TAG_WIDTH  = 16,
    parameter USER_WIDTH = TAG_WIDTH + 1
)
(
    input  wire                   clk,
    input  wire                   rst,

    input  wire                   i_enable,
    input  wire [31:0]            i_period,       // core cycles between bursts, 0 = back to back
    input  wire [31:0]            i_jitter_mask,  // + (random & mask) cycles
    input  wire [7:0]             i_burst,        // frames a burst (0 counts as 1)
    input  wire [15:0]            i_len,          // bytes, at least NM_MIN_LEN
    input  wire [31:0]            i_count,        // frames to send, 0 = no limit
    input  wire [42*8-1:0]        i_template,     // bytes 0..41, byte k at [k*8 +: 8]
    input  wire [7:0]             i_flags,
    input  wire [15:0]            i_flow,
    input  wire [31:0]            i_now,

    output wire [DATA_WIDTH-1:0]  m_axis_tdata,
    output wire [KEEP_WIDTH-1:0]  m_axis_tkeep,
    output wire                   m_axis_tvalid,
    input  wire                   m_axis_tready,
    output wire                   m_axis_tlast,
    output wire [USER_WIDTH-1:0]  m_axis_tuser,

    output wire [31:0]            o_sent,
    output reg  [31:0]            o_missed = 32'd0
);

`include "nm_packet.vh"

initial begin
    if (KEEP_WIDTH != 64 || USER_WIDTH != TAG_WIDTH + 1 || TAG_WIDTH != 16) begin
        $error("nm_gen: 64-byte beats and a 16-bit tag in tuser[16:1] expected");
        $finish;
    end
end

// ---------------------------------------------------------------- schedule
reg [31:0] timer_reg     = 32'd0;
reg [15:0] pending_reg   = 16'd0;
reg [31:0] scheduled_reg = 32'd0;
reg [31:0] lfsr_reg      = 32'h1;
reg [31:0] seq_reg       = 32'd0;
reg        enable_reg    = 1'b0;

wire        cont  = i_period == 32'd0;
wire [15:0] burst = (i_burst == 8'd0) ? 16'd1 : {8'd0, i_burst};
wire [31:0] lfsr_a = lfsr_reg ^ (lfsr_reg << 13);
wire [31:0] lfsr_b = lfsr_a ^ (lfsr_a >> 17);
wire [31:0] lfsr_next = lfsr_b ^ (lfsr_b << 5);

wire tick = !cont && i_enable && timer_reg == 32'd0 && (i_count == 32'd0 || scheduled_reg < i_count);
wire done = m_axis_tvalid && m_axis_tready && m_axis_tlast;

// back to back: one more frame unless the count is reached
wire [31:0] sent_after = done ? seq_reg + 32'd1 : seq_reg;
wire        more       = i_count == 32'd0 || sent_after < i_count;

assign o_sent = seq_reg;

// ---------------------------------------------------------------- the frame
// beats = ceil(len / 64); the last beat keeps len mod 64 bytes (64 if 0)
wire [15:0] len     = (i_len < NM_MIN_LEN) ? NM_MIN_LEN[15:0] : i_len;
wire [9:0]  n_beats = (len + 16'd63) >> 6;
wire [5:0]  tail    = len[5:0];

reg         active_reg = 1'b0;
reg [9:0]   beat_reg   = 10'd0;
reg [31:0]  tgen_reg   = 32'd0;

function [31:0] be32(input [31:0] v);
    be32 = {v[7:0], v[15:8], v[23:16], v[31:24]};
endfunction
function [15:0] be16(input [15:0] v);
    be16 = {v[7:0], v[15:8]};
endfunction

reg [DATA_WIDTH-1:0] data;
always @* begin
    data = {DATA_WIDTH{1'b0}};
    if (beat_reg == 10'd0) begin
        data[0 +: NM_TEMPLATE_LEN*8]    = i_template;
        data[NM_OFF_MAGIC*8 +: 32]      = be32(NM_MAGIC);
        data[NM_OFF_VER*8 +: 16]        = be16(NM_VER);
        data[NM_OFF_HDR_LEN*8 +: 16]    = be16(NM_HDR_LEN);
        data[NM_OFF_SEQ_LO*8 +: 32]     = be32(seq_reg);           // bytes 50..53 stay 0
        data[NM_OFF_FLAGS*8 +: 16]      = be16({8'd0, i_flags});
        data[NM_OFF_FLOW*8 +: 16]       = be16(i_flow);
    end else if (beat_reg == 10'd1) begin
        // slot 0 = {16'b0, t_gen}: its low 32 bits at byte 2 of the slot
        data[(NM_OFF_SLOT0 + 6*NM_SLOT_GEN + 2 - KEEP_WIDTH)*8 +: 32] = be32(tgen_reg);
        data[(NM_OFF_VALID - KEEP_WIDTH)*8 +: 32] = be32(32'd1 << NM_SLOT_GEN);
    end
end

wire last = beat_reg == n_beats - 10'd1;

assign m_axis_tdata  = data;
assign m_axis_tkeep  = (last && tail != 6'd0) ? ({KEEP_WIDTH{1'b1}} >> (KEEP_WIDTH - tail)) : {KEEP_WIDTH{1'b1}};
assign m_axis_tvalid = active_reg;
assign m_axis_tlast  = last;
assign m_axis_tuser  = {NM_TAG_MARK, seq_reg[TAG_WIDTH-3:0], 1'b0};

always @(posedge clk) begin
    // the schedule
    if (tick) begin
        timer_reg     <= i_period + (lfsr_reg & i_jitter_mask);
        lfsr_reg      <= lfsr_next;
        scheduled_reg <= scheduled_reg + burst;
    end else if (timer_reg != 32'd0) begin
        timer_reg <= timer_reg - 32'd1;
    end

    // the backlog: + a burst at a tick, - a frame when it ends (scheduled mode only)
    if (tick && !(done && pending_reg != 16'd0)) begin
        if (pending_reg > 16'hFFFF - burst) begin
            pending_reg <= 16'hFFFF;
            o_missed    <= o_missed + 32'd1;
        end else
            pending_reg <= pending_reg + burst;
    end else if (tick) begin
        pending_reg <= pending_reg + burst - 16'd1;
    end else if (done && pending_reg != 16'd0) begin
        pending_reg <= pending_reg - 16'd1;
    end

    // the frame on the bus
    if (m_axis_tvalid && m_axis_tready) begin
        if (beat_reg == 10'd0)
            tgen_reg <= i_now;
        if (last) begin
            beat_reg <= 10'd0;
            seq_reg  <= seq_reg + 32'd1;
        end else
            beat_reg <= beat_reg + 10'd1;
    end
    if (!active_reg || done)
        active_reg <= i_enable && (cont ? more : (pending_reg > (done ? 16'd1 : 16'd0) || tick));

    if (!i_enable && !active_reg) begin
        timer_reg     <= 32'd0;
        pending_reg   <= 16'd0;
        scheduled_reg <= 32'd0;
    end
    enable_reg <= i_enable;
    if (i_enable && !enable_reg && !active_reg) begin   // a new run
        seq_reg  <= 32'd0;
        o_missed <= 32'd0;
    end
    if (rst) begin
        active_reg    <= 1'b0;
        beat_reg      <= 10'd0;
        timer_reg     <= 32'd0;
        pending_reg   <= 16'd0;
        scheduled_reg <= 32'd0;
        o_missed      <= 32'd0;
        seq_reg       <= 32'd0;
        enable_reg    <= 1'b0;
    end
end

endmodule

`resetall
