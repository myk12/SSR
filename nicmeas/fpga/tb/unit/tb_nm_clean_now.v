// tb_nm_clean_now - nm_clean_now against the true time, next to mqnic's own copy of the PTP clock in
// the same spread-spectrum core clock (DESIGN.md 12).
//
// Corundum's PHC (ptp_td_phc, 161.13 MHz as on the AU200) feeds two leaves, as on the card: one in a
// clean 322 MHz MAC clock (nm_clean_now's source) and one in the core clock, which is 250 MHz
// down-spread by up to 0.5 % in a 32 kHz triangle (the PCIe reference's spread spectrum). At every core
// edge both copies are compared with the simulation's own time, the PHC's epoch taken from the clean
// leaf. Pass: the new clock's error within +-1.5 ns on average, its peak to peak at most two clean periods
// (6.3 ns) above the clean leaf's own (the leaf's tracking error is the floor); and the old copy's
// peak to peak above 20 ns, i.e. the bench reproduces the error it is meant to remove (nicprobe saw
// +-25..30 ns on the board). Run twice: the clean clock at exactly twice the PHC's (port 0: the same
// QSFP reference) and 100 ppm off it (port 1's own oscillator).
`timescale 1ns / 1fs
`default_nettype none

module tb_nm_clean_now;

parameter real CLEAN_PPM = 0.0;

localparam real PTP_HALF   = 1024.0 / 165.0 / 2.0;            // 6.2061 ns
localparam real CLEAN_HALF = PTP_HALF / 2.0 * (1.0 - CLEAN_PPM * 1e-6);
localparam real CORE_NOM   = 4.0;
localparam real SSC_PERIOD = 1e9 / 32000.0;                    // ns
localparam real SSC_DEPTH  = 0.005;
localparam real T_START    = 150000.0;                         // leaves locked (~90 us)
localparam real T_END      = 450000.0;

reg ptp_clk = 0, clean_clk = 0, core_clk = 0, sample_clk = 0;
reg rst = 1;

always #(PTP_HALF)   ptp_clk    = !ptp_clk;
always #(CLEAN_HALF) clean_clk  = !clean_clk;
always #4.0          sample_clk = !sample_clk;

// the core clock: frequency f0 (1 - d(t)), d a triangle 0 .. SSC_DEPTH
real ph, dsc;
always begin
    ph  = $realtime / SSC_PERIOD;
    ph  = ph - $floor(ph);
    dsc = SSC_DEPTH * (ph < 0.5 ? 2.0 * ph : 2.0 - 2.0 * ph);
    #(CORE_NOM / 2.0 / (1.0 - dsc)) core_clk = !core_clk;
end

initial begin
    #200;
    rst = 0;
end

wire td_sd;
ptp_td_phc #(.PERIOD_NS_NUM(1024), .PERIOD_NS_DENOM(165)) phc_inst (
    .clk(ptp_clk), .rst(rst),
    .input_ts_tod_s(48'd0), .input_ts_tod_ns(30'd0), .input_ts_tod_valid(1'b0), .input_ts_tod_ready(),
    .input_ts_tod_offset_ns(30'd0), .input_ts_tod_offset_valid(1'b0), .input_ts_tod_offset_ready(),
    .input_ts_rel_ns(48'd0), .input_ts_rel_valid(1'b0), .input_ts_rel_ready(),
    .input_ts_rel_offset_ns(32'd0), .input_ts_rel_offset_valid(1'b0), .input_ts_rel_offset_ready(),
    .input_ts_offset_fns(32'd0), .input_ts_offset_valid(1'b0), .input_ts_offset_ready(),
    .input_period_ns(8'd0), .input_period_fns(32'd0), .input_period_valid(1'b0), .input_period_ready(),
    .input_drift_num(16'd0), .input_drift_denom(16'd0), .input_drift_valid(1'b0), .input_drift_ready(),
    .ptp_td_sdo(td_sd), .output_pps(), .output_pps_str()
);

wire [47:0] clean_ts, core_ts;
wire clean_locked, core_locked;

ptp_td_leaf #(.TS_REL_EN(1), .TS_TOD_EN(0), .TS_FNS_W(16), .TS_REL_NS_W(32), .TS_TOD_S_W(48), .TS_REL_W(48),
              .TS_TOD_W(96), .TD_SDI_PIPELINE(0))
clean_leaf (
    .clk(clean_clk), .rst(rst), .sample_clk(sample_clk), .ptp_clk(ptp_clk), .ptp_rst(rst), .ptp_td_sdi(td_sd),
    .output_ts_rel(clean_ts), .output_ts_rel_step(), .output_ts_tod(), .output_ts_tod_step(),
    .output_pps(), .output_pps_str(), .locked(clean_locked)
);

ptp_td_leaf #(.TS_REL_EN(1), .TS_TOD_EN(0), .TS_FNS_W(16), .TS_REL_NS_W(32), .TS_TOD_S_W(48), .TS_REL_W(48),
              .TS_TOD_W(96), .TD_SDI_PIPELINE(0))
