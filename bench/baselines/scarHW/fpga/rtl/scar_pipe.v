`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * scar_pipe.v - the modules of scarHW pipelined (paper, Fig. 2b, 3.1): several
 * replication units ("green modules": a consensus engine with its own round
 * timer, bootstrapper, packet broadcaster and parser) behind one proposal
 * buffer and one decision buffer. The units with one id on every NIC form a
 * replication group and run their own back-to-back POPUC instances.
 *
 *   scar_req_fifo    a unit's pending requests (Alg. 4's pending), filled by the dispatcher
 *   scar_rec_fifo    a unit's decision records, until the aggregator takes them
 *   scar_dispatcher  "parallelize": request i of the proposal buffer goes to unit
 *                    i mod G (round robin, the plain choice; the paper gives no rule)
 *   scar_aggregator  "serialize: sorts parallel decisions by green module ids to
 *                    ensure deterministic order across different replicas": unit
 *                    0's next decision, unit 1's, ..., unit G-1's, then unit 0's next
 *   scar_tx_arb      the units' frames onto the one UDP/IP stream, a whole frame
 *                    at a time, round robin
 *   scar_group_demux the parser's front for G units: a frame goes to the unit its
 *                    header names (byte 51, the group)
 *   scar_skid        a register slice (registered ready too): before the demux, after
 *                    every unit's broadcaster and after the arbiter (a unit's receive
 *                    side has a 256-beat FIFO, scar_dataplane.v). Timing: without them
 *                    the 8-unit build missed by 1.1 ns on Corundum's rx FIFO through
 *                    the demux into the engines (and their ready back) and on a unit's
 *                    FIFO through the arbiter into Corundum's tx FIFO
 *
 * G (CONFIG ENGINES) of the K built units are used; G = 1 is scarHW vanilla.
 */

// ---------------------------------------------------------------- scar_skid
// Two entries: the output register and, while the output is held, one more beat
// taken in the cycle the held output made s_ready fall; s_ready is a register.
module scar_skid #
(
    parameter integer W = 514
)
(
    input  wire          clk,
    input  wire          rst,
    input  wire [W-1:0]  s_data,
    input  wire          s_valid,
    output wire          s_ready,
    output wire [W-1:0]  m_data,
    output wire          m_valid,
    input  wire          m_ready
);
reg [W-1:0] m_reg = {W{1'b0}}, t_reg = {W{1'b0}};
reg         m_v = 1'b0, t_v = 1'b0;
assign s_ready = !t_v;
assign m_data  = m_reg;
assign m_valid = m_v;
always @(posedge clk) begin
    if (m_ready || !m_v) begin
        if (t_v) begin
            m_reg <= t_reg; m_v <= 1'b1; t_v <= 1'b0;
        end else begin
            m_reg <= s_data; m_v <= s_valid;
        end
    end else if (s_valid && !t_v) begin
        t_reg <= s_data; t_v <= 1'b1;
    end
    if (rst) begin m_v <= 1'b0; t_v <= 1'b0; end
end
endmodule

// ---------------------------------------------------------------- scar_req_fifo
module scar_req_fifo #
(
    parameter integer DEPTH = 4                     // requests; 16 beats each (1 KiB)
)
(
    input  wire          clk,
    input  wire          rst,
    // the dispatcher writes a request beat by beat, then commits it
    output wire          o_room,
    input  wire          i_wvalid,
    input  wire [511:0]  i_wdata,
    input  wire          i_wcommit,
    // the engine's side, as scar_req_buffer's: stream the oldest, free it once decided
    output wire          o_avail,
    input  wire          i_rd_start,
    input  wire [5:0]    i_rd_beats,
    output reg  [511:0]  o_rd_data = 512'd0,
    output reg           o_rd_valid = 1'b0,
    input  wire          i_rd_ready,
    output reg           o_rd_last = 1'b0,
    input  wire          i_release
);
localparam integer PW = $clog2(DEPTH);
reg [511:0] mem [0:DEPTH*16-1];
integer mi;
initial for (mi = 0; mi < DEPTH*16; mi = mi + 1) mem[mi] = 512'd0;
reg [PW:0]  count = 0;
reg [PW-1:0] wp = 0, rp = 0;
reg [3:0]   wb = 4'd0;
reg         active = 1'b0;
reg [4:0]   rb = 5'd0;

assign o_room  = count < DEPTH;
assign o_avail = count != 0;

always @(posedge clk) begin
    if (i_wvalid) begin
        mem[{wp, wb}] <= i_wdata;
        wb <= wb + 4'd1;
    end
    if (i_wcommit) begin
        wb <= 4'd0;
        wp <= wp + 1'b1;
    end
    count <= count + (i_wcommit ? 1'b1 : 1'b0) - (i_release ? 1'b1 : 1'b0);
    if (i_release) rp <= rp + 1'b1;

    o_rd_valid <= 1'b0;
    o_rd_last  <= 1'b0;
    if (i_rd_start) begin
        active <= 1'b1;
        rb     <= 5'd0;
    end else if (active && i_rd_ready) begin
        o_rd_data  <= mem[{rp, rb[3:0]}];
        o_rd_valid <= 1'b1;
        o_rd_last  <= (rb == {1'b0, i_rd_beats[4:0]} - 5'd1);
        if (rb == {1'b0, i_rd_beats[4:0]} - 5'd1) active <= 1'b0;
        rb <= rb + 5'd1;
    end
    if (rst) begin
        count <= 0; wp <= 0; rp <= 0; wb <= 4'd0; active <= 1'b0; o_rd_valid <= 1'b0;
    end
end
endmodule

// ---------------------------------------------------------------- scar_rec_fifo
module scar_rec_fifo #
(
    parameter integer DEPTH = 8                     // records; up to 128 beats each
)
(
    input  wire          clk,
    input  wire          rst,
    // the engine's record writer (scar_s2mm's interface)
    output reg           o_room = 1'b0,
    input  wire          i_wvalid,
    input  wire [511:0]  i_wdata,
    input  wire          i_wcommit,
    // the aggregator's side: the oldest record, beat by beat
    output wire          o_avail,
    output wire [7:0]    o_len,                     // its beats
    input  wire          i_rd_en,
    input  wire [6:0]    i_rd_beat,
    output reg  [511:0]  o_rd_data = 512'd0,
    input  wire          i_pop
);
localparam integer PW = $clog2(DEPTH);
reg [511:0] mem [0:DEPTH*128-1];
reg [7:0]   len [0:DEPTH-1];
integer mi;
initial begin
    for (mi = 0; mi < DEPTH*128; mi = mi + 1) mem[mi] = 512'd0;
    for (mi = 0; mi < DEPTH; mi = mi + 1) len[mi] = 8'd0;
end
reg [PW:0]  count = 0;
reg [PW-1:0] wp = 0, rp = 0;
reg [7:0]   wb = 8'd0;

assign o_avail = count != 0;
assign o_len   = len[rp];

always @(posedge clk) begin
    // registered, one record short of full: a record is begun on room and committed later
    o_room <= count < DEPTH - 1;
    if (i_wvalid) begin
        mem[{wp, wb[6:0]}] <= i_wdata;
        wb <= wb + 8'd1;
    end
    if (i_wcommit) begin
        len[wp] <= wb;
        wb <= 8'd0;
        wp <= wp + 1'b1;
    end
    count <= count + (i_wcommit ? 1'b1 : 1'b0) - (i_pop ? 1'b1 : 1'b0);
    if (i_pop) rp <= rp + 1'b1;
    if (i_rd_en) o_rd_data <= mem[{rp, i_rd_beat}];
    if (rst) begin
        count <= 0; wp <= 0; rp <= 0; wb <= 8'd0; o_room <= 1'b0;
    end
end
endmodule

// ---------------------------------------------------------------- scar_dispatcher
module scar_dispatcher #
(
    parameter integer K = 8,
    parameter integer SLOT_PTR_W = 5
)
(
    input  wire                     clk,
    input  wire                     rst,
    input  wire [7:0]               i_units,        // G, 1..K
    input  wire [4:0]               i_vbeats,
    // the proposal buffer (scar_req_buffer)
    input  wire                     i_req_avail,
    input  wire [SLOT_PTR_W-1:0]    i_req_head,
    output reg                      o_rd_start = 1'b0,
    output wire [SLOT_PTR_W-1:0]    o_rd_slot,
    input  wire [511:0]             i_rd_data,
    input  wire                     i_rd_valid,
    output wire                     o_rd_ready,
    input  wire                     i_rd_last,
    output reg                      o_release = 1'b0,
    // the units' request FIFOs
    input  wire [K-1:0]             i_room,
    output reg  [K-1:0]             o_wvalid = {K{1'b0}},
    output reg  [511:0]             o_wdata = 512'd0,
    output reg  [K-1:0]             o_wcommit = {K{1'b0}},
    // the application has broadcast (sticky): every group's sync-start (Alg. 4, line 7)
    output reg                      o_boot = 1'b0,
    output reg  [31:0]              o_cnt_dispatched = 32'd0
);
reg [7:0] t = 8'd0;                                 // the unit the next request goes to
reg       busy = 1'b0;
reg [1:0] cool = 2'd0;                              // the buffer's count settles after a release
assign o_rd_slot  = i_req_head;
assign o_rd_ready = busy;

always @(posedge clk) begin
    o_rd_start <= 1'b0;
    o_release  <= 1'b0;
    o_wvalid   <= {K{1'b0}};
    o_wcommit  <= {K{1'b0}};
    if (i_req_avail) o_boot <= 1'b1;
    if (!busy) begin
        if (i_req_avail && i_room[t] && !o_release && cool == 2'd0) begin
            busy       <= 1'b1;
            o_rd_start <= 1'b1;
        end
    end else if (i_rd_valid) begin
        o_wvalid[t] <= 1'b1;
        o_wdata     <= i_rd_data;
        if (i_rd_last) begin
            busy         <= 1'b0;
            o_release    <= 1'b1;                   // the buffer slot: its copy is in the unit
            o_wcommit[t] <= 1'b0;
            o_cnt_dispatched <= o_cnt_dispatched + 32'd1;
        end
    end
    // the commit follows the last beat by a cycle (the FIFO counts it after the beat)
    if (cool != 2'd0) cool <= cool - 2'd1;
    if (o_release) begin
        cool         <= 2'd2;
        o_wcommit[t] <= 1'b1;
        t <= (t + 8'd1 >= i_units) ? 8'd0 : t + 8'd1;
    end
    if (rst) begin
        busy <= 1'b0; t <= 8'd0; o_boot <= 1'b0; o_cnt_dispatched <= 32'd0;
    end
end
endmodule

// ---------------------------------------------------------------- scar_aggregator
module scar_aggregator #
(
    parameter integer K = 8
)
(
    input  wire                     clk,
    input  wire                     rst,
    input  wire [7:0]               i_units,
    // the units' record FIFOs
    input  wire [K-1:0]             i_avail,
    input  wire [8*K-1:0]           i_len,
    output wire [K-1:0]             o_rd_en,
    output wire [6:0]               o_rd_beat,
    input  wire [512*K-1:0]         i_rd_data,
    output reg  [K-1:0]             o_pop = {K{1'b0}},
    // the decision buffer (scar_s2mm)
    input  wire                     i_room,
    output reg                      o_wvalid = 1'b0,
    output reg  [511:0]             o_wdata = 512'd0,
    output reg                      o_wcommit = 1'b0
);
reg [7:0] u = 8'd0;                                 // the unit whose decision is next
reg       busy = 1'b0, issue = 1'b0, q = 1'b0, q_last = 1'b0;
reg [1:0] cool = 2'd0;                              // a FIFO's count drops a cycle after its pop
reg [7:0] n = 8'd0, b = 8'd0;
assign o_rd_en   = issue ? ({{(K-1){1'b0}}, 1'b1} << u) : {K{1'b0}};
assign o_rd_beat = b[6:0];

always @(posedge clk) begin
    o_pop     <= {K{1'b0}};
    o_wvalid  <= 1'b0;
    o_wcommit <= 1'b0;
    if (cool != 2'd0) cool <= cool - 2'd1;
    if (!busy) begin
        if (i_avail[u] && i_room && cool == 2'd0 && !(|o_pop)) begin
            busy  <= 1'b1;
            issue <= 1'b1;
            n     <= i_len[8*u +: 8];
            b     <= 8'd0;
        end
    end else begin
        if (issue) begin
            if (b + 8'd1 == n) issue <= 1'b0;
            b <= b + 8'd1;
        end
        q      <= issue;
        q_last <= issue && (b + 8'd1 == n);
        if (q) begin
            o_wvalid <= 1'b1;
            o_wdata  <= i_rd_data[512*u +: 512];
        end
        if (q && q_last) begin
            q        <= 1'b0;
            q_last   <= 1'b0;
            busy     <= 1'b0;
            o_pop[u] <= 1'b1;
            cool     <= 2'd2;
            u        <= (u + 8'd1 >= i_units) ? 8'd0 : u + 8'd1;
        end
    end
    // the commit a cycle after the record's last beat
    if (|o_pop) o_wcommit <= 1'b1;
    if (rst) begin
        u <= 8'd0; busy <= 1'b0; issue <= 1'b0; q <= 1'b0; q_last <= 1'b0;
    end
end
endmodule

// ---------------------------------------------------------------- scar_tx_arb
module scar_tx_arb #
(
    parameter integer K = 8,
    parameter integer USER_WIDTH = 17
)
(
    input  wire                     clk,
    input  wire                     rst,
    input  wire [512*K-1:0]         s_tdata,
    input  wire [K-1:0]             s_tvalid,
    output wire [K-1:0]             s_tready,
    input  wire [K-1:0]             s_tlast,
    input  wire [USER_WIDTH-1:0]    s_tuser,        // the same for every unit
    output wire [511:0]             m_tdata,
    output wire [63:0]              m_tkeep,
    output wire                     m_tvalid,
    input  wire                     m_tready,
    output wire                     m_tlast,
    output wire [USER_WIDTH-1:0]    m_tuser
);
reg [7:0] cur = 8'd0;
reg       locked = 1'b0;                            // inside a frame of unit cur
// the next unit with a frame, after c (a function of its arguments only: Icarus)
function [8:0] pick(input [K-1:0] v, input [7:0] c);
    integer k;
    reg [31:0] x;
    begin
        pick = {1'b0, c};
        for (k = K; k >= 1; k = k - 1) begin
            x = (c + k) % K;
            if (v[x]) pick = {1'b1, x[7:0]};
        end
    end
endfunction
wire [8:0] pk  = pick(s_tvalid, cur);
wire [7:0] nxt = pk[7:0];
wire       any = pk[8];
wire [7:0] sel = locked ? cur : nxt;
wire       go  = locked || any;
assign m_tdata  = s_tdata[512*sel +: 512];
assign m_tvalid = go && s_tvalid[sel];
assign m_tlast  = s_tlast[sel];
assign m_tkeep  = {64{1'b1}};
assign m_tuser  = s_tuser;
assign s_tready = (go && m_tready) ? ({{(K-1){1'b0}}, 1'b1} << sel) : {K{1'b0}};
always @(posedge clk) begin
    if (m_tvalid && m_tready) begin
        cur    <= sel;
        locked <= !m_tlast;
    end
    if (rst) begin cur <= 8'd0; locked <= 1'b0; end
end
endmodule

// ---------------------------------------------------------------- scar_group_demux
module scar_group_demux #
(
    parameter integer K = 8
)
(
    input  wire                     clk,
    input  wire                     rst,
    input  wire [7:0]               i_units,
    input  wire [511:0]             s_tdata,
    input  wire                     s_tvalid,
    output wire                     s_tready,
    input  wire                     s_tlast,
    output wire [K-1:0]             m_tvalid,
    input  wire [K-1:0]             m_tready
);
localparam integer OFF_GROUP = 51;
reg       in_frame = 1'b0;
reg [7:0] g_reg = 8'd0;
wire [7:0] g_now = s_tdata[8*OFF_GROUP +: 8];
wire [7:0] g = in_frame ? g_reg : g_now;
wire       ours = g < i_units;                     // a frame for an unused group is dropped
assign m_tvalid = (s_tvalid && ours) ? ({{(K-1){1'b0}}, 1'b1} << g) : {K{1'b0}};
assign s_tready = ours ? m_tready[g] : 1'b1;
always @(posedge clk) begin
    if (s_tvalid && s_tready) begin
        in_frame <= !s_tlast;
        if (!in_frame) g_reg <= g_now;
    end
    if (rst) begin in_frame <= 1'b0; g_reg <= 8'd0; end
end
endmodule

`resetall
