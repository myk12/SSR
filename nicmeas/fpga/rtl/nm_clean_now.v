// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * nm_clean_now - the relative PTP clock's ns in the core clock domain, without
 * the core clock's spread-spectrum error (DESIGN.md 12).
 *
 * Why: Corundum's core clock is the PCIe user clock, made from the slot's
 * 100 MHz reference, which the host spreads (down-spread up to 0.5 %, a
 * ~33 kHz triangle). mqnic's copy of the PTP clock in that domain
 * (ptp_sync_ts_rel, a ptp_td_leaf) follows the mean frequency but not the
 * sweep, so a stamp read from it is off by +-25..30 ns at ~33 kHz (nicprobe's
 * README). Every segment from a core-clock stamp to a MAC stamp carried it.
 * The MAC clocks come from the QSFP reference and do not spread.
 *
 * How: count cycles of a clean clock (a port's MAC clock, which has its own
 * leaf) and hand the count to the core clock in Gray code: one bit changes
 * per cycle, so two synchronising flip-flops give either the old or the new
 * count, never a mix. Every 2^SNAP_LOG2 clean cycles the clean side also
 * latches (count, leaf's ns) together and toggles a flag; the core takes the
 * pair once the flag has crossed (the pair is stable for 2^SNAP_LOG2 cycles).
 * The core then converts the count it sees into ns:
 *
 *   now = ts_ref + (cnt - cnt_ref) x (ts_ref - ts_prev) / 2^SNAP_LOG2
 *
 * i.e. the clean clock's period is measured from the last two pairs, so
 * neither the clock's nominal frequency nor its crystal's offset enters.
 * The error is the count's quantisation (one clean period, 3.1 ns at
 * 322 MHz) plus which side of a transition the synchroniser lands on (one
 * more), against +-25..30 ns before. The core's own clock only times the
 * fixed pipeline below (6 cycles, ~0.1 ns of spread-spectrum variation).
 *
 * Alternatives rejected: carrying the 48-bit ns across with a toggle each
 * cycle (multi-bit, cannot be read safely while it changes; an async FIFO
 * would add a variable wait of a cycle on each side); stamping each event in
 * the MAC clock and sending the value back (a round trip of ~6 core cycles,
 * too late for nm_stamp, which writes the stamp into the next beat);
 * disabling spread spectrum in the host's firmware (not ours to change).
 *
 * Latency: o_now at a core edge is the clean count seen at the edge 6 cycles
 * earlier, which on average lies half a clean period after that count's
 * leaf value. LAG_PS adds both back, so o_now means what the old
 * now_core_reg meant: the time at the previous core edge. By count that is 5
 * core cycles of 4.01 ns (the spread clock's mean) + half of 3.103 ns = 21.6
 * ns; the bench (tb_nm_clean_now) found the new clock's mean 1.45 ns below
 * the old copy's with it, so LAG_PS = 23.05 ns makes the two agree on
 * average and the segments measured before stay comparable.
 *
 * Until two pairs have arrived o_now is i_fallback (the old copy).
 */

`resetall
`timescale 1ns / 1ps
`default_nettype none

module nm_clean_now #(
    parameter integer CNT_W     = 12,     // > SNAP_LOG2 + 2: a count wraps every 2^CNT_W clean cycles
    parameter integer SNAP_LOG2 = 8,      // a pair every 256 clean cycles (0.8 us at 322 MHz)
    parameter integer LAG_PS    = 23050
)
(
    // the clean clock: a MAC clock and its leaf's relative time, {ns[31:0], fns[15:0]}
    input  wire          cclk,
    input  wire [47:0]   i_cts,

    // the core clock
    input  wire          clk,
    input  wire          rst,
    input  wire [31:0]   i_fallback,
    output wire [31:0]   o_now,
    output wire          o_valid
);

localparam [47:0] LAG_FNS = (LAG_PS * 64'd65536 + 500) / 1000;

initial begin
    if (CNT_W < SNAP_LOG2 + 3) begin
        $error("nm_clean_now: CNT_W must exceed SNAP_LOG2 + 2");
        $finish;
    end
end

function [CNT_W-1:0] bin2gray(input [CNT_W-1:0] b);
    bin2gray = b ^ (b >> 1);
endfunction
function [CNT_W-1:0] gray2bin(input [CNT_W-1:0] g);
    integer i;
    begin
        gray2bin[CNT_W-1] = g[CNT_W-1];
        for (i = CNT_W-2; i >= 0; i = i - 1)
            gray2bin[i] = gray2bin[i+1] ^ g[i];
    end
endfunction

// ---- clean side: the count, its Gray code (always gray(cnt)), and the pairs
reg [CNT_W-1:0] c_cnt_reg  = {CNT_W{1'b0}};
// DONT_TOUCH: these four are the sources of the clock crossings, and syn/nm_clean_now.tcl finds them by name.
// Without it the tools rename them: build4 / build5 merged c_gray_reg[11] with c_cnt_reg[11] (the top Gray bit
// is the top binary bit), the placer replicated it as c_cnt_reg_reg[11]_replica, the constraint missed that
// name, and the one path was timed as synchronous (the only failing endpoint, -1.8 ns).
(* DONT_TOUCH = "TRUE" *) reg [CNT_W-1:0] c_gray_reg = {CNT_W{1'b0}};
(* DONT_TOUCH = "TRUE" *) reg [CNT_W-1:0] c_snap_cnt_reg = {CNT_W{1'b0}};
(* DONT_TOUCH = "TRUE" *) reg [47:0]      c_snap_ts_reg  = 48'd0;
(* DONT_TOUCH = "TRUE" *) reg             c_snap_tgl_reg = 1'b0;

always @(posedge cclk) begin
    c_cnt_reg  <= c_cnt_reg + 1'b1;
    c_gray_reg <= bin2gray(c_cnt_reg + 1'b1);
    // the count and the leaf's value of the same cycle
    if (c_cnt_reg[SNAP_LOG2-1:0] == {SNAP_LOG2{1'b0}}) begin
        c_snap_cnt_reg <= c_cnt_reg;
        c_snap_ts_reg  <= i_cts;
        c_snap_tgl_reg <= !c_snap_tgl_reg;
    end
end

// ---- core side
(* ASYNC_REG = "TRUE" *) reg [CNT_W-1:0] gray_sync1_reg = {CNT_W{1'b0}};
(* ASYNC_REG = "TRUE" *) reg [CNT_W-1:0] gray_sync2_reg = {CNT_W{1'b0}};
(* ASYNC_REG = "TRUE" *) reg             tgl_sync1_reg  = 1'b0;
(* ASYNC_REG = "TRUE" *) reg             tgl_sync2_reg  = 1'b0;
reg             tgl_seen_reg = 1'b0;

// the pair as the core first takes it: registers of their own that nothing else may be merged into, so that
// the crossing ends here and the arithmetic below is core-clock logic (build3 failed timing without them:
// synthesis pulled the subtraction of per_reg into the multiplier's DSP, and the path from the clean side
// into the DSP was timed as synchronous)
(* DONT_TOUCH = "TRUE" *) reg [CNT_W-1:0] cap_cnt_reg = {CNT_W{1'b0}};
(* DONT_TOUCH = "TRUE" *) reg [47:0]      cap_ts_reg  = 48'd0;
reg             cap_valid_reg = 1'b0;

reg [CNT_W-1:0] cnt_reg     = {CNT_W{1'b0}};   // the clean count, binary
reg [CNT_W-1:0] ref_cnt_reg = {CNT_W{1'b0}};
reg [47:0]      ref_ts_reg  = 48'd0;
reg [26:0]      per_reg     = 27'd0;           // ts_ref - ts_prev, in 2^-16 ns: 2^SNAP_LOG2 clean periods
reg [1:0]       pairs_reg   = 2'd0;

reg signed [CNT_W-1:0] d_reg   = {CNT_W{1'b0}};
reg [47:0]      ts1_reg  = 48'd0;
reg [26:0]      per1_reg = 27'd0;
reg signed [CNT_W+27:0] prod_reg  = 0;
reg signed [CNT_W+27:0] prod2_reg = 0;
reg [47:0]      ts2_reg  = 48'd0;
reg [47:0]      ts3_reg  = 48'd0;
reg [47:0]      now_reg  = 48'd0;
reg [2:0]       valid_pipe_reg = 3'd0;
// the correction, sign-extended to 48 bits on its own: in one expression with the unsigned ts3_reg the
// product would be taken as unsigned and shifted logically
wire signed [47:0] adj = prod2_reg >>> SNAP_LOG2;
reg             valid_reg = 1'b0;

always @(posedge clk) begin
    gray_sync1_reg <= c_gray_reg;
    gray_sync2_reg <= gray_sync1_reg;
    tgl_sync1_reg  <= c_snap_tgl_reg;
    tgl_sync2_reg  <= tgl_sync1_reg;
    tgl_seen_reg   <= tgl_sync2_reg;

    cnt_reg <= gray2bin(gray_sync2_reg);

    cap_valid_reg <= 1'b0;
    if (tgl_sync2_reg != tgl_seen_reg) begin
        // the pair has been stable for at least a core cycle by now
        cap_cnt_reg   <= c_snap_cnt_reg;
        cap_ts_reg    <= c_snap_ts_reg;
        cap_valid_reg <= 1'b1;
    end
    if (cap_valid_reg) begin
        // reference count, reference time and period change together, so the pipeline below never mixes pairs
        ref_cnt_reg <= cap_cnt_reg;
        ref_ts_reg  <= cap_ts_reg;
        per_reg     <= cap_ts_reg - ref_ts_reg;
        if (pairs_reg != 2'd3)
            pairs_reg <= pairs_reg + 1'b1;
    end

    // stage 1: clean cycles since the reference pair (may be slightly negative right after a new pair)
    d_reg    <= cnt_reg - ref_cnt_reg;
    ts1_reg  <= ref_ts_reg;
    per1_reg <= per_reg;
    // stages 2-3: the product (a DSP with its output register)
    prod_reg  <= d_reg * $signed({1'b0, per1_reg});
    ts2_reg   <= ts1_reg;
    prod2_reg <= prod_reg;
    ts3_reg   <= ts2_reg;
    // stage 4
    now_reg   <= ts3_reg + adj + LAG_FNS;

    valid_pipe_reg <= {valid_pipe_reg[1:0], pairs_reg >= 2'd2};
    valid_reg      <= valid_pipe_reg[2];

    if (rst) begin
        pairs_reg      <= 2'd0;
        valid_pipe_reg <= 3'd0;
        valid_reg      <= 1'b0;
        cap_valid_reg  <= 1'b0;
    end
end

assign o_now   = valid_reg ? now_reg[47:16] : i_fallback;
assign o_valid = valid_reg;

endmodule

`resetall
