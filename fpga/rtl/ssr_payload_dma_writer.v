`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * ssr_payload_dma_writer - turns ssr_payload_stage's head into DMA write descriptors.
 *
 * WHAT IT DOES, IN ONE SENTENCE
 *   Pop a descriptor off ssr_payload_stage, compute where in host memory those
 *   bytes belong, borrow a tag, hand the descriptor to the DMA engine; when the
 *   engine reports the tag done, give the tag back and tell ssr_payload_stage which
 *   slot it may now reuse.
 *
 * WHAT IT DOES NOT DO
 *   It does not know what a round is, beyond needing round_id for the address:
 *   ssr_presence_tracker decides completeness, ssr_core decides commitment.
 *   It does not look inside a frame. ssr_payload_stage hands it one descriptor per
 *   slot - a whole frame, header and all, to one page - and this module moves
 *   it.
 *
 *   It does not store anything and it never waits for a completion before
 *   issuing the next descriptor. Several are in flight at once - that is the
 *   whole point of the path, and it is why ssr_dma_tag_pool exists.
 *
 * WHERE THE BYTES GO
 *   A frame is a page, so a fragment's destination is a page number:
 *
 *     host_addr(R, k, f) = ring_base
 *                        + (R mod D_HOST) * SLOT      SLOT   = N * REGION
 *                        + k              * REGION    REGION = 1 << REGION_SHIFT
 *                        + f              * 1024      the fragment's page
 *
 *   Folded:
 *
 *     region_index = (R mod D_HOST) * N + k
 *     host_addr    = ring_base + (region_index << REGION_SHIFT) + (f << 10)
 *
 *   D_HOST and REGION_SHIFT are run-time values (CFG_PAY_GEOMETRY, set by ssrd
 *   for the round length: docs/rev104.md section 2), so the ring keeps the
 *   same memory and the same span in time at every round length. R mod
 *   D_HOST is a mask on the round's low bits, because D_HOST is a power of
 *   two. * N is a multiply by a small integer. The region shift is one of
 *   eight (one page to SSR_MAX_FRAGS pages): an 8-way mux. f << 10 is wiring.
 *   Everything is on the head interface the cycle it is popped, so there is
 *   no state between the pop and the descriptor.
 *
 * THE TAG
 *   Every descriptor gets a unique tag from ssr_dma_tag_pool, keyed on the round
 *   slot (R mod UNIT_COUNT) so the pool can hold the ordering fence per round,
 *   and carrying {round_id, node_id, stage_slot} as its meta so the completion
 *   can be routed: the slot back to ssr_payload_stage, the (round, node) to
 *   ssr_presence_tracker if it failed. The round rides whole - 64 bits per tag -
 *   so an error can never be charged to a round that has since taken the same
 *   slot. No table is kept here; the pool is the table.
 *
 * TWO REGISTERS, NO STATE MACHINE
 *   A pop happens when the head has something, the pool has a tag, the module
 *   is enabled and the first register (A) is free or moving on: A takes the
 *   head's fields, its region index and its tag. The descriptor register takes
 *   A and computes the address from it. Since rev104 the address is a run-time
 *   shift and two 64-bit adds, and reading the head of a 256-slot stage, the
 *   multiply by N, the shift and the adds in one cycle missed 250 MHz (rev104's
 *   first build): A splits it. The sustained rate is still one descriptor per
 *   cycle; the latency one cycle more. There is nothing to sequence.
 */

module ssr_payload_dma_writer #
(
    parameter integer DMA_ADDR_WIDTH   = 64,
    parameter integer DMA_LEN_WIDTH    = 16,
    parameter integer DMA_TAG_WIDTH    = 13,
    parameter integer RAM_SEL_WIDTH    = 1,
    parameter integer RAM_ADDR_WIDTH   = 17,

    // The staging RAM's ram_sel. The data DMA's RAM read port reaches only the
    // staging RAM, so nothing routes on it.
    parameter [RAM_SEL_WIDTH-1:0] P_RAM_SEL = 0,

    // log2 of a page (a frame), and the largest region and ring depth the
    // run-time geometry may name: they size the address arithmetic.
    parameter integer P_PAGE_SHIFT          = 10,
    parameter integer P_REGION_SHIFT_MAX    = 17,
    parameter integer P_HOST_DEPTH_LOG2_MAX = 12,

    // Tags: how many descriptors may be outstanding, and where they sit in the
    // shared tag space. See ssr_dma_tag_pool.
    parameter integer TAG_COUNT        = 16,
    parameter [15:0]  TAG_BASE         = 16'h0000,
    // Fence units: rounds that may have descriptors in flight at once.
    parameter integer UNIT_COUNT       = 4,

    // ---- derived; do not override -----------------------------------------
    parameter integer SLOT_PTR_W       = 3,     // ssr_payload_stage's, sizes a port
    parameter integer UNIT_SEL_W       = (UNIT_COUNT > 1) ? $clog2(UNIT_COUNT) : 1,
    parameter integer TAG_CNT_W        = $clog2(TAG_COUNT + 1)
)
(
    input  wire                             clk,
    input  wire                             rst,

    // ---- control -----------------------------------------------------------
    input  wire                             i_enable,
    input  wire [DMA_ADDR_WIDTH-1:0]        i_ring_base,
    // The host layout: (R mod D_HOST) * N + k regions. N is ssrd's number
    // (ssr_csr 0x040), so the ring the driver allocates and this address
    // agree by construction; at most 8.
    input  wire [7:0]                       i_cfg_node_count,
    // The ring's geometry (CFG_PAY_GEOMETRY): log2 bytes of a region, between a
    // page and P_REGION_SHIFT_MAX, and log2 rounds of the ring, at most
    // P_HOST_DEPTH_LOG2_MAX. Written by ssrd while delivery is off.
    input  wire [4:0]                       i_cfg_region_shift,
    input  wire [4:0]                       i_cfg_depth_log2,
    // The PHC, {sec[15:0], ns[31:0]}, for landed_ts.
    input  wire [47:0]                      i_ptp_tod,

    // ---- head of ssr_payload_stage -------------------------------------------
    input  wire                             i_head_valid,
    input  wire [RAM_ADDR_WIDTH-1:0]        i_head_addr,
    input  wire [DMA_LEN_WIDTH-1:0]         i_head_len,
    input  wire [63:0]                      i_head_round_id,
    input  wire [7:0]                       i_head_node_id,
    input  wire [15:0]                      i_head_frag_idx,
    input  wire [SLOT_PTR_W-1:0]            i_head_slot,
    output wire                             o_head_pop,

    // ---- back to ssr_payload_stage: this slot's descriptor completed -----------
    output reg                              o_desc_done,
    output reg  [SLOT_PTR_W-1:0]            o_done_slot,

    // ---- to ssr_presence_tracker: a descriptor failed -------------------------
    // The slot is released regardless - the bytes are no longer needed - but
    // the node did not land, and the tracker clears its presence for the
    // round. Reported by (round, node): the tracker looks the round up the
    // same way it does for a fragment, so a stale report misses instead of
    // landing on whatever round occupies the slot now.
    output reg                              o_err_valid,
    output reg  [63:0]                      o_err_round_id,
    output reg  [7:0]                       o_err_node,

    // ---- the fence, per round slot -----------------------------------------
    output wire [UNIT_COUNT-1:0]            o_unit_idle,
    // landed_ts for the verdict record: when round i_q_round's last page
    // completed (4-byte stamp, ssr_packet.vh), 0 if none of its pages came.
    input  wire [63:0]                      i_q_round,
    output wire [31:0]                      o_q_landed_ts,

    // ---- DMA write descriptor ----------------------------------------------
    output wire [DMA_ADDR_WIDTH-1:0]        m_axis_dma_write_desc_dma_addr,
    output wire [RAM_SEL_WIDTH-1:0]         m_axis_dma_write_desc_ram_sel,
    output wire [RAM_ADDR_WIDTH-1:0]        m_axis_dma_write_desc_ram_addr,
    output wire [DMA_LEN_WIDTH-1:0]         m_axis_dma_write_desc_len,
    output wire [DMA_TAG_WIDTH-1:0]         m_axis_dma_write_desc_tag,
    output wire                             m_axis_dma_write_desc_valid,
    input  wire                             m_axis_dma_write_desc_ready,

    // ---- DMA write status --------------------------------------------------
    input  wire [DMA_TAG_WIDTH-1:0]         s_axis_dma_write_desc_status_tag,
    input  wire [3:0]                       s_axis_dma_write_desc_status_error,
    input  wire                             s_axis_dma_write_desc_status_valid,

    // ---- counters ---------------------------------------------------------
    output wire [31:0]                      o_desc_count,    // descriptors issued
    output wire [31:0]                      o_cpl_count,     // completions matched
    output wire [31:0]                      o_err_count,     // of which failed
    output wire [31:0]                      o_starve_count,  // head ready, no tag
    output wire [31:0]                      o_stray_count,   // a completion that was not ours
    output wire [TAG_CNT_W-1:0]             o_high_water     // most ever outstanding
);

// ---------------------------------------------------------------- geometry
localparam integer NODE_W    = 8;
localparam integer RIDX_W    = P_HOST_DEPTH_LOG2_MAX;
// (R mod D_HOST) * N + k needs room for D_HOST * N, N at most 8.
localparam integer MAX_NODES    = 8;
localparam integer REGION_IDX_W = RIDX_W + $clog2(MAX_NODES + 1);
localparam integer META_W    = 64 + NODE_W + SLOT_PTR_W;   // {round, node, slot}

initial begin
    if (P_REGION_SHIFT_MAX < P_PAGE_SHIFT || P_REGION_SHIFT_MAX > P_PAGE_SHIFT + 7) begin
        $error("ssr_payload_dma_writer: P_REGION_SHIFT_MAX = %0d - a region is 1 to 128 pages (instance %m)", P_REGION_SHIFT_MAX);
        $finish;
    end
    if (REGION_IDX_W + P_REGION_SHIFT_MAX + 1 > DMA_ADDR_WIDTH) begin
        $error("ssr_payload_dma_writer: the ring does not fit in a %0d-bit address (instance %m)", DMA_ADDR_WIDTH);
        $finish;
    end
end

// ---------------------------------------------------------------- host address
// The region index from the head, on the cycle of the pop, into A ...
wire [RIDX_W-1:0]       depth_mask   = ({{(RIDX_W-1){1'b0}}, 1'b1} << i_cfg_depth_log2) - 1'b1;
wire [RIDX_W-1:0]       ridx         = i_head_round_id[RIDX_W-1:0] & depth_mask;
wire [REGION_IDX_W-1:0] region_index = ridx * i_cfg_node_count[3:0]
                                     + {{(REGION_IDX_W-NODE_W){1'b0}}, i_head_node_id};

reg                       a_valid_reg    = 1'b0;
reg [REGION_IDX_W-1:0]    a_region_reg   = {REGION_IDX_W{1'b0}};
reg [15:0]                a_frag_reg     = 16'd0;
reg [RAM_ADDR_WIDTH-1:0]  a_ram_addr_reg = {RAM_ADDR_WIDTH{1'b0}};
reg [DMA_LEN_WIDTH-1:0]   a_len_reg      = {DMA_LEN_WIDTH{1'b0}};
reg [DMA_TAG_WIDTH-1:0]   a_tag_reg      = {DMA_TAG_WIDTH{1'b0}};

// ... and the address from A: the region index in pages, shifted by the
// region's pages (0..7), plus the page.
wire [2:0] region_pages_log2 = i_cfg_region_shift - P_PAGE_SHIFT[4:0];
wire [DMA_ADDR_WIDTH-1:0] region_base =
    ({{(DMA_ADDR_WIDTH-REGION_IDX_W){1'b0}}, a_region_reg} << P_PAGE_SHIFT) << region_pages_log2;

wire [DMA_ADDR_WIDTH-1:0] page_off = {{(DMA_ADDR_WIDTH-16-P_PAGE_SHIFT){1'b0}}, a_frag_reg, {P_PAGE_SHIFT{1'b0}}};

wire [DMA_ADDR_WIDTH-1:0] host_addr = i_ring_base + region_base + page_off;

// ---------------------------------------------------------------- tags
wire                  tag_alloc_ready;
wire [DMA_TAG_WIDTH-1:0] tag_alloc_tag;
wire                  cpl_hit;
wire [UNIT_SEL_W-1:0] cpl_unit;
wire [META_W-1:0]     cpl_meta;
wire                  cpl_error;
wire [31:0]           pool_alloc_count, pool_cpl_count, pool_err_count;
wire [31:0]           pool_stray_count, pool_starve_count;

// ---------------------------------------------------------------- the pop
reg                       desc_valid_reg    = 1'b0;
reg [DMA_ADDR_WIDTH-1:0]  desc_dma_addr_reg = {DMA_ADDR_WIDTH{1'b0}};
reg [RAM_ADDR_WIDTH-1:0]  desc_ram_addr_reg = {RAM_ADDR_WIDTH{1'b0}};
reg [DMA_LEN_WIDTH-1:0]   desc_len_reg      = {DMA_LEN_WIDTH{1'b0}};
reg [DMA_TAG_WIDTH-1:0]   desc_tag_reg      = {DMA_TAG_WIDTH{1'b0}};

// The output register is free this cycle if it is empty or the engine is
// taking what is in it.
wire out_free  = !desc_valid_reg || m_axis_dma_write_desc_ready;
// A moves on into the output register when that is free, and is free itself
// when empty or moving on.
wire a_advance = a_valid_reg && out_free;
wire a_free    = !a_valid_reg || a_advance;

// Four things at once: something to send, a tag to send it under, permission,
// and somewhere to put it. This is the only decision in the module.
wire issue = i_head_valid && tag_alloc_ready && i_enable && a_free;

assign o_head_pop = issue;

// Counted separately from the pool's own starve counter because the pool
// cannot see i_head_valid; this one says "a descriptor was READY and waited".
reg [31:0] starve_count_reg = 32'd0;
wire starve = i_head_valid && i_enable && a_free && !tag_alloc_ready;

assign m_axis_dma_write_desc_dma_addr = desc_dma_addr_reg;
assign m_axis_dma_write_desc_ram_sel  = P_RAM_SEL;
assign m_axis_dma_write_desc_ram_addr = desc_ram_addr_reg;
assign m_axis_dma_write_desc_len      = desc_len_reg;
assign m_axis_dma_write_desc_tag      = desc_tag_reg;
assign m_axis_dma_write_desc_valid    = desc_valid_reg;

always @(posedge clk) begin
    if (issue) begin
        a_valid_reg    <= 1'b1;
        a_region_reg   <= region_index;
        a_frag_reg     <= i_head_frag_idx;
        a_ram_addr_reg <= i_head_addr;
        a_len_reg      <= i_head_len;
        a_tag_reg      <= tag_alloc_tag;
    end else if (a_advance) begin
        a_valid_reg    <= 1'b0;
    end

    if (a_advance) begin
        desc_valid_reg    <= 1'b1;
        desc_dma_addr_reg <= host_addr;
        desc_ram_addr_reg <= a_ram_addr_reg;
        desc_len_reg      <= a_len_reg;
        desc_tag_reg      <= a_tag_reg;
    end else if (m_axis_dma_write_desc_ready) begin
        desc_valid_reg    <= 1'b0;
    end

    if (starve) starve_count_reg <= starve_count_reg + 32'd1;

    // The completion, one flop later so nothing downstream sits on the
    // status bus's combinational path.
    o_desc_done <= cpl_hit;
    o_done_slot <= cpl_meta[SLOT_PTR_W-1:0];
    o_err_valid    <= cpl_hit && cpl_error;
    o_err_round_id <= cpl_meta[META_W-1 -: 64];
    o_err_node     <= cpl_meta[SLOT_PTR_W +: NODE_W];

    if (rst) begin
        a_valid_reg      <= 1'b0;
        desc_valid_reg   <= 1'b0;
        starve_count_reg <= 32'd0;
        o_desc_done      <= 1'b0;
        o_done_slot      <= {SLOT_PTR_W{1'b0}};
        o_err_valid      <= 1'b0;
        o_err_round_id   <= 64'd0;
        o_err_node       <= 8'd0;
    end
end

// ---------------------------------------------------------------- the pool
ssr_dma_tag_pool #(
    .TAG_COUNT  (TAG_COUNT),
    .TAG_WIDTH  (DMA_TAG_WIDTH),
    .TAG_BASE   (TAG_BASE),
    .UNIT_COUNT (UNIT_COUNT),
    .META_WIDTH (META_W)
) pool_inst (
    .clk(clk),
    .rst(rst),

    .i_alloc_valid (issue),
    .i_alloc_unit  (i_head_round_id[UNIT_SEL_W-1:0]),   // round mod UNIT_COUNT, whatever the ring depth
    .i_alloc_meta  ({i_head_round_id, i_head_node_id, i_head_slot}),
    .o_alloc_ready (tag_alloc_ready),
    .o_alloc_tag   (tag_alloc_tag),

    .i_cpl_valid (s_axis_dma_write_desc_status_valid),
    .i_cpl_tag   (s_axis_dma_write_desc_status_tag),
    .i_cpl_error (s_axis_dma_write_desc_status_error),
    .o_cpl_hit   (cpl_hit),
    .o_cpl_unit  (cpl_unit),
    .o_cpl_meta  (cpl_meta),
    .o_cpl_error (cpl_error),

    .o_unit_idle (o_unit_idle),

    .o_alloc_count  (pool_alloc_count),
    .o_cpl_count    (pool_cpl_count),
    .o_err_count    (pool_err_count),
    .o_stray_count  (pool_stray_count),
    .o_starve_count (pool_starve_count),
    .o_high_water   (o_high_water)
);

// ---------------------------------------------------------------- landed_ts
// Per fence unit, the round it last took and the time of that round's latest
// completion: a round's pages complete in no particular order, so the last
// one is the latest stamp. Cleared when the unit takes a new round; a round
// with no page here never takes the unit, so its lookup misses and reads 0.
reg [63:0] unit_round [0:UNIT_COUNT-1];
reg [29:0] unit_ns    [0:UNIT_COUNT-1];
reg        unit_any   [0:UNIT_COUNT-1];
integer    ui;
initial for (ui = 0; ui < UNIT_COUNT; ui = ui + 1) begin
    unit_round[ui] = 64'd0;
    unit_ns[ui]    = 30'd0;
    unit_any[ui]   = 1'b0;
end
wire [UNIT_SEL_W-1:0] alloc_unit = i_head_round_id[UNIT_SEL_W-1:0];
wire [UNIT_SEL_W-1:0] q_unit     = i_q_round[UNIT_SEL_W-1:0];
always @(posedge clk) begin
    if (cpl_hit && cpl_meta[META_W-1 -: 64] == unit_round[cpl_unit]) begin
        unit_ns[cpl_unit]  <= i_ptp_tod[29:0];
        unit_any[cpl_unit] <= 1'b1;
    end
    // after the completion: a unit changing rounds this cycle starts empty
    if (issue && unit_round[alloc_unit] != i_head_round_id) begin
        unit_round[alloc_unit] <= i_head_round_id;
        unit_any[alloc_unit]   <= 1'b0;
    end
end
assign o_q_landed_ts = (unit_round[q_unit] == i_q_round && unit_any[q_unit]) ? {2'b10, unit_ns[q_unit]} : 32'd0;

assign o_desc_count   = pool_alloc_count;
assign o_cpl_count    = pool_cpl_count;
assign o_err_count    = pool_err_count;
assign o_starve_count = starve_count_reg;
assign o_stray_count  = pool_stray_count;

endmodule

`resetall
