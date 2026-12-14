`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_fragment_stage - the landing ring for peer payload on its way to host memory
 *
 * WHY THIS MODULE EXISTS AT ALL
 *   A peer's fragment is written to host memory as it arrives, without waiting
 *   for its round's decision. It cannot go straight from the wire to PCIe:
 *   Corundum's DMA write engine is handed a descriptor naming a segmented
 *   on-chip RAM (ram_sel + ram_addr) and reads the bytes out of it. There is no
 *   path from an AXI-Stream beat into a TLP. So a staging RAM is unavoidable.
 *
 *   The ring is sized by how far PCIe may fall behind the wire, counted in
 *   frames, and a frame is bounded by the MTU. A node's payload for one round
 *   can be far larger than any frame, so it is fragmented at
 *   SYNSUS_FRAG_BYTES (synsus_packet.vh) and this ring holds fragments. Its
 *   size is therefore independent of the round depth, the node count and the
 *   payload size.
 *
 * A SLOT IS A FRAME IS A PAGE
 *   A frame is exactly 1024 bytes: 64 of header and up to 960 of payload. A
 *   slot here is exactly one frame, and a frame lands in host memory as exactly
 *   one page, header on top. So a slot holds, beat by beat (a beat is 64 bytes)
 *
 *       beat 0        the 64-byte frame header, as it was on the wire
 *       beat 1..15    the payload, beat for beat
 *
 *   and ONE descriptor moves the whole slot to the page. 256 KiB of staging RAM
 *   is 256 frames (synsus_dataplane's build).
 *
 *   The header is staged rather than discarded because it IS what the host
 *   wants at the top of every page: node_id, run_id, round_id, frag_idx,
 *   length are already in it, already 64 bytes, already one beat. Every page
 *   is self-describing on its own, which is worth more than the 64 bytes.
 *
 * HOW A BEAT SITS IN THE RAM
 *   Corundum's DMA RAM is RAM_SEG_COUNT segments side by side; one RAM row is
 *   one address in every segment. On the AU200 (PCIe Gen3 x16, 512-bit TLPs) a
 *   segment is 512 bits, so a row is 1024 bits: TWO beats. Byte address a is
 *   in segment (a / 64) % 2, at segment address a / 128 - so beat b of a slot
 *   is segment b % 2, row slot*SLOT_ROWS + b/2 (8 rows a 1 KiB slot). This
 *   module writes one beat a cycle, into one segment; the DMA engine reads the
 *   slot back a whole row (two beats) a cycle. Nothing converts widths: a beat
 *   is simply one segment.
 *
 * WHAT synsus_rx_engine PROMISES
 *   Every frame here is a payload frame that passed synsus_rx_engine's header
 *   checks, and this module relies on that instead of checking again:
 *     - i_pl_sof comes with a length of 1 .. SYNSUS_FRAG_BYTES, so the payload
 *       always fits the beats after the header;
 *     - i_pl_sof is on the cycle of the frame's first payload beat;
 *     - i_pl_commit comes the cycle after the frame's last beat, never on a
 *       cycle with a beat, and means the frame had exactly ceil(length / 64)
 *       payload beats;
 *     - a frame without a commit is abandoned: the next i_pl_sof starts over.
 *   tb_synsus_dataplane checks these at the interface in every test.
 *
 * WHEN THINGS ARE WRITTEN, AND WHY THE HEADER GOES LAST
 *   The first payload beat is on the bus on the sof cycle, and this module has
 *   one RAM write port. So:
 *
 *     on sof       the beat on the bus is the first payload beat: beat 1
 *     each beat    beat 2, 3 ...
 *     on commit    write the header to beat 0, and push the slot
 *
 *   The commit cycle is guaranteed free of a beat (above), which is what makes
 *   one write port enough. An uncommitted frame's beats stay in the tail slot,
 *   unpushed, and the next frame overwrites them.
 *
 *   A frame here is ONE FRAGMENT of one node's payload for one round. Every
 *   fragment is written at its own page (frag_idx) inside the node's region,
 *   so the host sees the payload contiguous without anyone copying it.
 *   synsus_presence_tracker decides a node is complete; this module never
 *   looks across frames.
 *
 * A SLOT IS RELEASED BY THE DMA COMPLETION, NOT BY THE POP
 *   The DMA write engine takes a descriptor into its op table and reads the
 *   staging RAM AFTERWARDS, asynchronously, over the cycles it takes to form
 *   the TLPs - and under PCIe back pressure that can be microseconds. Between
 *   the pop and the completion the slot's bytes are still being read. If the
 *   pop released the slot, the next frame off the wire could overwrite it
 *   first, and the host would receive the next frame's bytes under this
 *   frame's header. Several descriptors are in flight at once, so the release
 *   has to come from the completion. Hence THREE pointers, not two:
 *
 *       tail_ptr   the slot being written off the wire
 *       head_ptr   the slot whose descriptor is being handed out
 *       free_ptr   the oldest slot the DMA engine may still be reading
 *
 *   free_ptr advances one slot per completion. Corundum's write engine
 *   (dma_if_pcie_wr) reports completions in the order it took the descriptors
 *   (its op table finishes in order), descriptors are handed out in ring
 *   order, and nothing else writes through this DMA port: so a completion is
 *   always for the slot at free_ptr, and needs to say nothing about which.
 *
 * WHY A RING OF WHOLE FRAMES IS ENOUGH
 *   Frames on one RX port are serialised by the MAC. synsus_rx_engine sees one
 *   frame at a time, start to finish, never interleaved. So a ring of
 *   frame-sized slots written sequentially holds everything, and a slot's bytes
 *   are contiguous - which is what lets the DMA writer describe a whole frame
 *   with one descriptor. Two RX ports feeding one ring would break this.
 *
 * WHAT IT DOES NOT DO
 *   It never back-pressures, and has no ready to give: holding the wire side
 *   off cannot help, because the bytes are already on the wire and the MAC
 *   will not wait. When there is no free slot at a frame's sof the frame is
 *   DISCARDED and o_full_count counts it. It is not counted either (o_staged
 *   stays low), so our ack for its node stops at the fragment before it, which
 *   is the same outcome as if the frame had been lost in flight. PCIe falling
 *   behind the wire costs a node its round, never the protocol its safety.
 *
 *   dma_psdpram's write side is always ready (wr_cmd_ready is tied to 1 inside
 *   it) and wr_done is a one-cycle echo of wr_cmd_valid. Neither is consulted.
 */

module synsus_fragment_stage #
(
    parameter integer AXIS_DATA_WIDTH    = 512,

    parameter integer DMA_LEN_WIDTH      = 16,
    parameter integer RAM_ADDR_WIDTH     = 17,
    parameter integer RAM_SEG_COUNT      = 2,
    parameter integer RAM_SEG_DATA_WIDTH = 512,
    parameter integer RAM_SEG_BE_WIDTH   = RAM_SEG_DATA_WIDTH/8,
    parameter integer RAM_SEG_ADDR_WIDTH = RAM_ADDR_WIDTH-$clog2(RAM_SEG_COUNT*RAM_SEG_BE_WIDTH),
    parameter integer RAM_PIPELINE       = 2,

    // Bytes per staged frame: one frame, one page. synsus_dataplane passes
    // SYNSUS_FRAME_BYTES.
    parameter integer PAY_SLOT_BYTES     = 1024,

    // Ring depth, in frames. Set by how far PCIe may fall behind the wire,
    // NOT a protocol depth - nothing to do with P_ROUND_DEPTH. A 1 KiB frame
    // is ~84 ns on a 100G wire and PCIe turnaround is 1-2 us, so a dozen or
    // more can be in flight; synsus_dataplane builds 256 (P_PAY_SLOT_COUNT).
    parameter integer PAY_SLOT_COUNT     = 16,

    // ---- derived; do not override -----------------------------------------
    parameter integer SLOT_PTR_W         = (PAY_SLOT_COUNT > 1) ? $clog2(PAY_SLOT_COUNT) : 1
)
(
    input  wire                             clk,
    input  wire                             rst,

    // ---- payload from synsus_rx_engine ------------------------------------------
    input  wire                             i_pl_sof,
    input  wire [7:0]                       i_pl_node_id,
    input  wire [63:0]                      i_pl_round_id,
    input  wire [15:0]                      i_pl_len,        // this fragment's payload bytes
    input  wire [15:0]                      i_pl_frag_idx,   // which page of the node's region
    // The raw 64-byte header beat, written as beat 0 of the slot on commit, so
    // every fragment's descriptor carries it to the top of its page unchanged.
    //
    // synsus_rx_engine HOLDS i_pl_hdr_data and the tag (node, round, len,
    // frag_idx) from i_pl_sof until the next frame's i_pl_sof: they are its
    // registers, loaded only when it takes a payload header, and the next
    // header can be taken at the earliest on this frame's commit cycle, its
    // load landing after it. So this module reads them at commit and keeps no
    // copy. The commit closes the frame, so no beat-level last flag comes in.
    input  wire [AXIS_DATA_WIDTH-1:0]       i_pl_hdr_data,
    input  wire                             i_pl_valid,
    input  wire [AXIS_DATA_WIDTH-1:0]       i_pl_data,
    input  wire                             i_pl_commit,

    // ---- head of the ring, to synsus_fragment_dma_writer -------------------------
    // One descriptor per slot: the whole frame, header included, to one page.
    output wire                             o_head_valid,
    output wire [RAM_ADDR_WIDTH-1:0]        o_head_addr,   // the slot's first byte
    output wire [DMA_LEN_WIDTH-1:0]         o_head_len,    // 64 + payload bytes
    output wire [63:0]                      o_head_round_id,
    output wire [7:0]                       o_head_node_id,
    output wire [15:0]                      o_head_frag_idx, // which page
    input  wire                             i_head_pop,

    // ---- DMA completion, from synsus_fragment_dma_writer -------------------------
    // One pulse per completed descriptor. Every pop produces exactly one of
    // these, in pop order (see the banner).
    input  wire                             i_desc_done,

    // ---- counters ---------------------------------------------------------
    // High on the commit cycle of a frame that WAS staged: it had a slot and
    // will leave as a page. synsus_presence_tracker counts this, not
    // synsus_rx_engine's commit, so a frame the ring had no room for is not
    // called present on a host that will never see it; and
    // synsus_fragment_dma_writer's fence counts from it, so a round's record
    // waits for every frame it counted.
    output wire                             o_staged,

    output wire [31:0]                      o_push_count,      // frames staged
    output wire [31:0]                      o_full_count,      // dropped, no free slot

    // ---- DMA RAM read interface ------------------------------------------
    input  wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0]  dma_ram_rd_cmd_addr,
    input  wire [RAM_SEG_COUNT-1:0]                     dma_ram_rd_cmd_valid,
    output wire [RAM_SEG_COUNT-1:0]                     dma_ram_rd_cmd_ready,
    output wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0]  dma_ram_rd_resp_data,
    output wire [RAM_SEG_COUNT-1:0]                     dma_ram_rd_resp_valid,
    input  wire [RAM_SEG_COUNT-1:0]                     dma_ram_rd_resp_ready
);

// ---------------------------------------------------------------- geometry
// A beat is one segment (64 B); a row is RAM_SEG_COUNT beats (128 B on the AU200).
localparam integer RAM_BEAT_BYTES   = RAM_SEG_BE_WIDTH;                          // 64
localparam integer RAM_ROW_BYTES    = RAM_SEG_COUNT * RAM_SEG_BE_WIDTH;          // 128
localparam integer SLOT_BEATS       = PAY_SLOT_BYTES / RAM_BEAT_BYTES;           // 16 at 1 KiB
localparam integer SLOT_ROWS        = PAY_SLOT_BYTES / RAM_ROW_BYTES;            // 8 at 1 KiB
localparam integer BEAT_W           = $clog2(SLOT_BEATS);                        // a beat of the slot

// Beat 0 of every slot is the frame header.
localparam [BEAT_W-1:0] HDR_BEAT    = 0;
localparam [BEAT_W-1:0] FIRST_PAY_BEAT = 1;
localparam [15:0]  HDR_BYTES_16     = RAM_BEAT_BYTES;

localparam integer SLOT_BYTE_ADDR_W = $clog2(PAY_SLOT_BYTES);
localparam integer SLOT_CNT_W       = $clog2(PAY_SLOT_COUNT + 1);

localparam integer STAGE_RAM_SIZE   = PAY_SLOT_BYTES * PAY_SLOT_COUNT;

initial begin
    if (AXIS_DATA_WIDTH != RAM_SEG_DATA_WIDTH) begin
        $error("synsus_fragment_stage: AXIS_DATA_WIDTH = %0d but a RAM segment is %0d bits; a beat must be one segment (instance %m)",
               AXIS_DATA_WIDTH, RAM_SEG_DATA_WIDTH);
        $finish;
    end
    if (RAM_SEG_COUNT < 1 || (RAM_SEG_COUNT & (RAM_SEG_COUNT - 1)) || PAY_SLOT_BYTES % RAM_ROW_BYTES != 0) begin
        $error("synsus_fragment_stage: RAM_SEG_COUNT = %0d must be a power of two dividing a slot into whole rows (instance %m)",
               RAM_SEG_COUNT);
        $finish;
    end
    if (PAY_SLOT_BYTES == 0 ||
        PAY_SLOT_BYTES % RAM_BEAT_BYTES != 0 ||
        (PAY_SLOT_BYTES & (PAY_SLOT_BYTES - 1))) begin
        $error("synsus_fragment_stage: PAY_SLOT_BYTES = %0d must be a non-zero power of two and a multiple of %0d (instance %m)",
               PAY_SLOT_BYTES, RAM_BEAT_BYTES);
        $finish;
    end
    if (PAY_SLOT_BYTES < 2*RAM_BEAT_BYTES) begin
        $error("synsus_fragment_stage: PAY_SLOT_BYTES = %0d leaves no room for a header beat plus payload (instance %m)",
               PAY_SLOT_BYTES);
        $finish;
    end
    if (PAY_SLOT_COUNT < 2 || (PAY_SLOT_COUNT & (PAY_SLOT_COUNT - 1))) begin
        $error("synsus_fragment_stage: PAY_SLOT_COUNT = %0d must be a power of two and at least 2, or a frame cannot be received while another drains (instance %m)",
               PAY_SLOT_COUNT);
        $finish;
    end
end

// ---------------------------------------------------------------- ring state
reg [SLOT_PTR_W-1:0] tail_ptr_reg   = {SLOT_PTR_W{1'b0}};   // written off the wire
reg [SLOT_PTR_W-1:0] head_ptr_reg   = {SLOT_PTR_W{1'b0}};   // descriptor handed out
reg [SLOT_PTR_W-1:0] free_ptr_reg   = {SLOT_PTR_W{1'b0}};   // may still be read by the engine

// Two occupancies. slot_count is tail - free: slots the wire may not reuse.
// unissued_count is tail - head: slots with descriptors still to hand out.
reg [SLOT_CNT_W-1:0] slot_count_reg     = {SLOT_CNT_W{1'b0}};
reg [SLOT_CNT_W-1:0] unissued_count_reg = {SLOT_CNT_W{1'b0}};

wire ring_full  = (slot_count_reg == PAY_SLOT_COUNT[SLOT_CNT_W-1:0]);
wire head_avail = (unissued_count_reg != {SLOT_CNT_W{1'b0}});

// A slot leaves the ring the cycle after its completion: the slot at free_ptr,
// one per completion.
reg  desc_done_reg = 1'b0;
wire slot_release  = desc_done_reg;

// ---------------------------------------------------------------- per-slot metadata
// The DMA writer computes a host address from (round, node, frag_idx), so the
// ring remembers which frame is in which slot.
reg [63:0]              stage_round_id [0:PAY_SLOT_COUNT-1];
reg [7:0]               stage_node_id  [0:PAY_SLOT_COUNT-1];
reg [DMA_LEN_WIDTH-1:0] stage_len      [0:PAY_SLOT_COUNT-1];  // payload bytes
reg [15:0]              stage_frag_idx [0:PAY_SLOT_COUNT-1];  // which page

integer init_i;
initial begin
    for (init_i = 0; init_i < PAY_SLOT_COUNT; init_i = init_i + 1) begin
        stage_round_id[init_i] = 64'd0;
        stage_node_id [init_i] = 8'd0;
        stage_len     [init_i] = {DMA_LEN_WIDTH{1'b0}};
        stage_frag_idx[init_i] = 16'd0;
    end
end

// ---------------------------------------------------------------- frame state
// Whether the open frame is discarded (the ring was full at its sof), and the
// beat its next payload beat goes to. Both are decided on the sof cycle, where
// the first payload beat is already on the bus, so that cycle uses the
// combinational values and the registers serve the beats after it.
reg              nopush_reg  = 1'b0;
reg [BEAT_W-1:0] wr_beat_reg = {BEAT_W{1'b0}};

wire              eff_nopush  = i_pl_sof ? ring_full      : nopush_reg;
wire [BEAT_W-1:0] eff_wr_beat = i_pl_sof ? FIRST_PAY_BEAT : wr_beat_reg;

wire beat_fire = i_pl_valid;

// The commit comes at least a cycle after the sof, so nopush_reg holds the
// frame's decision by then.
wire push_fire = i_pl_commit && !nopush_reg;

// Two writers into one RAM port, and they never collide: the header is written
// on COMMIT, and synsus_rx_engine has no beat on the bus on the commit cycle.
wire hdr_wr_fire = push_fire;
wire pay_wr_fire = beat_fire && !eff_nopush;
wire ram_wr_fire = hdr_wr_fire || pay_wr_fire;

// ---------------------------------------------------------------- head
// One descriptor per slot: from beat 0, header and payload together, to the
// page that frag_idx names. The length is the header plus what the frame
// declared, so a short final fragment moves a short page and the rest of that
// page on the host is untouched.
wire [RAM_ADDR_WIDTH-1:0] head_slot_base =
        {{(RAM_ADDR_WIDTH-SLOT_PTR_W){1'b0}}, head_ptr_reg} << SLOT_BYTE_ADDR_W;

assign o_head_valid    = head_avail;
assign o_head_addr     = head_slot_base;
assign o_head_len      = HDR_BYTES_16[DMA_LEN_WIDTH-1:0] + stage_len[head_ptr_reg];
assign o_head_round_id = stage_round_id[head_ptr_reg];
assign o_head_node_id  = stage_node_id[head_ptr_reg];
assign o_head_frag_idx = stage_frag_idx[head_ptr_reg];

// Every pop hands out a slot's only descriptor. Advances head_ptr; releases
// nothing - see the banner.
wire pop_fire = i_head_pop && o_head_valid;

// ---------------------------------------------------------------- counters
reg [31:0] push_count_reg = 32'd0;
reg [31:0] full_count_reg = 32'd0;

assign o_staged     = push_fire;
assign o_push_count = push_count_reg;
assign o_full_count = full_count_reg;

// ---------------------------------------------------------------- RAM write port
// Beat 0 on the commit cycle (the header), eff_wr_beat otherwise. Beat b is
// segment b % RAM_SEG_COUNT, row b / RAM_SEG_COUNT of the slot; only that
// segment is written.
wire [BEAT_W-1:0]             wr_beat       = hdr_wr_fire ? HDR_BEAT : eff_wr_beat;
wire [RAM_SEG_ADDR_WIDTH-1:0] tail_base_row = tail_ptr_reg * SLOT_ROWS;
wire [RAM_SEG_ADDR_WIDTH-1:0] wr_row_addr   = tail_base_row + wr_beat / RAM_SEG_COUNT;
wire [31:0]                   wr_seg        = wr_beat % RAM_SEG_COUNT;

wire [RAM_SEG_COUNT*RAM_SEG_BE_WIDTH-1:0]   ram_wr_cmd_be    = {RAM_SEG_COUNT*RAM_SEG_BE_WIDTH{1'b1}};
wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0] ram_wr_cmd_addr  = {RAM_SEG_COUNT{wr_row_addr}};
wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0] ram_wr_cmd_data  = {RAM_SEG_COUNT{hdr_wr_fire ? i_pl_hdr_data : i_pl_data}};
wire [RAM_SEG_COUNT-1:0]                    wr_seg_onehot    = 1 << wr_seg;
wire [RAM_SEG_COUNT-1:0]                    ram_wr_cmd_valid = ram_wr_fire ? wr_seg_onehot : {RAM_SEG_COUNT{1'b0}};
wire [RAM_SEG_COUNT-1:0]                    ram_wr_cmd_ready;
wire [RAM_SEG_COUNT-1:0]                    ram_wr_done;

// ---------------------------------------------------------------- sequential
always @(posedge clk) begin
    if (rst) begin
        head_ptr_reg       <= {SLOT_PTR_W{1'b0}};
        tail_ptr_reg       <= {SLOT_PTR_W{1'b0}};
        free_ptr_reg       <= {SLOT_PTR_W{1'b0}};
        slot_count_reg     <= {SLOT_CNT_W{1'b0}};
        unissued_count_reg <= {SLOT_CNT_W{1'b0}};
        desc_done_reg      <= 1'b0;
        nopush_reg         <= 1'b0;
        wr_beat_reg        <= {BEAT_W{1'b0}};
        push_count_reg     <= 32'd0;
        full_count_reg     <= 32'd0;
    end else begin
        // ---- start of frame ------------------------------------------------
        if (i_pl_sof) begin
            nopush_reg <= ring_full;
            if (ring_full) full_count_reg <= full_count_reg + 32'd1;
        end

        // ---- beats ---------------------------------------------------------
        // The last beat of a full frame wraps the counter to 0; the next sof
        // starts it again, so the value is never used.
        if (beat_fire)
            wr_beat_reg <= eff_wr_beat + 1'b1;

        // ---- push ----------------------------------------------------------
        // The metadata comes from synsus_rx_engine's tag, which it holds until
        // the next frame's header (see the port).
        if (push_fire) begin
            stage_round_id[tail_ptr_reg] <= i_pl_round_id;
            stage_node_id [tail_ptr_reg] <= i_pl_node_id;
            stage_len     [tail_ptr_reg] <= i_pl_len[DMA_LEN_WIDTH-1:0];
            stage_frag_idx[tail_ptr_reg] <= i_pl_frag_idx;

            tail_ptr_reg                 <= tail_ptr_reg + 1'b1;
            push_count_reg               <= push_count_reg + 32'd1;
        end

        // ---- pop -----------------------------------------------------------
        if (pop_fire)
            head_ptr_reg <= head_ptr_reg + 1'b1;

        // ---- release -------------------------------------------------------
        desc_done_reg <= i_desc_done;
        if (slot_release)
            free_ptr_reg <= free_ptr_reg + 1'b1;

        // ---- occupancy -----------------------------------------------------
        case ({push_fire, slot_release})
            2'b10:   slot_count_reg <= slot_count_reg + 1'b1;
            2'b01:   slot_count_reg <= slot_count_reg - 1'b1;
            default: slot_count_reg <= slot_count_reg;
        endcase
        case ({push_fire, pop_fire})
            2'b10:   unissued_count_reg <= unissued_count_reg + 1'b1;
            2'b01:   unissued_count_reg <= unissued_count_reg - 1'b1;
            default: unissued_count_reg <= unissued_count_reg;
        endcase
    end
end

// ---------------------------------------------------------------- the RAM
dma_psdpram #(
    .SIZE(STAGE_RAM_SIZE),
    .SEG_COUNT(RAM_SEG_COUNT),
    .SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH),
    .SEG_BE_WIDTH(RAM_SEG_BE_WIDTH),
    .SEG_ADDR_WIDTH(RAM_SEG_ADDR_WIDTH),
    .PIPELINE(RAM_PIPELINE)
)
stage_ram_inst (
    .clk(clk),
    .rst(rst),

    .wr_cmd_be(ram_wr_cmd_be),
    .wr_cmd_addr(ram_wr_cmd_addr),
    .wr_cmd_data(ram_wr_cmd_data),
    .wr_cmd_valid(ram_wr_cmd_valid),
    .wr_cmd_ready(ram_wr_cmd_ready),
    .wr_done(ram_wr_done),

    .rd_cmd_addr(dma_ram_rd_cmd_addr),
    .rd_cmd_valid(dma_ram_rd_cmd_valid),
    .rd_cmd_ready(dma_ram_rd_cmd_ready),
    .rd_resp_data(dma_ram_rd_resp_data),
    .rd_resp_valid(dma_ram_rd_resp_valid),
    .rd_resp_ready(dma_ram_rd_resp_ready)
);

endmodule

`resetall
