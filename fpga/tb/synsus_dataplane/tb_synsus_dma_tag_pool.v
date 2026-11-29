`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * tb_synsus_dma_tag_pool - the fence, on its own, before anything depends on it
 *
 * docs/speculative_delivery.md section 13 says this is the piece to build
 * carefully: everything downstream assumes the fence is correct, and a fence
 * that is subtly wrong produces a bug that only appears under load and looks
 * like a peer problem.
 *
 * Completions come in issue order (Corundum's dma_if_pcie_wr) and never with an
 * error, so that is all this bench drives. The tests that matter are T3 (one
 * unit with several descriptors out, released one by one) and T7 (allocate and
 * complete the same unit in one cycle). A unit is the meta's low bits.
 */

module tb_synsus_dma_tag_pool;

localparam integer TAG_COUNT  = 8;
localparam integer TAG_WIDTH  = 16;
localparam [15:0]  TAG_BASE   = 16'h0040;   // id field is bits [2:0]
localparam integer UNIT_COUNT = 4;
localparam integer META_WIDTH = 8;

localparam integer ID_W       = 3;
localparam integer UNIT_SEL_W = 2;
localparam integer TAG_CNT_W  = 4;

localparam integer CLK_PERIOD = 4;

// ---------------------------------------------------------------- clock / reset
reg clk = 1'b0;
reg rst = 1'b1;
always #(CLK_PERIOD/2) clk = ~clk;

initial begin
    repeat (4) @(posedge clk);
    rst = 1'b0;
end

// ---------------------------------------------------------------- DUT
reg                   alloc_valid = 1'b0;
reg  [META_WIDTH-1:0] alloc_meta  = 0;
wire                  alloc_ready;
wire [TAG_WIDTH-1:0]  alloc_tag;

reg                   cpl_valid = 1'b0;
reg  [TAG_WIDTH-1:0]  cpl_tag   = 0;
wire                  cpl_hit;
wire [UNIT_SEL_W-1:0] cpl_unit;
wire [META_WIDTH-1:0] cpl_meta;

wire [UNIT_COUNT-1:0] unit_idle;
wire [31:0]           n_alloc, n_cpl;
wire [TAG_CNT_W-1:0]  n_high;

synsus_dma_tag_pool #(
    .TAG_COUNT  (TAG_COUNT),
    .TAG_WIDTH  (TAG_WIDTH),
    .TAG_BASE   (TAG_BASE),
    .UNIT_COUNT (UNIT_COUNT),
    .META_WIDTH (META_WIDTH)
) dut (
    .clk           (clk),
    .rst           (rst),
    .i_alloc_valid (alloc_valid),
    .i_alloc_meta  (alloc_meta),
    .o_alloc_ready (alloc_ready),
    .o_alloc_tag   (alloc_tag),
    .i_cpl_valid   (cpl_valid),
    .i_cpl_tag     (cpl_tag),
    .o_cpl_hit     (cpl_hit),
    .o_cpl_unit    (cpl_unit),
    .o_cpl_meta    (cpl_meta),
    .o_unit_idle   (unit_idle),
    .o_alloc_count (n_alloc),
    .o_cpl_count   (n_cpl),
    .o_high_water  (n_high)
);

// ---------------------------------------------------------------- bookkeeping
integer checks = 0;
integer errors = 0;

task check(input cond, input [8*96-1:0] msg);
begin
    checks = checks + 1;
    if (cond !== 1'b1) begin
        errors = errors + 1;
        $display("  \033[31mFAIL\033[0m [%0t] %0s", $time, msg);
    end
end
endtask

task banner(input [8*96-1:0] msg);
begin
    $display("");
    $display("---- %0s", msg);
end
endtask

// ---------------------------------------------------------------- drivers
// alloc_do returns the tag the pool handed out. o_alloc_tag is combinational,
// so it is sampled BEFORE the edge that consumes it. The meta's low bits are
// the unit: alloc_do(u, m) allocates under meta {m's high bits, u}.
task alloc_do(input [UNIT_SEL_W-1:0] u, input [META_WIDTH-1:0] m, output [TAG_WIDTH-1:0] t);
begin
    @(negedge clk);
    alloc_valid = 1'b1;
    alloc_meta  = {m[META_WIDTH-1:UNIT_SEL_W], u};
    #0;
    t = alloc_tag;
    @(posedge clk);
    @(negedge clk);
    alloc_valid = 1'b0;
end
endtask

task cpl_do(input [TAG_WIDTH-1:0] t);
begin
    @(negedge clk);
    cpl_valid = 1'b1;
    cpl_tag   = t;
    @(posedge clk);
    @(negedge clk);
    cpl_valid = 1'b0;
end
endtask

// ---------------------------------------------------------------- watchdog
initial begin
    #200000;
    $display("");
    $display("\033[31mTIMEOUT\033[0m - the bench never finished");
    $finish;
end

// ---------------------------------------------------------------- tests
reg [TAG_WIDTH-1:0] t0, t1, t2, t3, tx;
reg [TAG_WIDTH-1:0] held [0:TAG_COUNT-1];
integer k;
reg seen_dup;
integer j;

initial begin : main
    @(negedge rst);
    repeat (2) @(posedge clk);

    // ------------------------------------------------------------------ T1
    banner("T1  allocate: distinct tags, correct base, ready falls when full");
    seen_dup = 1'b0;
    for (k = 0; k < TAG_COUNT; k = k + 1) begin
        check(alloc_ready, "pool said full before TAG_COUNT allocations");
        alloc_do(k[UNIT_SEL_W-1:0] & 2'b11, k[META_WIDTH-1:0], held[k]);
        check((held[k] & ~{{(TAG_WIDTH-ID_W){1'b0}}, {ID_W{1'b1}}}) == TAG_BASE,
              "issued tag does not carry TAG_BASE");
        for (j = 0; j < k; j = j + 1)
            if (held[j] == held[k]) seen_dup = 1'b1;
    end
    check(!seen_dup, "the pool issued the same tag twice");
    check(!alloc_ready, "pool still ready after TAG_COUNT allocations");
    check(n_alloc == TAG_COUNT, "alloc_count wrong");
    check(n_high == TAG_COUNT, "high_water did not reach TAG_COUNT");

    // ------------------------------------------------------------------ T2
    banner("T2  the fence: a unit is busy from allocation until its last completion");
    // Units 0..3 each hold two tags (k and k+4 map to units 0..3 twice).
    check(unit_idle == 4'b0000, "every unit should be busy here");
    for (k = 0; k < TAG_COUNT; k = k + 1)
        cpl_do(held[k]);
    repeat (2) @(posedge clk);
    check(unit_idle == 4'b1111, "every unit should be idle after all completions");
    check(n_cpl == TAG_COUNT, "cpl_count wrong");
    check(alloc_ready, "tags were not returned to the free list");

    // ------------------------------------------------------------------ T3
    banner("T3  one unit, three descriptors out, completed in issue order");
    alloc_do(2'd1, 8'hA1, t0);
    alloc_do(2'd1, 8'hA2, t1);
    alloc_do(2'd1, 8'hA3, t2);
    repeat (2) @(posedge clk);
    check(unit_idle[1] == 1'b0, "unit 1 should be busy with three descriptors");

    cpl_do(t0);
    repeat (2) @(posedge clk);
    check(unit_idle[1] == 1'b0, "unit 1 went idle with two descriptors still out");
    cpl_do(t1);
    repeat (2) @(posedge clk);
    check(unit_idle[1] == 1'b0, "unit 1 went idle with one descriptor still out");
    cpl_do(t2);
    repeat (2) @(posedge clk);
    check(unit_idle[1] == 1'b1, "unit 1 did not go idle after the last completion");

    // ------------------------------------------------------------------ T4
    banner("T4  units are independent");
    alloc_do(2'd0, 8'h10, t0);
    alloc_do(2'd3, 8'h30, t3);
    repeat (2) @(posedge clk);
    check(unit_idle == 4'b0110, "only units 0 and 3 should be busy");
    cpl_do(t0);
    repeat (2) @(posedge clk);
    check(unit_idle == 4'b0111, "unit 0 should be idle, unit 3 still busy");
    cpl_do(t3);
    repeat (2) @(posedge clk);
    check(unit_idle == 4'b1111, "both units should be idle");

    // ------------------------------------------------------------------ T5
    banner("T5  a completion reports its unit and meta");
    alloc_do(2'd2, 8'h5C, t0);
    @(negedge clk);
    cpl_valid = 1'b1; cpl_tag = t0;
    #0;
    check(cpl_hit,                "a completion did not hit");
    check(cpl_unit == 2'd2,       "completion reported the wrong unit");
    check(cpl_meta == 8'h5E,      "completion reported the wrong meta");
    @(posedge clk); @(negedge clk);
    cpl_valid = 1'b0;
    repeat (2) @(posedge clk);
    check(unit_idle[2] == 1'b1,   "the completion did not free its unit");

    // ------------------------------------------------------------------ T7
    banner("T7  allocate and complete the SAME unit in one cycle");
    alloc_do(2'd1, 8'hE1, t0);
    repeat (2) @(posedge clk);
    check(unit_idle[1] == 1'b0, "unit 1 should be busy");

    // one in, one out, same edge: the count must not move, and the unit must
    // NOT appear idle - there is still exactly one descriptor outstanding.
    @(negedge clk);
    alloc_valid = 1'b1; alloc_meta = 8'hE1;
    #0; t1 = alloc_tag;
    cpl_valid = 1'b1; cpl_tag = t0;
    @(posedge clk);
    @(negedge clk);
    alloc_valid = 1'b0; cpl_valid = 1'b0;
    repeat (2) @(posedge clk);
    check(unit_idle[1] == 1'b0, "simultaneous alloc+completion wrongly opened the fence");
    check(t1 != t0,             "the pool reused a tag in the same cycle it was freed");
    cpl_do(t1);
    repeat (2) @(posedge clk);
    check(unit_idle[1] == 1'b1, "unit 1 did not go idle after the second completion");

    // ------------------------------------------------------------------ T8
    banner("T8  negative control: the fence really does gate");
    // If o_unit_idle were wired to a constant 1 - the shape of a broken fence -
    // every assertion above that expects a LOW would pass anyway. This restates
    // one of them as an explicit count so a constant-1 implementation is caught.
    alloc_do(2'd3, 8'h01, t0);
    alloc_do(2'd3, 8'h02, t1);
    repeat (2) @(posedge clk);
    check(unit_idle[3] === 1'b0, "fence open with two descriptors outstanding (constant-1 fence?)");
    cpl_do(t0);
    repeat (2) @(posedge clk);
    check(unit_idle[3] === 1'b0, "fence open with one descriptor outstanding");
    cpl_do(t1);
    repeat (2) @(posedge clk);
    check(unit_idle[3] === 1'b1, "fence never closed (constant-0 fence?)");

    // ------------------------------------------------------------------ report
    $display("");
    $display("================================================================");
    $display("  tb_synsus_dma_tag_pool: %0d checks, %0d failures", checks, errors);
    $display("  alloc=%0d cpl=%0d high_water=%0d", n_alloc, n_cpl, n_high);
    if (errors == 0) $display("  \033[32mPASS\033[0m");
    else             $display("  \033[31mFAIL\033[0m");
    $display("================================================================");
    $finish;
end

// ---------------------------------------------------------------- waveform
initial begin
    if (!$test$plusargs("nodump")) begin
        $dumpfile($sformatf("%s/tb_synsus_dma_tag_pool.vcd", `SYNSUS_TB_BUILD));
        $dumpvars(0, tb_synsus_dma_tag_pool);
    end
end

endmodule

`resetall
