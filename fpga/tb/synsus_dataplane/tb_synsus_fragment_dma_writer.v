`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * tb_synsus_fragment_dma_writer - the head pops, the address, the tag round trip, the
 * fence from the stage to the completion, and the one thing that can go wrong:
 * no tag.
 *
 * THE ENGINE MODEL
 *   Takes descriptors when it feels like it (a ready pattern the test sets),
 *   records every one it took, and completes them in the order it took them,
 *   all at once or one at a time, never with an error: Corundum's
 *   dma_if_pcie_wr does exactly that.
 *
 * NEGATIVE CONTROLS (edit rtl/synsus_fragment_dma_writer.v, never this file)
 *   host_addr without page_off                W1 address
 *   region_index = ridx + node (no multiply)  W1 address
 *   ridx taken from the top of round_id       W1 address
 *   issue without out_free                    W3 a descriptor is overwritten unseen
 *   issue without tag_free                    W4 more than TAG_COUNT in flight
 *   the fence counted from issue, not i_staged  W11, W12 a unit idle with a frame unissued
 *   the fence's staged+completed case as +1   W13 the unit never goes idle again
 */

module tb_synsus_fragment_dma_writer;

localparam integer DMA_ADDR_WIDTH = 64;
localparam integer DMA_LEN_WIDTH  = 16;
// AU200 widths: 13-bit tags, 1-bit ram_sel (0 = the staging RAM), 17-bit RAM.
localparam integer DMA_TAG_WIDTH  = 13;
localparam integer RAM_SEL_WIDTH  = 1;
localparam integer RAM_ADDR_WIDTH = 17;
localparam [0:0]   RAM_SEL        = 1'b0;
localparam integer N              = 3;
localparam integer PAGE_SHIFT     = 10;     // 1 KiB pages
// The geometry is a run-time input (CFG_PAY_GEOMETRY); W1-W8 run at a
// region of 16 pages and a ring of 256 rounds, W9 at another.
reg [4:0]  region_shift = 5'd15;
reg [4:0]  depth_log2   = 5'd8;
reg [47:0] ptp_tod      = 48'd0;
reg [63:0] q_round      = 64'd0;
wire [31:0] q_landed;
localparam integer TAG_COUNT      = 4;      // small, so starvation is reachable
localparam integer UNIT_COUNT     = 4;
localparam integer SLOT_PTR_W     = 4;

localparam [63:0] RING_BASE = 64'h0000_0001_0000_0000;

reg clk = 1'b0, rst = 1'b1;
always #2 clk = ~clk;
initial begin repeat (4) @(posedge clk); rst = 1'b0; end

integer checks = 0, errors = 0;
task check(input cond, input [8*96-1:0] msg);
begin
    checks = checks + 1;
    if (cond !== 1'b1) begin errors = errors + 1; $display("  FAIL [%0t] %0s", $time, msg); end
end
endtask
task banner(input [8*96-1:0] msg); begin $display(""); $display("---- %0s", msg); end endtask

// ---------------------------------------------------------------- DUT
reg                       enable = 1'b1;
reg                       head_valid = 1'b0;
reg  [RAM_ADDR_WIDTH-1:0] head_addr  = 0;
reg  [DMA_LEN_WIDTH-1:0]  head_len   = 0;
reg  [63:0]               head_round = 0;
reg  [7:0]                head_node  = 0;
reg  [15:0]               head_frag  = 0;
wire                      head_pop;

wire                      desc_done;
wire [UNIT_COUNT-1:0]     unit_idle;

wire [DMA_ADDR_WIDTH-1:0] d_addr;
wire [RAM_SEL_WIDTH-1:0]  d_sel;
wire [RAM_ADDR_WIDTH-1:0] d_ram;
wire [DMA_LEN_WIDTH-1:0]  d_len;
wire [DMA_TAG_WIDTH-1:0]  d_tag;
wire                      d_valid;
reg                       d_ready = 1'b1;

reg  [DMA_TAG_WIDTH-1:0]  st_tag   = 0;
reg                       st_valid = 1'b0;

wire [31:0] c_desc, c_cpl, c_starve;
wire [2:0]  c_hw;

synsus_fragment_dma_writer #(
    .DMA_ADDR_WIDTH(DMA_ADDR_WIDTH), .DMA_LEN_WIDTH(DMA_LEN_WIDTH), .DMA_TAG_WIDTH(DMA_TAG_WIDTH),
    .RAM_SEL_WIDTH(RAM_SEL_WIDTH), .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH), .P_RAM_SEL(RAM_SEL),
    .P_PAGE_SHIFT(PAGE_SHIFT), .P_REGION_SHIFT_MAX(17), .P_HOST_DEPTH_LOG2_MAX(12),
    .TAG_COUNT(TAG_COUNT), .UNIT_COUNT(UNIT_COUNT), .P_STAGE_SLOTS(16)
) dut (
    .clk(clk), .rst(rst),
    .i_enable(enable), .i_ring_base(RING_BASE), .i_cfg_node_count(N),
    .i_cfg_region_shift(region_shift), .i_cfg_depth_log2(depth_log2), .i_ptp_tod(ptp_tod),
    .i_staged(staged), .i_staged_round_id(staged_round),
    .i_q_round(q_round), .o_q_landed_ts(q_landed),
    .i_head_valid(head_valid), .i_head_addr(head_addr), .i_head_len(head_len),
    .i_head_round_id(head_round), .i_head_node_id(head_node), .i_head_frag_idx(head_frag),
    .o_head_pop(head_pop),
    .o_desc_done(desc_done),
    .o_unit_idle(unit_idle),
    .m_axis_dma_write_desc_dma_addr(d_addr), .m_axis_dma_write_desc_ram_sel(d_sel),
    .m_axis_dma_write_desc_ram_addr(d_ram), .m_axis_dma_write_desc_len(d_len),
    .m_axis_dma_write_desc_tag(d_tag), .m_axis_dma_write_desc_valid(d_valid),
    .m_axis_dma_write_desc_ready(d_ready),
    .s_axis_dma_write_desc_status_tag(st_tag),
    .s_axis_dma_write_desc_status_valid(st_valid),
    .o_desc_count(c_desc), .o_cpl_count(c_cpl),
    .o_starve_count(c_starve), .o_high_water(c_hw)
);

// ---------------------------------------------------------------- head driver
// A queue of frames the "stage" holds. Each is announced once on i_staged, one
// a cycle, as synsus_fragment_stage does on its commit cycle, and only then
// reaches the head. The head is whatever is at hq_rd; a pop advances it.
localparam integer HQ = 64;
reg [63:0] hq_round [0:HQ-1];
reg [7:0]  hq_node  [0:HQ-1];
reg [15:0] hq_frag  [0:HQ-1];
reg [15:0] hq_len   [0:HQ-1];
reg [SLOT_PTR_W-1:0] hq_slot [0:HQ-1];
integer hq_wr = 0, hq_rd = 0, hq_ann = 0;
reg        staged       = 1'b0;
reg [63:0] staged_round = 64'd0;

task stage_frame(input [63:0] round, input [7:0] node, input [15:0] frag, input [15:0] len);
begin
    hq_round[hq_wr % HQ] = round;
    hq_node [hq_wr % HQ] = node;
    hq_frag [hq_wr % HQ] = frag;
    hq_len  [hq_wr % HQ] = len;
    hq_slot [hq_wr % HQ] = hq_wr[SLOT_PTR_W-1:0];
    hq_wr = hq_wr + 1;
end
endtask

always @(posedge clk) begin
    if (head_pop) hq_rd <= hq_rd + 1;
    staged <= 1'b0;
    if (hq_ann != hq_wr) begin
        staged       <= 1'b1;
        staged_round <= hq_round[hq_ann % HQ];
        hq_ann       <= hq_ann + 1;
    end
end
always @* begin
    head_valid = (hq_rd != hq_ann);
    head_round = hq_round[hq_rd % HQ];
    head_node  = hq_node [hq_rd % HQ];
    head_frag  = hq_frag [hq_rd % HQ];
    head_len   = hq_len  [hq_rd % HQ];
    head_addr  = {hq_slot[hq_rd % HQ], 11'd0};
end

// ---------------------------------------------------------------- engine model
localparam integer EQ = 64;
reg [DMA_TAG_WIDTH-1:0]  eq_tag  [0:EQ-1];
reg [DMA_ADDR_WIDTH-1:0] eq_addr [0:EQ-1];
reg [RAM_ADDR_WIDTH-1:0] eq_ram  [0:EQ-1];
reg [DMA_LEN_WIDTH-1:0]  eq_len  [0:EQ-1];
reg [RAM_SEL_WIDTH-1:0]  eq_sel  [0:EQ-1];
integer eq_wr = 0, eq_rd = 0;

always @(posedge clk) if (!rst && d_valid && d_ready) begin
    eq_tag [eq_wr % EQ] <= d_tag;
    eq_addr[eq_wr % EQ] <= d_addr;
    eq_ram [eq_wr % EQ] <= d_ram;
    eq_len [eq_wr % EQ] <= d_len;
    eq_sel [eq_wr % EQ] <= d_sel;
    eq_wr <= eq_wr + 1;
end

task complete(input integer idx);
begin
    @(negedge clk);
    st_tag   = eq_tag[idx % EQ];
    st_valid = 1'b1;
    @(posedge clk); @(negedge clk);
    st_valid = 1'b0;
end
endtask

task complete_all;
    integer i;
begin
    for (i = eq_rd; i < eq_wr; i = i + 1) complete(i);
    eq_rd = eq_wr;
end
endtask

// what the writer must have computed
function [63:0] expect_addr(input [63:0] round, input [7:0] node, input [15:0] frag);
    reg [63:0] region_index;
begin
    region_index = ((round & ((64'd1 << depth_log2) - 1)) * N) + node;
    expect_addr  = RING_BASE + (region_index << region_shift) + ({48'd0, frag} << PAGE_SHIFT);
end
endfunction

// completions observed at the writer's output
integer n_done = 0;
always @(posedge clk) if (!rst) begin
    if (desc_done) n_done <= n_done + 1;
end

task settle(input integer n); begin repeat (n) @(posedge clk); end endtask

integer i, k, base;
initial begin
    @(negedge rst);
    settle(4);

    // ============================================================ W1
    banner("W1  the address: ring_base + ((round mod D) * N + node) << 15 + (frag << 10)");
    stage_frame(64'd100, 8'd0, 16'd0, 16'd1024);
    stage_frame(64'd100, 8'd2, 16'd3, 16'd1024);
    stage_frame(64'd100 + 64'd256, 8'd1, 16'd1, 16'd164);     // round wraps D_HOST
    stage_frame(64'hFFFF_FFFF_FFFF_FF05, 8'd1, 16'd0, 16'd1024);
    settle(12);
    check(eq_wr == 4, "four descriptors should have reached the engine");
    check(eq_addr[0] == expect_addr(64'd100, 8'd0, 16'd0), "W1 addr of (100, 0, 0)");
    check(eq_addr[1] == expect_addr(64'd100, 8'd2, 16'd3), "W1 addr of (100, 2, 3)");
    check(eq_addr[2] == expect_addr(64'd356, 8'd1, 16'd1), "W1 round 356 must land where round 100 does: mod D_HOST");
    check(eq_addr[2] == eq_addr[0] + (64'd1 << region_shift) + (64'd1 << PAGE_SHIFT),
          "W1 and specifically one region and one page past (100, 0, 0)");
    check(eq_addr[3] == expect_addr(64'hFFFF_FFFF_FFFF_FF05, 8'd1, 16'd0), "W1 only the low bits of round_id matter");
    check(eq_ram[1] == 16'h0800, "W1 ram_addr is the head's addr, unchanged");
    check(eq_len[2] == 16'd164,  "W1 len is the head's len, unchanged");
    check(eq_sel[0] == RAM_SEL,  "W1 ram_sel is the staging RAM's");
    check(eq_tag[0] != eq_tag[1] && eq_tag[1] != eq_tag[2] && eq_tag[0] != eq_tag[2], "W1 tags are distinct");
    check(eq_tag[0] < TAG_COUNT && eq_tag[1] < TAG_COUNT && eq_tag[2] < TAG_COUNT, "W1 tags are 0..TAG_COUNT-1");

    // ============================================================ W2
    banner("W2  every completion goes back to the stage");
    check(unit_idle[100 % UNIT_COUNT] == 1'b0, "W2 round 100's unit must be busy with three descriptors out");
    complete_all;
    settle(3);
    check(n_done == 4, "W2 four completions should have come back");
    check(unit_idle == {UNIT_COUNT{1'b1}}, "W2 every unit idle again");
    check(c_cpl == 32'd4 && c_desc == 32'd4, "W2 counters");

    // ============================================================ W3
    banner("W3  the engine says not-ready: nothing is issued, nothing is lost");
    d_ready = 1'b0;
    base = eq_wr;
    stage_frame(64'd200, 8'd0, 16'd0, 16'd1024);
    stage_frame(64'd200, 8'd0, 16'd1, 16'd1024);
    settle(10);
    check(eq_wr == base, "W3 no descriptor may be taken while ready is low");
    check(d_valid, "W3 but one must be offered, and held");
    check(hq_rd == hq_wr, "W3 two pops: the offered descriptor and the one held in A behind it");
    check(dut.a_valid_reg, "W3 the second is held in A, not dropped");
    d_ready = 1'b1;
    settle(6);
    check(eq_wr == base + 2, "W3 both go once ready returns");
    check(eq_addr[base]   == expect_addr(64'd200, 8'd0, 16'd0), "W3 the held descriptor was not corrupted");
    check(eq_addr[base+1] == expect_addr(64'd200, 8'd0, 16'd1), "W3 nor the one after it");
    complete_all; settle(3);

    // ============================================================ W4
    banner("W4  no tag: the head is held, not popped, and the wait is counted");
    base = eq_wr;
    for (i = 0; i < TAG_COUNT + 2; i = i + 1) stage_frame(64'd300, 8'd1, i[15:0], 16'd1024);
    settle(20);
    check(eq_wr == base + TAG_COUNT, "W4 exactly TAG_COUNT descriptors may be out at once");
    check(hq_wr - hq_rd == 2, "W4 the two that could not get a tag are still in the stage");
    check(c_starve > 32'd0, "W4 the wait must be counted");
    check(c_hw == TAG_COUNT[2:0], "W4 the high-water mark is the tag count");
    complete(base); eq_rd = base + 1;
    settle(4);
    check(eq_wr == base + TAG_COUNT + 1, "W4 one completion frees one tag and one more goes");
    complete_all; settle(3);
    check(hq_rd == hq_wr, "W4 everything eventually goes");

    // ============================================================ W5
    banner("W5  the fence: a unit is idle only when ALL its descriptors have completed");
    base = eq_wr;
    stage_frame(64'd404, 8'd0, 16'd0, 16'd1024);           // unit 0
    stage_frame(64'd404, 8'd2, 16'd0, 16'd1024);           // unit 0
    stage_frame(64'd405, 8'd0, 16'd0, 16'd1024);           // unit 1
    settle(8);
    check(unit_idle[0] == 1'b0 && unit_idle[1] == 1'b0, "W5 units 0 and 1 busy");
    check(unit_idle[2] == 1'b1 && unit_idle[3] == 1'b1, "W5 units 2 and 3 idle");
    complete(base + 0);
    settle(3);
    check(unit_idle[0] == 1'b0, "W5 unit 0 still has ONE out - half done is not done");
    complete(base + 1);
    settle(3);
    check(unit_idle[0] == 1'b1, "W5 unit 0 idle only now");
    check(unit_idle[1] == 1'b0, "W5 unit 1 still has its one out");
    complete(base + 2);
    settle(3);
    check(unit_idle[1] == 1'b1, "W5 unit 1 idle after its one descriptor");
    eq_rd = eq_wr;

    // ============================================================ W8
    banner("W8  disabled: the head is held");
    enable = 1'b0;
    base = eq_wr;
    stage_frame(64'd600, 8'd0, 16'd0, 16'd1024);
    settle(8);
    check(eq_wr == base && hq_rd == hq_wr - 1, "W8 nothing issues while disabled");
    enable = 1'b1;
    settle(4);
    check(eq_wr == base + 1, "W8 and it goes when enabled");
    complete_all; settle(3);

    // ============================================================ W9
    banner("W9  another geometry: one-page regions, a ring of 4096 rounds");
    region_shift = 5'd10; depth_log2 = 5'd12;
    base = eq_wr;
    stage_frame(64'd5000,          8'd2, 16'd0, 16'd1024);
    stage_frame(64'd5000 + 64'd4096, 8'd1, 16'd0, 16'd1024);  // wraps the 4096-round ring
    stage_frame(64'd4095,          8'd0, 16'd0, 16'd1024);    // the ring's last round
    settle(10);
    check(eq_addr[base]   == expect_addr(64'd5000, 8'd2, 16'd0), "W9 addr of (5000, 2, 0)");
    check(eq_addr[base]   == RING_BASE + ((64'd904 * 3 + 2) << 10), "W9 and by hand: 5000 mod 4096 = 904, one page a region");
    check(eq_addr[base+1] == eq_addr[base] - (64'd1 << 10), "W9 round 9096 lands at round 5000's slot, one region (node) down");
    check(eq_addr[base+2] == RING_BASE + ((64'd4095 * 3) << 10), "W9 the ring's last round");
    complete_all; settle(3);
    region_shift = 5'd15; depth_log2 = 5'd8;

    // ============================================================ W10
    banner("W10 landed_ts: the time of a round's LAST page completion, 0 for a round with none");
    base = eq_wr;
    stage_frame(64'd700, 8'd0, 16'd0, 16'd1024);
    stage_frame(64'd700, 8'd2, 16'd0, 16'd1024);
    settle(8);
    @(negedge clk); ptp_tod = {16'd7, 32'd111_000};
    complete(base + 0);
    @(negedge clk); ptp_tod = {16'd7, 32'd222_000};
    complete(base + 1);                              // the last one
    eq_rd = eq_wr;
    settle(2);
    q_round = 64'd700; settle(1);
    check(q_landed == {2'b10, 30'd222_000}, "W10 round 700: the later completion's ns, written bit set");
    q_round = 64'd701; settle(1);
    check(q_landed == 32'd0, "W10 round 701 had no page: 0");
    // round 704 takes 700's unit: 700 is unknown
    base = eq_wr;
    stage_frame(64'd704, 8'd1, 16'd0, 16'd1024);
    settle(6);
    q_round = 64'd700; settle(1);
    check(q_landed == 32'd0, "W10 a unit that moved on answers 0 for its old round");
    q_round = 64'd704; settle(1);
    check(q_landed == 32'd0, "W10 and 0 for its new round until a page of it completes");
    @(negedge clk); ptp_tod = {16'd7, 32'd333_000};
    complete_all; settle(2);
    check(q_landed == {2'b10, 30'd333_000}, "W10 round 704 once its page completed");

    // ============================================================ W11
    banner("W11 the fence counts from the stage: delivery off, nothing issued, the unit is busy");
    enable = 1'b0;
    base = eq_wr;
    stage_frame(64'd802, 8'd0, 16'd0, 16'd1024);           // unit 2
    stage_frame(64'd802, 8'd1, 16'd0, 16'd1024);
    settle(8);
    check(eq_wr == base, "W11 nothing is issued while disabled");
    check(unit_idle[2] == 1'b0, "W11 unit 2 must be busy: two of its frames are staged");
    check(unit_idle[0] && unit_idle[1] && unit_idle[3], "W11 the other units are idle");
    enable = 1'b1;
    settle(6);
    complete(base);
    settle(3);
    check(unit_idle[2] == 1'b0, "W11 one of the two completed: still busy");
    complete(base + 1); eq_rd = eq_wr;
    settle(3);
    check(unit_idle[2] == 1'b1, "W11 idle once both landed");

    // ============================================================ W12
    banner("W12 a frame waiting for a tag behind the next round's frames keeps its unit busy");
    base = eq_wr;
    stage_frame(64'd900, 8'd0, 16'd0, 16'd1024);           // unit 0: issued and completed
    settle(6);
    complete(base); eq_rd = eq_wr;
    settle(3);
    check(unit_idle[0] == 1'b1, "W12 round 900's first frame landed");
    base = eq_wr;
    for (i = 0; i < TAG_COUNT; i = i + 1) stage_frame(64'd901, 8'd1, i[15:0], 16'd1024);   // every tag
    stage_frame(64'd900, 8'd2, 16'd0, 16'd1024);           // round 900's last, behind them
    settle(12);
    check(eq_wr == base + TAG_COUNT, "W12 round 901 holds every tag");
    check(hq_wr - hq_rd == 1, "W12 round 900's last frame is still in the stage");
    check(unit_idle[0] == 1'b0, "W12 round 900's unit must be busy: one of its frames has not even issued");
    for (i = 0; i < TAG_COUNT; i = i + 1) complete(base + i);   // round 901's only
    eq_rd = base + TAG_COUNT;
    settle(6);
    check(eq_wr == base + TAG_COUNT + 1, "W12 round 900's last frame issued once a tag came back");
    check(unit_idle[0] == 1'b0, "W12 issued now, not landed: still busy");
    complete_all;
    settle(3);
    check(unit_idle == {UNIT_COUNT{1'b1}}, "W12 every unit idle once everything landed");

    // ============================================================ W13
    banner("W13 a frame staged and one of the same unit completed on one cycle: the count holds");
    base = eq_wr;
    stage_frame(64'd1003, 8'd0, 16'd0, 16'd1024);          // unit 3
    settle(6);
    @(negedge clk);
    stage_frame(64'd1007, 8'd0, 16'd0, 16'd1024);          // unit 3, announced on the edge ...
    complete(base);                                        // ... that takes this completion
    eq_rd = base + 1;
    settle(2);
    check(unit_idle[3] == 1'b0, "W13 one frame of unit 3 is still out");
    settle(4);
    complete_all;
    settle(3);
    check(unit_idle[3] == 1'b1, "W13 idle after the second completion");

    $display("");
    $display("  tb_synsus_fragment_dma_writer: %0d checks, %0d failures", checks, errors);
    if (errors == 0) $display("  PASS"); else $display("  FAIL");
    $finish;
end

initial begin #400000; $display("WATCHDOG"); $display("  FAIL"); $finish; end

endmodule

`resetall
