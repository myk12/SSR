// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * nm_csr - nicmeas's registers, the measured flow's transmit timestamps, the
 * record FIFO the host drains, and the per-flow arrival counters
 * (host/nm_regs.h mirrors the map; change both together).
 *
 *   0x000 ID 0x4E4D4501          0x004 VERSION        0x008 BUILD {port count, if count, FIFO depth log2}
 *   0x00C NOW: the relative clock's ns (to check that the host sees the clock move)
 *   0x010 CTRL  [0] generator on, [1] the measured flow (frames carry flags bit 0 and become
 *               records at the receiver), [6:4] transmitting port; write [8] = clear the counters,
 *               the flow tables and the FIFO
 *   0x014 PERIOD (core cycles, 0 = back to back)   0x018 JITTER_MASK   0x01C BURST   0x020 LEN (bytes)
 *   0x024 COUNT (0 = no limit)   0x028 FLOW (flow_id, 16 bits)
 *   0x038 SAMPLE_MASK: a measured frame is recorded if (seq & mask) == 0
 *   0x03C STATUS [0] mqnic's core-clock copy of the PTP clock is locked (ptp_sync_locked),
 *               [1] nm_clean_now has its clock (version 3: the core-clock stamps come from it)
 *   0x040 SENT  0x044 MISSED  0x048 CPL  0x04C CPL_COLLIDE
 *   0x050 RX (measured frames at a sink)  0x054 REC  0x058 REC_DROP (FIFO full)
 *   0x05C REC_COLLIDE (two interfaces in one cycle)
 *   0x100 REC_LEVEL   0x104 REC_POP (write: drop the head record)
 *   0x110 + 4k, k = 0..9: the head record's words
 *     w0 seq, w1 info {mac_tx_ok, bad, rx_if[2:0], 3'b0, flags[7:0], len[15:0]},
 *     w2 t_gen, w3 t_sync_tx, w4 t_direct_tx, w5 t_mac_tx, w6 t_mac_rx,
 *     w7 t_direct_rx, w8 t_sync_rx, w9 t_if_rx
 *   0x200 + 4k, k = 0..10: the frame template, bytes 4k..4k+3 (byte 4k in bits 7:0; 42 bytes used)
 *   0x400 + 0x100 p + 0x10 flow: port / interface p's counters of flow_id[3:0] = flow
 *     +0x0 ARRIVED (frames of the flow at the sync receive tap)
 *     +0x4 RECEIVED, +0x8 LOST (seq gaps), +0xC LATE (seq below expected): nm_rx_sink's table
 *
 * Arrivals are counted at the sync receive tap, in the core clock: the direct
 * tap would need a clock crossing for 16 counters, and between the two only
 * Corundum's receive async FIFO lies, whose core side (512 bits at 250 MHz)
 * outruns the port. So the switch's loss is SENT (at the sender) - ARRIVED,
 * and the receiving interface's is ARRIVED - RECEIVED.
 *
 * The CMAC's transmit timestamp of a measured frame comes back on the
 * completion, before the frame has crossed the switch: it waits in a
 * 256-entry table under seq[7:0] (with seq[13:0], so a stale entry is not
 * taken for it) until the frame's record passes, and mac_tx_ok says whether it
 * was found. Only the measured flow uses it: it is sent and received by one card.
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module nm_csr #(
    parameter ADDR_WIDTH = 24,
    parameter DATA_WIDTH = 32,
    parameter STRB_WIDTH = DATA_WIDTH/8,
    parameter PORT_COUNT = 2,
    parameter IF_COUNT   = 2,
    parameter FIFO_LOG2  = 10
)
(
    input  wire                         clk,
    input  wire                         rst,

    input  wire [ADDR_WIDTH-1:0]        reg_wr_addr,
    input  wire [DATA_WIDTH-1:0]        reg_wr_data,
    input  wire [STRB_WIDTH-1:0]        reg_wr_strb,
    input  wire                         reg_wr_en,
    output wire                         reg_wr_wait,
    output reg                          reg_wr_ack = 1'b0,
    input  wire [ADDR_WIDTH-1:0]        reg_rd_addr,
    input  wire                         reg_rd_en,
    output reg  [DATA_WIDTH-1:0]        reg_rd_data = 0,
    output wire                         reg_rd_wait,
    output reg                          reg_rd_ack = 1'b0,

    input  wire [31:0]                  i_now,
    input  wire                         i_ptp_locked,
    input  wire                         i_clean_valid,

    // the generator's configuration and counters
    output reg                          o_gen_enable = 1'b0,
    output reg                          o_meas       = 1'b0,
    output reg  [2:0]                   o_tx_port    = 3'd0,
    output reg  [31:0]                  o_period     = 32'd2500,   // 10 us
    output reg  [31:0]                  o_jitter     = 32'd255,
    output reg  [7:0]                   o_burst      = 8'd1,
    output reg  [15:0]                  o_len        = 16'd1024,
    output reg  [31:0]                  o_count      = 32'd0,
    output reg  [15:0]                  o_flow       = 16'd0,
    output wire [42*8-1:0]              o_template,
    input  wire [31:0]                  i_sent,
    input  wire [31:0]                  i_missed,
    output reg                          o_clear      = 1'b0,

    // the measured flow's transmit timestamps, one capture port a port
    input  wire [PORT_COUNT-1:0]        i_cap_valid,
    input  wire [PORT_COUNT*14-1:0]     i_cap_seq,
    input  wire [PORT_COUNT*32-1:0]     i_cap_ts,

    // arrivals at the sync receive taps, one a port
    input  wire [PORT_COUNT-1:0]        i_hit,
    input  wire [PORT_COUNT*4-1:0]      i_hit_flow,

    // the sinks' flow tables, one an interface (combinational reads)
    output wire [3:0]                   o_tbl_flow,
    output wire [1:0]                   o_tbl_word,
    input  wire [IF_COUNT*32-1:0]       i_tbl_data,

    // the records, one a receiving interface
    input  wire [IF_COUNT-1:0]          i_rec_valid,
    input  wire [IF_COUNT*9*32-1:0]     i_rec_data
);