core_leaf (
    .clk(core_clk), .rst(rst), .sample_clk(sample_clk), .ptp_clk(ptp_clk), .ptp_rst(rst), .ptp_td_sdi(td_sd),
    .output_ts_rel(core_ts), .output_ts_rel_step(), .output_ts_tod(), .output_ts_tod_step(),
    .output_pps(), .output_pps_str(), .locked(core_locked)
);

// the old copy, exactly as the app block registers it
reg [31:0] old_now_reg = 0;
always @(posedge core_clk) old_now_reg <= core_ts[16 +: 32];

wire [31:0] new_now;
wire        new_valid;
nm_clean_now dut (
    .cclk(clean_clk), .i_cts(clean_ts),
    .clk(core_clk), .rst(rst), .i_fallback(old_now_reg), .o_now(new_now), .o_valid(new_valid)
);

// the PHC's epoch in simulation time: the clean leaf's value minus the time of its edge
real off_sum = 0.0; integer off_n = 0;
always @(posedge clean_clk)
    if ($realtime > T_START - 20000.0 && $realtime < T_START) begin
        off_sum = off_sum + ($itor(clean_ts[16 +: 32]) + $itor(clean_ts[15:0]) / 65536.0 - $realtime);
        off_n = off_n + 1;
    end

// the clean leaf's own error at its edges (its register holds the value of the previous clean edge): the
// floor under nm_clean_now's, which only adds its quantisation to it
real c_tprev = 0.0, c_sum = 0, c_sq = 0, c_min = 1e9, c_max = -1e9, ce;
integer cn = 0;
always @(posedge clean_clk) begin
    if ($realtime >= T_START && $realtime < T_END) begin
        ce = ($itor(clean_ts[16 +: 32]) + $itor(clean_ts[15:0]) / 65536.0) - (c_tprev + off_sum / off_n);
        c_sum = c_sum + ce; c_sq = c_sq + ce * ce;
        if (ce < c_min) c_min = ce;
        if (ce > c_max) c_max = ce;
        cn = cn + 1;
    end
    c_tprev = $realtime;
end

// both copies mean "the time at the previous core edge" (the register holds the leaf's value of that edge)
real t_prev = 0.0, off, e;
real n_sum = 0, n_sq = 0, n_min = 1e9, n_max = -1e9;
real o_sum = 0, o_sq = 0, o_min = 1e9, o_max = -1e9;
integer n = 0, fails = 0;
always @(posedge core_clk) begin
    if ($realtime >= T_START && $realtime < T_END) begin
        off = off_sum / off_n;
        if (!new_valid) fails = fails + 1;
        e = $itor(new_now) - (t_prev + off);
        n_sum = n_sum + e; n_sq = n_sq + e * e;
        if (e < n_min) n_min = e;
        if (e > n_max) n_max = e;
        e = $itor(old_now_reg) - (t_prev + off);
        o_sum = o_sum + e; o_sq = o_sq + e * e;
        if (e < o_min) o_min = e;
        if (e > o_max) o_max = e;
        n = n + 1;
    end
    t_prev = $realtime;
end

real n_mean, o_mean, c_mean;
initial begin
    #(T_END + 100.0);
    n_mean = n_sum / n; o_mean = o_sum / n;
    $display("  clean clock %0.1f ppm off 2 x PHC, %0d core edges over %0.0f us, leaves locked %0d %0d",
             CLEAN_PPM, n, (T_END - T_START) / 1000.0, clean_locked, core_locked);
    c_mean = c_sum / cn;
    $display("  clean leaf   : mean %7.2f  sd %6.2f  min %7.2f  max %7.2f  p-p %6.2f ns (at its own edges)",
             c_mean, $sqrt(c_sq / cn - c_mean * c_mean), c_min, c_max, c_max - c_min);
    $display("  nm_clean_now : mean %7.2f  sd %6.2f  min %7.2f  max %7.2f  p-p %6.2f ns",
             n_mean, $sqrt(n_sq / n - n_mean * n_mean), n_min, n_max, n_max - n_min);
    $display("  old core copy: mean %7.2f  sd %6.2f  min %7.2f  max %7.2f  p-p %6.2f ns",
             o_mean, $sqrt(o_sq / n - o_mean * o_mean), o_min, o_max, o_max - o_min);
    if (fails)                         begin $display("FAIL: not valid on %0d edges", fails); $finish; end
    if (n_mean > 1.5 || n_mean < -1.5) begin $display("FAIL: mean error"); $finish; end
    // quantisation adds at most two clean periods (6.2 ns) to the leaf's own spread
    if (n_max - n_min > (c_max - c_min) + 6.3) begin $display("FAIL: peak to peak"); $finish; end
    if (o_max - o_min < 20.0)          begin $display("FAIL: the bench does not reproduce the spread-spectrum error"); $finish; end
    $display("ALL TESTS PASSED");
    $finish;
end

endmodule
