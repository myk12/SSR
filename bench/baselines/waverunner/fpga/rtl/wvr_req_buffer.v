`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * wvr_req_buffer - the leader's requests, between the host's proposal ring
 * and the packet generator.
 *
 * Waverunner's requests arrive from the network; ours come from the leader's
 * host through Synsus's proposal ring (wvr_packet.vh), and this is where they
 * land: Synsus's synsus_proposal_buffer (fpga/rtl: RAM layout, out-of-order
 * DMA completions, the reader-side pointers), so that the request intake is
 * the same code in both systems. Two differences, both for the packet
 * generator: a slot is streamed as many times as asked (once into the log
 * message, once per follower's APPEND) - i_rd_start with i_rd_slot and
 * i_rd_beats streams beats 1 .. i_rd_beats, beat 0 being the 64 bytes the host
 * leaves - and it is freed by i_release when the generator is done with it,
 * oldest first.
 */

module wvr_req_buffer #
(
    parameter DMA_LEN_WIDTH = 16,
    parameter RAM_ADDR_WIDTH = 19,
    parameter RAM_SEG_COUNT = 2,
    parameter RAM_SEG_DATA_WIDTH = 512,
    parameter RAM_SEG_BE_WIDTH = RAM_SEG_DATA_WIDTH/8,
    parameter RAM_SEG_ADDR_WIDTH = RAM_ADDR_WIDTH - $clog2(RAM_SEG_COUNT*RAM_SEG_BE_WIDTH),
    parameter RAM_PIPELINE = 2,
    parameter PROPOSAL_SLOT_BYTES = 2048,
    parameter PROPOSAL_SLOT_COUNT = 32,
    parameter SLOT_PTR_WIDTH = $clog2(PROPOSAL_SLOT_COUNT)
)
(
    input  wire                                             clk,
    input  wire                                             rst,

    // ---- the reader's side (wvr_proposal_dma_reader)
    output wire                                             o_resv_ready,
    output wire [SLOT_PTR_WIDTH-1:0]                        o_resv_slot,
    output wire [RAM_ADDR_WIDTH-1:0]                        o_resv_addr,
    input  wire                                             i_resv,
    input  wire                                             i_done,
    input  wire [SLOT_PTR_WIDTH-1:0]                        i_done_slot,
    output wire                                             o_commit,      // one slot became an entry
    output wire                                             o_settled,
    input  wire                                             i_rewind,
    input  wire                                             i_flush,
    input  wire                                             i_hold,

    // ---- the core's side
    input  wire                                             i_clear,       // empty the ring (disabled, idle)
    input  wire                                             i_release,     // free the oldest request
    output wire [SLOT_PTR_WIDTH:0]                          o_retained,    // requests whole and not yet freed: commit - free
    output wire [SLOT_PTR_WIDTH-1:0]                        o_head_slot,   // the oldest request's slot (freed next)

    // ---- DMA RAM write endpoint (the proposal reads land here)
    input  wire [RAM_SEG_COUNT*RAM_SEG_BE_WIDTH-1:0]        dma_ram_wr_cmd_be,
    input  wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0]      dma_ram_wr_cmd_data,
    input  wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0]      dma_ram_wr_cmd_addr,
    input  wire [RAM_SEG_COUNT-1:0]                         dma_ram_wr_cmd_valid,
    output wire [RAM_SEG_COUNT-1:0]                         dma_ram_wr_cmd_ready,
    output wire [RAM_SEG_COUNT-1:0]                         dma_ram_wr_done,

    // ---- the transmit side: stream beats 1..i_rd_beats of a slot
    input  wire                                             i_rd_start,
    input  wire [SLOT_PTR_WIDTH-1:0]                        i_rd_slot,
    input  wire [5:0]                                       i_rd_beats,    // 1..31
    output wire                                             o_rd_busy,
    output wire [RAM_SEG_DATA_WIDTH-1:0]                    o_rd_data,
    output wire                                             o_rd_valid,
    input  wire                                             i_rd_ready,
    output wire                                             o_rd_last
);

localparam integer SLOT_BYTE_ADDR_W = $clog2(PROPOSAL_SLOT_BYTES);
localparam integer ROW_BYTES        = RAM_SEG_COUNT * RAM_SEG_BE_WIDTH;
localparam integer SLOT_ROWS        = PROPOSAL_SLOT_BYTES / ROW_BYTES;
localparam integer RAM_SIZE         = PROPOSAL_SLOT_BYTES * PROPOSAL_SLOT_COUNT;
localparam integer PW               = SLOT_PTR_WIDTH + 1;
localparam [PW-1:0] SLOTS           = PROPOSAL_SLOT_COUNT;

initial begin
    if (RAM_SIZE > (1 << RAM_ADDR_WIDTH)) begin
        $error("wvr_req_buffer: %0d slots of %0d bytes do not fit RAM_ADDR_WIDTH %0d", PROPOSAL_SLOT_COUNT, PROPOSAL_SLOT_BYTES, RAM_ADDR_WIDTH);
        $finish;
    end
    if (RAM_SEG_COUNT != 2 || RAM_SEG_BE_WIDTH != 64) begin
        $error("wvr_req_buffer: built for the AU200's 2 x 512-bit DMA RAM");
        $finish;
    end
end

// ---------------------------------------------------------------- pointers
reg [PW-1:0] resv_ptr_reg   = {PW{1'b0}};
reg [PW-1:0] commit_ptr_reg = {PW{1'b0}};
reg [PW-1:0] free_ptr_reg   = {PW{1'b0}};
reg [PROPOSAL_SLOT_COUNT-1:0] done_reg = {PROPOSAL_SLOT_COUNT{1'b0}};

wire [SLOT_PTR_WIDTH-1:0] resv_slot   = resv_ptr_reg[SLOT_PTR_WIDTH-1:0];
wire [SLOT_PTR_WIDTH-1:0] commit_slot = commit_ptr_reg[SLOT_PTR_WIDTH-1:0];

wire [PW-1:0] in_use = resv_ptr_reg - free_ptr_reg;

assign o_resv_ready = (in_use < SLOTS) && !i_clear;
assign o_resv_slot  = resv_slot;
assign o_resv_addr  = {{(RAM_ADDR_WIDTH-SLOT_PTR_WIDTH){1'b0}}, resv_slot} << SLOT_BYTE_ADDR_W;

wire commit_fire = (commit_ptr_reg != resv_ptr_reg) && done_reg[commit_slot];
assign o_commit   = commit_fire;
assign o_settled  = !commit_fire;
assign o_retained = commit_ptr_reg - free_ptr_reg;
assign o_head_slot = free_ptr_reg[SLOT_PTR_WIDTH-1:0];

// ---------------------------------------------------------------- transmit side
// Beat b of slot s is in segment b % 2, row s * SLOT_ROWS + b / 2. Commands go
// out back to back, one segment each; the responses come back in order per
// segment, so taking them from alternating segments keeps the beats in order.
reg                       tx_active_reg = 1'b0;
reg [SLOT_PTR_WIDTH-1:0]  tx_slot_reg   = {SLOT_PTR_WIDTH{1'b0}};
reg [5:0]                 tx_last_reg   = 6'd1;
reg [5:0]                 cmd_beat_reg  = 6'd1;
reg                       cmd_done_reg  = 1'b0;
reg [5:0]                 out_beat_reg  = 6'd1;

wire [RAM_SEG_COUNT-1:0]                    ram_rd_cmd_ready;
wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0] ram_rd_resp_data;
wire [RAM_SEG_COUNT-1:0]                    ram_rd_resp_valid;

wire                      cmd_seg  = cmd_beat_reg[0];
wire                      out_seg  = out_beat_reg[0];
wire [RAM_SEG_COUNT-1:0]  cmd_seg_onehot = cmd_seg ? 2'b10 : 2'b01;
wire [RAM_SEG_COUNT-1:0]  out_seg_onehot = out_seg ? 2'b10 : 2'b01;

wire cmd_valid = tx_active_reg && !cmd_done_reg;
wire cmd_fire  = cmd_valid && ram_rd_cmd_ready[cmd_seg];
wire [RAM_SEG_COUNT-1:0] resp_ready = (tx_active_reg && i_rd_ready) ? out_seg_onehot : {RAM_SEG_COUNT{1'b0}};
wire out_valid = tx_active_reg && ram_rd_resp_valid[out_seg];
wire out_fire  = out_valid && i_rd_ready;
wire out_last  = (out_beat_reg == tx_last_reg);

wire [RAM_SEG_ADDR_WIDTH-1:0] cmd_addr =
    {{(RAM_SEG_ADDR_WIDTH-SLOT_PTR_WIDTH){1'b0}}, tx_slot_reg} * SLOT_ROWS + (cmd_beat_reg >> 1);

assign o_rd_busy  = tx_active_reg;
assign o_rd_data  = ram_rd_resp_data[out_seg*RAM_SEG_DATA_WIDTH +: RAM_SEG_DATA_WIDTH];
assign o_rd_valid = out_valid;
assign o_rd_last  = out_valid && out_last;

// ---------------------------------------------------------------- sequential
always @(posedge clk) begin
    if (i_resv) resv_ptr_reg <= resv_ptr_reg + 1'b1;
    if (i_done) done_reg[i_done_slot] <= 1'b1;
    if (commit_fire) begin
        done_reg[commit_slot] <= 1'b0;
        commit_ptr_reg        <= commit_ptr_reg + 1'b1;
    end
    if (i_release) free_ptr_reg <= free_ptr_reg + 1'b1;

    if (i_rd_start && !tx_active_reg) begin
        tx_active_reg <= 1'b1;
        tx_slot_reg   <= i_rd_slot;
        tx_last_reg   <= i_rd_beats;
        cmd_beat_reg  <= 6'd1;
        cmd_done_reg  <= 1'b0;
        out_beat_reg  <= 6'd1;
    end
    if (cmd_fire) begin
        if (cmd_beat_reg == tx_last_reg) cmd_done_reg <= 1'b1;
        else                             cmd_beat_reg <= cmd_beat_reg + 1'b1;
    end
    if (out_fire) begin
        out_beat_reg <= out_beat_reg + 1'b1;
        if (out_last) tx_active_reg <= 1'b0;
    end

    if (i_rewind) begin
        resv_ptr_reg <= commit_ptr_reg;
        done_reg     <= {PROPOSAL_SLOT_COUNT{1'b0}};
    end
    if (i_flush || i_clear) begin
        resv_ptr_reg   <= {PW{1'b0}};
        commit_ptr_reg <= {PW{1'b0}};
        free_ptr_reg   <= {PW{1'b0}};
        done_reg       <= {PROPOSAL_SLOT_COUNT{1'b0}};
    end

    if (rst) begin
        resv_ptr_reg   <= {PW{1'b0}};
        commit_ptr_reg <= {PW{1'b0}};
        free_ptr_reg   <= {PW{1'b0}};
        done_reg       <= {PROPOSAL_SLOT_COUNT{1'b0}};
        tx_active_reg  <= 1'b0;
        cmd_done_reg   <= 1'b0;
    end
end

// ---------------------------------------------------------------- the RAM
dma_psdpram #(
    .SIZE(RAM_SIZE),
    .SEG_COUNT(RAM_SEG_COUNT),
    .SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH),
    .SEG_BE_WIDTH(RAM_SEG_BE_WIDTH),
    .SEG_ADDR_WIDTH(RAM_SEG_ADDR_WIDTH),
    .PIPELINE(RAM_PIPELINE)
)
req_ram_inst (
    .clk(clk),
    .rst(rst),

    .wr_cmd_be(dma_ram_wr_cmd_be),
    .wr_cmd_addr(dma_ram_wr_cmd_addr),
    .wr_cmd_data(dma_ram_wr_cmd_data),
    .wr_cmd_valid(dma_ram_wr_cmd_valid),
    .wr_cmd_ready(dma_ram_wr_cmd_ready),
    .wr_done(dma_ram_wr_done),

    .rd_cmd_addr({RAM_SEG_COUNT{cmd_addr}}),
    .rd_cmd_valid(cmd_valid ? cmd_seg_onehot : {RAM_SEG_COUNT{1'b0}}),
    .rd_cmd_ready(ram_rd_cmd_ready),
    .rd_resp_data(ram_rd_resp_data),
    .rd_resp_valid(ram_rd_resp_valid),
    .rd_resp_ready(resp_ready)
);

endmodule

`resetall
