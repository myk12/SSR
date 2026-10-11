`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * wvr_retx_ring - Waverunner's retransmission buffer (paper, 4.4, Figure 3
 * step 5), between the packet generator and the TX mux.
 *
 * "The buffer, placed between our packet generator and the TX Mux, holds all
 * recently sent packets. ... When a retransmission request arrives at the
 * retransmission buffer, instead of writing it into the buffer, the control
 * logic triggers a retransmission of all packets currently in the buffer.
 * The retransmission is finished when all the packets in the buffer have
 * been transmitted. During the retransmission, incoming packets continue to
 * be written to the tail of the buffer. The buffer is 256 KB."
 *
 * So every APPEND the generator builds is written whole into the buffer
 * (store and forward) and sent from it; a send pointer follows the tail.
 * i_retx moves the send pointer back to the oldest packet held, at the next
 * packet boundary, and sending simply continues from there to the tail. A
 * request that arrives while a retransmission is still running is not
 * queued (the one running sends everything anyway).
 *
 * The buffer is circular: the oldest packet is overwritten when it is full.
 * It never overwrites a packet that has not been sent yet (the generator
 * waits). All packets of a run are APPENDs of the same length,
 * i_frame_beats; i_slots = floor(4096 / i_frame_beats) of them fit (the host
 * computes it). Each slot remembers its packet's log index, so the core can
 * tell a request for an entry no longer held (o_oldest_index) - the case the
 * paper hands to software recovery.
 */

module wvr_retx_ring #
(
    parameter integer BEATS  = 4096,         // 256 KiB of 64-byte beats
    parameter integer ADDR_W = 12,
    parameter integer SLOT_W = 11            // up to 2048 slots (a 3-beat packet: 1365)
)
(
    input  wire                 clk,
    input  wire                 rst,
    input  wire                 i_clear,           // empty it (disabled, nothing in flight)
    input  wire [5:0]           i_frame_beats,
    input  wire [SLOT_W-1:0]    i_slots,

    // ---- the packet generator: one APPEND, beat by beat
    input  wire                 i_wr_valid,
    output wire                 o_wr_ready,
    input  wire [511:0]         i_wr_data,
    input  wire                 i_wr_last,
    input  wire [47:0]          i_wr_index,        // the entry's index, with the last beat

    // ---- to the TX engine
    output reg                  o_tx_valid = 1'b0,
    input  wire                 i_tx_ready,
    output reg  [511:0]         o_tx_data = 512'd0,
    output reg                  o_tx_last = 1'b0,

    // ---- retransmission
    input  wire                 i_retx,
    output wire                 o_wrapped,         // the oldest packet has been overwritten at least once
    output wire [47:0]          o_oldest_index,
    output reg  [31:0]          o_retx_count = 32'd0,     // retransmissions started
    output reg  [31:0]          o_sent_count = 32'd0      // packets sent, retransmissions included
);

reg [511:0] mem [0:BEATS-1];
reg [47:0]  idx_mem [0:(1<<SLOT_W)-1];

reg [31:0]       tail_reg = 32'd0, snd_reg = 32'd0;     // packets written / sent
reg [SLOT_W:0]   held_reg = {(SLOT_W+1){1'b0}};          // packets held, at most i_slots
reg [SLOT_W-1:0] tail_slot_reg = {SLOT_W{1'b0}}, snd_slot_reg = {SLOT_W{1'b0}};
reg [5:0]        wbeat_reg = 6'd0;
reg              wrapped_reg = 1'b0;

wire [SLOT_W-1:0] next_tail_slot = (tail_slot_reg + 1'b1 == i_slots) ? {SLOT_W{1'b0}} : tail_slot_reg + 1'b1;
wire [SLOT_W-1:0] next_snd_slot  = (snd_slot_reg + 1'b1 == i_slots) ? {SLOT_W{1'b0}} : snd_slot_reg + 1'b1;
wire [SLOT_W:0]   tail_slot_x    = {1'b0, tail_slot_reg};
wire [SLOT_W-1:0] oldest_slot    = (tail_slot_x >= held_reg) ? (tail_slot_x - held_reg)
                                                             : (tail_slot_x + {1'b0, i_slots} - held_reg);

assign o_wr_ready = (tail_reg - snd_reg) < {{(32-SLOT_W){1'b0}}, i_slots};
wire wr_fire = i_wr_valid && o_wr_ready;
wire [ADDR_W-1:0] wr_addr = tail_slot_reg * i_frame_beats + wbeat_reg;

always @(posedge clk) begin
    if (wr_fire) mem[wr_addr] <= i_wr_data;
end

// the oldest packet's index, one cycle behind (only compared, never raced)
reg [47:0] oldest_index_reg = 48'd0;
always @(posedge clk) oldest_index_reg <= idx_mem[oldest_slot];
assign o_oldest_index = oldest_index_reg;
assign o_wrapped      = wrapped_reg;

// ---- sending: one packet at a time, from the send pointer
reg              rd_active_reg = 1'b0;
reg [5:0]        rbeat_reg = 6'd0;
reg [ADDR_W-1:0] rbase_reg = {ADDR_W{1'b0}};
reg              retx_pend_reg = 1'b0;
reg              retx_run_reg  = 1'b0;     // a retransmission has not reached the tail yet

wire adv   = !o_tx_valid || i_tx_ready;
wire issue = adv && rd_active_reg;
wire rlast = (rbeat_reg == i_frame_beats - 6'd1);

always @(posedge clk) begin
    // ---- the writer
    if (wr_fire) begin
        if (i_wr_last) begin
            idx_mem[tail_slot_reg] <= i_wr_index;
            tail_reg      <= tail_reg + 32'd1;
            tail_slot_reg <= next_tail_slot;
            wbeat_reg     <= 6'd0;
            if (held_reg == {1'b0, i_slots}) wrapped_reg <= 1'b1;
            else                             held_reg <= held_reg + 1'b1;
        end else
            wbeat_reg <= wbeat_reg + 6'd1;
    end

    // ---- the sender
    if (adv) begin
        o_tx_valid <= issue;
        if (issue) begin
            o_tx_data <= mem[rbase_reg + rbeat_reg];
            o_tx_last <= rlast;
            if (rlast) begin
                rd_active_reg <= 1'b0;
                snd_reg       <= snd_reg + 32'd1;
                snd_slot_reg  <= next_snd_slot;
                o_sent_count  <= o_sent_count + 32'd1;
            end else
                rbeat_reg <= rbeat_reg + 6'd1;
        end
    end
    if (i_retx && !retx_pend_reg && !retx_run_reg)
        retx_pend_reg <= 1'b1;
    if (retx_run_reg && !rd_active_reg && snd_reg == tail_reg)
        retx_run_reg <= 1'b0;
    if (!rd_active_reg) begin
        if (retx_pend_reg) begin
            // back to the oldest packet held; sending goes on from there
            snd_slot_reg  <= oldest_slot;
            snd_reg       <= tail_reg - {{(31-SLOT_W){1'b0}}, held_reg};
            retx_pend_reg <= 1'b0;
            retx_run_reg  <= 1'b1;
            o_retx_count  <= o_retx_count + 32'd1;
        end else if (snd_reg != tail_reg && !(issue && rlast)) begin
            rd_active_reg <= 1'b1;
            rbeat_reg     <= 6'd0;
            rbase_reg     <= snd_slot_reg * i_frame_beats;
        end
    end

    if (i_clear || rst) begin
        tail_reg      <= 32'd0;
        snd_reg       <= 32'd0;
        held_reg      <= {(SLOT_W+1){1'b0}};
        tail_slot_reg <= {SLOT_W{1'b0}};
        snd_slot_reg  <= {SLOT_W{1'b0}};
        wbeat_reg     <= 6'd0;
        wrapped_reg   <= 1'b0;
        rd_active_reg <= 1'b0;
        retx_pend_reg <= 1'b0;
        retx_run_reg  <= 1'b0;
        o_tx_valid    <= 1'b0;
    end
    if (rst) begin
        o_retx_count <= 32'd0;
        o_sent_count <= 32'd0;
    end
end

endmodule

`resetall