`include "nm_packet.vh"

localparam [31:0] NM_ID      = 32'h4E4D4501;
localparam [31:0] NM_VERSION = 32'h00000003;   // 2: host frames (flags bit 4, slots 8 and 9 in the frame);
                                                // 3: core-clock stamps from nm_clean_now, slots 3 / 4 = the old
                                                //    copy's if_tx / if_rx
localparam integer DEPTH = 1 << FIFO_LOG2;

assign reg_wr_wait = 1'b0;
assign reg_rd_wait = 1'b0;

reg [31:0] sample_mask_reg = 32'd0;
reg [31:0] cnt_cpl = 0, cnt_cpl_collide = 0, cnt_rx = 0, cnt_rec = 0, cnt_rec_drop = 0, cnt_rec_collide = 0;

// ---------------------------------------------------------------- the template
reg [31:0] template_reg [0:10];
integer w;
initial for (w = 0; w <= 10; w = w + 1) template_reg[w] = 32'd0;
genvar g;
generate
    for (g = 0; g < 10; g = g + 1) begin : tpl
        assign o_template[g*32 +: 32] = template_reg[g];
    end
endgenerate
assign o_template[320 +: 16] = template_reg[10][15:0];

// ---------------------------------------------------------------- arrivals
reg [31:0] arrived [0:PORT_COUNT*NM_FLOWS-1];
integer a;
initial for (a = 0; a < PORT_COUNT*NM_FLOWS; a = a + 1) arrived[a] = 32'd0;
integer hp;
always @(posedge clk) begin
    for (hp = 0; hp < PORT_COUNT; hp = hp + 1)
        if (i_hit[hp])
            arrived[hp*NM_FLOWS + i_hit_flow[hp*4 +: 4]] <= arrived[hp*NM_FLOWS + i_hit_flow[hp*4 +: 4]] + 32'd1;
    if (o_clear)
        for (a = 0; a < PORT_COUNT*NM_FLOWS; a = a + 1) arrived[a] <= 32'd0;
end

// the flow tables are read by address bits [7:4] (flow) and [3:2] (word)
assign o_tbl_flow = reg_rd_addr[7:4];
assign o_tbl_word = reg_rd_addr[3:2];

// ---------------------------------------------------------------- transmit timestamps
reg  [46:0] tx_table [0:255];      // {valid, seq[13:0], ts}
integer t;
initial for (t = 0; t < 256; t = t + 1) tx_table[t] = 47'd0;

reg        cap_v;
reg [13:0] cap_seq;
reg [31:0] cap_ts;
integer p;
always @* begin
    cap_v = 1'b0; cap_seq = 14'd0; cap_ts = 32'd0;
    for (p = PORT_COUNT - 1; p >= 0; p = p - 1)
        if (i_cap_valid[p]) begin
            cap_v = 1'b1; cap_seq = i_cap_seq[p*14 +: 14]; cap_ts = i_cap_ts[p*32 +: 32];
        end
end

always @(posedge clk) begin
    if (cap_v)
        tx_table[cap_seq[7:0]] <= {1'b1, cap_seq, cap_ts};
end

// ---------------------------------------------------------------- records in
// stage 1: pick the interface, look the transmit stamp up; stage 2: file it
reg        rec_v = 1'b0;
reg [9*32-1:0] rec_d;
integer k;
always @* begin
    rec_v = 1'b0; rec_d = i_rec_data[0 +: 9*32];
    for (k = IF_COUNT - 1; k >= 0; k = k - 1)
        if (i_rec_valid[k]) begin
            rec_v = 1'b1; rec_d = i_rec_data[k*9*32 +: 9*32];
        end
end
wire sampled = (rec_d[31:0] & sample_mask_reg) == 32'd0;

reg        s1_v = 1'b0;
reg [9*32-1:0] s1_d = 0;
reg [46:0] s1_tx = 47'd0;

reg [10*32-1:0] fifo [0:DEPTH-1];
reg [FIFO_LOG2:0] wr_ptr = 0, rd_ptr = 0;
reg [10*32-1:0] head_reg = 0;
wire [FIFO_LOG2:0] level = wr_ptr - rd_ptr;

wire        s1_ok  = s1_tx[46] && s1_tx[45:32] == s1_d[13:0];
// {t_if_rx, t_sync_rx, t_direct_rx, t_mac_rx, t_mac_tx, t_direct_tx, t_sync_tx, t_gen, info, seq}
wire [10*32-1:0] s1_word = {s1_d[8*32 +: 32], s1_d[7*32 +: 32], s1_d[6*32 +: 32], s1_d[5*32 +: 32],
                            s1_ok ? s1_tx[31:0] : 32'd0,
                            s1_d[4*32 +: 32], s1_d[3*32 +: 32], s1_d[2*32 +: 32],
                            {s1_ok, s1_d[32+30:32]}, s1_d[31:0]};

always @(posedge clk) begin
    s1_v  <= rec_v && sampled;
    s1_d  <= rec_d;
    s1_tx <= tx_table[rec_d[7:0]];

    if (s1_v) begin
        if (level != DEPTH) begin
            fifo[wr_ptr[FIFO_LOG2-1:0]] <= s1_word;
            wr_ptr  <= wr_ptr + 1'b1;
            cnt_rec <= cnt_rec + 1;
        end else
            cnt_rec_drop <= cnt_rec_drop + 1;
    end
    head_reg <= fifo[rd_ptr[FIFO_LOG2-1:0]];

    if (rec_v)
        cnt_rx <= cnt_rx + 1;
    if (rec_v && (i_rec_valid & (i_rec_valid - 1'b1)) != 0)
        cnt_rec_collide <= cnt_rec_collide + 1;
    if (cap_v)
        cnt_cpl <= cnt_cpl + 1;
    if ((i_cap_valid & (i_cap_valid - 1'b1)) != 0)
        cnt_cpl_collide <= cnt_cpl_collide + 1;

    if (o_clear) begin
        cnt_cpl <= 0; cnt_cpl_collide <= 0; cnt_rx <= 0; cnt_rec <= 0; cnt_rec_drop <= 0; cnt_rec_collide <= 0;
        wr_ptr <= 0;
    end
    if (rst) begin
        s1_v <= 1'b0;
        wr_ptr <= 0;
    end
end

// ---------------------------------------------------------------- registers
wire [11:0] wa = reg_wr_addr[11:0] & 12'hFFC;
wire [11:0] ra = reg_rd_addr[11:0] & 12'hFFC;
wire [2:0]  rd_port = ra[10:8] - 3'd4;      // 0x400 + 0x100 p
integer rp;
reg [31:0] tbl_word;
always @* begin
    tbl_word = 32'd0;
    for (rp = 0; rp < IF_COUNT; rp = rp + 1)
        if (rd_port == rp)
            tbl_word = (ra[3:2] == 2'd0) ? arrived[rp*NM_FLOWS + ra[7:4]] : i_tbl_data[rp*32 +: 32];
end

always @(posedge clk) begin
    reg_wr_ack <= 1'b0;
    o_clear    <= 1'b0;
    if (reg_wr_en && !reg_wr_ack) begin
        reg_wr_ack <= 1'b1;
        if (wa >= 12'h200 && wa <= 12'h228)
            template_reg[(wa - 12'h200) >> 2] <= reg_wr_data;
        case (wa)
            12'h010: begin
                o_gen_enable <= reg_wr_data[0];
                o_meas       <= reg_wr_data[1];
                o_tx_port    <= reg_wr_data[6:4];
                o_clear      <= reg_wr_data[8];
            end
            12'h014: o_period        <= reg_wr_data;
            12'h018: o_jitter        <= reg_wr_data;
            12'h01C: o_burst         <= reg_wr_data[7:0];
            12'h020: o_len           <= reg_wr_data[15:0];
            12'h024: o_count         <= reg_wr_data;
            12'h028: o_flow          <= reg_wr_data[15:0];
            12'h038: sample_mask_reg <= reg_wr_data;
            12'h104: if (level != 0) rd_ptr <= rd_ptr + 1'b1;
            default: ;
        endcase
    end
    if (o_clear)
        rd_ptr <= 0;

    reg_rd_ack <= 1'b0;
    if (reg_rd_en && !reg_rd_ack) begin
        reg_rd_ack  <= 1'b1;
        reg_rd_data <= 32'd0;
        if (ra >= 12'h200 && ra <= 12'h228)
            reg_rd_data <= template_reg[(ra - 12'h200) >> 2];
        else if (ra >= 12'h400 && ra < 12'h400 + 12'h100 * IF_COUNT)
            reg_rd_data <= tbl_word;
        else case (ra)
            12'h000: reg_rd_data <= NM_ID;
            12'h004: reg_rd_data <= NM_VERSION;
            12'h008: reg_rd_data <= {8'd0, PORT_COUNT[7:0], IF_COUNT[7:0], FIFO_LOG2[7:0]};
            12'h00C: reg_rd_data <= i_now;
            12'h010: reg_rd_data <= {25'd0, o_tx_port, 2'd0, o_meas, o_gen_enable};
            12'h014: reg_rd_data <= o_period;
            12'h018: reg_rd_data <= o_jitter;
            12'h01C: reg_rd_data <= {24'd0, o_burst};
            12'h020: reg_rd_data <= {16'd0, o_len};
            12'h024: reg_rd_data <= o_count;
            12'h028: reg_rd_data <= {16'd0, o_flow};
            12'h038: reg_rd_data <= sample_mask_reg;
            12'h03C: reg_rd_data <= {30'd0, i_clean_valid, i_ptp_locked};
            12'h040: reg_rd_data <= i_sent;
            12'h044: reg_rd_data <= i_missed;
            12'h048: reg_rd_data <= cnt_cpl;
            12'h04C: reg_rd_data <= cnt_cpl_collide;
            12'h050: reg_rd_data <= cnt_rx;
            12'h054: reg_rd_data <= cnt_rec;
            12'h058: reg_rd_data <= cnt_rec_drop;
            12'h05C: reg_rd_data <= cnt_rec_collide;
            12'h100: reg_rd_data <= level;
            12'h110: reg_rd_data <= head_reg[0*32 +: 32];
            12'h114: reg_rd_data <= head_reg[1*32 +: 32];
            12'h118: reg_rd_data <= head_reg[2*32 +: 32];
            12'h11C: reg_rd_data <= head_reg[3*32 +: 32];
            12'h120: reg_rd_data <= head_reg[4*32 +: 32];
            12'h124: reg_rd_data <= head_reg[5*32 +: 32];
            12'h128: reg_rd_data <= head_reg[6*32 +: 32];
            12'h12C: reg_rd_data <= head_reg[7*32 +: 32];
            12'h130: reg_rd_data <= head_reg[8*32 +: 32];
            12'h134: reg_rd_data <= head_reg[9*32 +: 32];
            default: ;
        endcase
    end
    if (rst) begin
        reg_wr_ack   <= 1'b0;
        reg_rd_ack   <= 1'b0;
        o_gen_enable <= 1'b0;
        o_clear      <= 1'b0;
        rd_ptr       <= 0;
    end
end

endmodule

`resetall
