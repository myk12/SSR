`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_fragment_dma_writer - turns synsus_fragment_stage's head into DMA write descriptors.
 *
 * WHAT IT DOES, IN ONE SENTENCE
 *   Pop a descriptor off synsus_fragment_stage, compute where in host memory those
 *   bytes belong, give it the next tag, hand it to the DMA engine; when the
 *   engine reports the tag done, tell synsus_fragment_stage it may reuse its
 *   oldest slot (completions come in issue order) - and keep the fence that
 *   holds each round's verdict record behind its pages.
 *
 * WHAT IT DOES NOT DO
 *   It does not judge a round: synsus_presence_tracker decides completeness,
 *   synsus_core decides commitment. It uses a frame's round for three things
 *   only: the address, the fence unit and landed_ts. It does not look inside a
 *   frame. synsus_fragment_stage hands it one descriptor per slot - a whole
 *   frame, header and all, to one page - and this module moves it.
 *
 *   It never waits for a completion before issuing the next descriptor.
 *   Several are in flight at once - that is the whole point of the path.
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
 *   D_HOST and REGION_SHIFT are run-time values (CFG_PAY_GEOMETRY, set by synsusd
 *   for the round length), so the ring keeps the
 *   same memory and the same span in time at every round length. R mod
 *   D_HOST is a mask on the round's low bits, because D_HOST is a power of
 *   two. * N is a multiply by a small integer. The region shift is one of
 *   eight (one page to SYNSUS_MAX_FRAGS pages): an 8-way mux. f << 10 is wiring.
 *   Everything is on the head interface the cycle it is popped, so there is
 *   no state between the pop and the descriptor.
 *
 * THE TAGS
 *   Corundum's write engine completes descriptors in the order it took them,
 *   so tags are handed out round robin: descriptor n gets tag n mod TAG_COUNT,
 *   and at most TAG_COUNT are in flight, so a tag is free again by the time it
 *   comes round. Each tag remembers its descriptor's round, which its
 *   completion reads back (the fence, landed_ts).
 *
 * THE FENCE
 *   The verdict record for round R goes to the host on the control DMA, which
 *   Corundum serves ahead of this data DMA, so it would overtake R's pages
 *   unless it waits for them. synsus_verdict_dma_writer waits until
 *   o_unit_idle[R mod UNIT_COUNT]: every frame of the rounds of that unit has
 *   completed since it was STAGED. Counting from the stage, not from the pop,
 *   is the point: synsus_presence_tracker counts a frame - and R may commit
 *   it - once it is staged, and a staged frame may wait there for a tag, behind
 *   another round's frames, or while payload delivery is off. A count from the
 *   pop would call such a round's unit idle with one of its committed pages
 *   not even issued.
 *
 *   Rounds R and R + UNIT_COUNT share a unit. That only ever delays R's record
 *   (frames of the later round add to the count, never take from R's), and by
 *   R's decision at R+D, D < UNIT_COUNT, no frame of R + UNIT_COUNT has been
 *   staged. Only a DMA backlog that holds R's fence past the start of
 *   R + UNIT_COUNT lets the later round's frames join R's count.
 *
 * LANDED_TS
 *   The verdict record's landed_ts is the PHC time at which the status of R's
 *   last page write came back: the write's last TLP had been handed to the
 *   PCIe core, so every write issued after it, the record included, reaches
 *   host memory after it. It is not the time the bytes reached host memory.
 *   Each fence unit keeps the round it last took (set when that round's first
 *   frame is popped) and the latest completion of that round; the verdict
 *   writer reads it when R's fence opens. A round with no page here never
 *   takes the unit and reads 0. So does a round whose fence was held, by the
 *   backlog above, until a frame of R + UNIT_COUNT was popped: the unit has
 *   moved on, R's later completions are not recorded, and the lookup misses.
 *   landed_ts is a measurement only (the record's counts were taken at the
 *   decision), and a reader takes 0 as missing.
 *
 * TWO REGISTERS, NO STATE MACHINE
 *   A pop happens when the head has something, a tag is free, the module is
 *   enabled and the first register (A) is free or moving on: A takes the
 *   head's fields, its region index and its tag. The descriptor register takes
 *   A and computes the address from it: reading the head of a 256-slot stage,
 *   the multiply by N, the run-time shift and the adds in one cycle do not
 *   meet 250 MHz, so A splits them. The sustained rate is still one descriptor
 *   per cycle; the latency one cycle more. There is nothing to sequence.
 */

module synsus_fragment_dma_writer #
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

    // Descriptors in flight at once (THE TAGS). A power of two, at least 2.
    parameter integer TAG_COUNT        = 16,
    // Fence units: rounds whose frames may be on their way at once. A power of
    // two, above the pipeline depth.
    parameter integer UNIT_COUNT       = 4,
    // synsus_fragment_stage's slots: the most frames a unit can have staged.
    parameter integer P_STAGE_SLOTS    = 256,

    // ---- derived; do not override -----------------------------------------
    parameter integer UNIT_SEL_W       = (UNIT_COUNT > 1) ? $clog2(UNIT_COUNT) : 1,
    parameter integer TAG_CNT_W        = $clog2(TAG_COUNT + 1)
)
(
    input  wire                             clk,
    input  wire                             rst,

    // ---- control -----------------------------------------------------------
    input  wire                             i_enable,
    input  wire [DMA_ADDR_WIDTH-1:0]        i_ring_base,
    // The host layout: (R mod D_HOST) * N + k regions. N is synsusd's number
    // (synsus_csr 0x040), so the ring the driver allocates and this address
    // agree by construction; at most 8.
    input  wire [7:0]                       i_cfg_node_count,
    // The ring's geometry (CFG_PAY_GEOMETRY): log2 bytes of a region, between a
    // page and P_REGION_SHIFT_MAX, and log2 rounds of the ring, at most
    // P_HOST_DEPTH_LOG2_MAX. Written by synsusd while delivery is off.
    input  wire [4:0]                       i_cfg_region_shift,
    input  wire [4:0]                       i_cfg_depth_log2,
    // The PHC, {sec[15:0], ns[31:0]}, for landed_ts.
    input  wire [47:0]                      i_ptp_tod,

    // ---- synsus_fragment_stage: a frame stored, and its round ----------------
    // On the stage's commit cycle; the round is synsus_rx_engine's held tag.
    input  wire                             i_staged,
    input  wire [63:0]                      i_staged_round_id,

    // ---- head of synsus_fragment_stage -------------------------------------------
    input  wire                             i_head_valid,
    input  wire [RAM_ADDR_WIDTH-1:0]        i_head_addr,
    input  wire [DMA_LEN_WIDTH-1:0]         i_head_len,
    input  wire [63:0]                      i_head_round_id,
    input  wire [7:0]                       i_head_node_id,
    input  wire [15:0]                      i_head_frag_idx,
    output wire                             o_head_pop,

    // ---- back to synsus_fragment_stage: its oldest slot's descriptor completed -----
    output reg                              o_desc_done,

    // ---- the fence: unit u has no frame staged and not yet completed --------
    output wire [UNIT_COUNT-1:0]            o_unit_idle,
    // landed_ts for the verdict record: when round i_q_round's last page
    // completed (4-byte stamp, synsus_packet.vh), 0 if none of its pages came
    // or the unit has moved on (LANDED_TS).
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
    // No error input: dma_if_pcie_wr's status error is the constant 0.
    input  wire [DMA_TAG_WIDTH-1:0]         s_axis_dma_write_desc_status_tag,
    input  wire                             s_axis_dma_write_desc_status_valid,

    // ---- counters ---------------------------------------------------------
    output wire [31:0]                      o_desc_count,    // frames popped into the descriptor pipeline
    output wire [31:0]                      o_cpl_count,     // completions
    output wire [31:0]                      o_starve_count,  // head ready, no tag
    output wire [TAG_CNT_W-1:0]             o_high_water     // most ever outstanding
);

// ---------------------------------------------------------------- geometry
localparam integer NODE_W    = 8;
localparam integer RIDX_W    = P_HOST_DEPTH_LOG2_MAX;
// (R mod D_HOST) * N + k needs room for D_HOST * N, N at most 8.
localparam integer MAX_NODES    = 8;
localparam integer REGION_IDX_W = RIDX_W + $clog2(MAX_NODES + 1);
localparam integer ID_W      = $clog2(TAG_COUNT);
localparam integer UNIT_CNT_W = $clog2(P_STAGE_SLOTS + 1);

initial begin
    if (TAG_COUNT < 2 || (TAG_COUNT & (TAG_COUNT - 1)) || ID_W > DMA_TAG_WIDTH) begin
        $error("synsus_fragment_dma_writer: TAG_COUNT = %0d must be a power of two, at least 2, within the tag width (instance %m)", TAG_COUNT);
        $finish;
    end
    if (UNIT_COUNT == 0 || (UNIT_COUNT & (UNIT_COUNT - 1))) begin
        $error("synsus_fragment_dma_writer: UNIT_COUNT = %0d is not a power of two (instance %m)", UNIT_COUNT);
        $finish;
    end
    if (P_REGION_SHIFT_MAX < P_PAGE_SHIFT || P_REGION_SHIFT_MAX > P_PAGE_SHIFT + 7) begin
        $error("synsus_fragment_dma_writer: P_REGION_SHIFT_MAX = %0d - a region is 1 to 128 pages (instance %m)", P_REGION_SHIFT_MAX);
        $finish;
    end
    if (REGION_IDX_W + P_REGION_SHIFT_MAX + 1 > DMA_ADDR_WIDTH) begin
        $error("synsus_fragment_dma_writer: the ring does not fit in a %0d-bit address (instance %m)", DMA_ADDR_WIDTH);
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
reg  [ID_W-1:0]       tag_next_reg   = {ID_W{1'b0}};          // the next descriptor's tag
reg  [TAG_CNT_W-1:0]  inflight_reg   = {TAG_CNT_W{1'b0}};     // issued, not completed
reg  [TAG_CNT_W-1:0]  high_water_reg = {TAG_CNT_W{1'b0}};
reg  [63:0]           tag_round [0:TAG_COUNT-1];              // each tag's round
integer ti;
initial for (ti = 0; ti < TAG_COUNT; ti = ti + 1) tag_round[ti] = 64'd0;

wire                  tag_free  = (inflight_reg != TAG_COUNT[TAG_CNT_W-1:0]);
wire [DMA_TAG_WIDTH-1:0] tag_next = {{(DMA_TAG_WIDTH-ID_W){1'b0}}, tag_next_reg};

// No error and no stray tag to check: dma_if_pcie_wr reports neither.
wire                  cpl_hit   = s_axis_dma_write_desc_status_valid;
wire [63:0]           cpl_round = tag_round[s_axis_dma_write_desc_status_tag[ID_W-1:0]];
wire [UNIT_SEL_W-1:0] cpl_unit  = cpl_round[UNIT_SEL_W-1:0];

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
wire issue = i_head_valid && tag_free && i_enable && a_free;

assign o_head_pop = issue;

// A descriptor was ready and waited for a tag.
reg [31:0] starve_count_reg = 32'd0;
wire starve = i_head_valid && i_enable && a_free && !tag_free;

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
        a_tag_reg      <= tag_next;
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

    if (rst) begin
        a_valid_reg      <= 1'b0;
        desc_valid_reg   <= 1'b0;
        starve_count_reg <= 32'd0;
        o_desc_done      <= 1'b0;
    end
end

// ---------------------------------------------------------------- the tag ring
reg [31:0] desc_count_reg = 32'd0;
reg [31:0] cpl_count_reg  = 32'd0;

always @(posedge clk) begin
    if (issue) begin
        tag_round[tag_next_reg] <= i_head_round_id;
        tag_next_reg            <= tag_next_reg + 1'b1;
        desc_count_reg          <= desc_count_reg + 32'd1;
    end
    if (cpl_hit) cpl_count_reg <= cpl_count_reg + 32'd1;

    case ({issue, cpl_hit})
        2'b10: begin
            inflight_reg <= inflight_reg + 1'b1;
            if (inflight_reg + 1'b1 > high_water_reg) high_water_reg <= inflight_reg + 1'b1;
        end
        2'b01:   inflight_reg <= inflight_reg - 1'b1;
        default: inflight_reg <= inflight_reg;
    endcase

    if (rst) begin
        tag_next_reg   <= {ID_W{1'b0}};
        inflight_reg   <= {TAG_CNT_W{1'b0}};
        high_water_reg <= {TAG_CNT_W{1'b0}};
        desc_count_reg <= 32'd0;
        cpl_count_reg  <= 32'd0;
    end
end

// ---------------------------------------------------------------- the fence
// Per unit, frames staged less frames completed. A frame staged and one of the
// same unit completed on one cycle leave the count where it is.
reg [UNIT_CNT_W-1:0] unit_out [0:UNIT_COUNT-1];
integer uo;
initial for (uo = 0; uo < UNIT_COUNT; uo = uo + 1) unit_out[uo] = {UNIT_CNT_W{1'b0}};
wire [UNIT_SEL_W-1:0] staged_unit = i_staged_round_id[UNIT_SEL_W-1:0];

always @(posedge clk) begin
    for (uo = 0; uo < UNIT_COUNT; uo = uo + 1) begin
        case ({i_staged && staged_unit == uo[UNIT_SEL_W-1:0],
               cpl_hit  && cpl_unit    == uo[UNIT_SEL_W-1:0]})
            2'b10:   unit_out[uo] <= unit_out[uo] + 1'b1;
            2'b01:   unit_out[uo] <= unit_out[uo] - 1'b1;
            default: unit_out[uo] <= unit_out[uo];
        endcase
        if (rst) unit_out[uo] <= {UNIT_CNT_W{1'b0}};
    end
end

genvar gu;
generate
    for (gu = 0; gu < UNIT_COUNT; gu = gu + 1) begin : g_unit_idle
        assign o_unit_idle[gu] = (unit_out[gu] == {UNIT_CNT_W{1'b0}});
    end
endgenerate

// ---------------------------------------------------------------- landed_ts
// Per fence unit, the round it last took and the time of that round's latest
// completion: a round's pages complete in no particular order, so the last
// one is the latest stamp. Cleared when the unit takes a new round; a lookup
// of any other round misses and reads 0 (LANDED_TS).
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
    if (cpl_hit && cpl_round == unit_round[cpl_unit]) begin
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

assign o_desc_count   = desc_count_reg;
assign o_cpl_count    = cpl_count_reg;
assign o_starve_count = starve_count_reg;
assign o_high_water   = high_water_reg;

endmodule

`resetall
