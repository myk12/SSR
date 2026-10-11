`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * scar_s2mm - the decision buffer (paper, 3.1: "two memory-mapped buffers
 * separated for input proposals and consensus decisions using memory-to-
 * stream interfaces"): the engine's decision records into a host ring.
 *
 * A record (scar_packet.vh) is written beat by beat into an on-chip staging
 * ring of fixed-size slots and committed; each committed record is then one
 * DMA write into the host's record ring (same slot size) and, once it has
 * completed, a 64-byte completion descriptor on the control DMA - the scheme
 * of the Waverunner baseline's MCDMA, without its batching (the paper says
 * nothing about batching decisions). One transfer at a time.
 *
 * o_room: a free staging slot and room in the host's ring (counting what is
 * staged). The engine does not decide without it (it stops: reason 3).
 * Addresses advance by the slot size instead of being multiplied out.
 */

module scar_s2mm #
(
    parameter DMA_ADDR_WIDTH = 64,
    parameter DMA_LEN_WIDTH  = 16,
    parameter DMA_TAG_WIDTH  = 13,
    parameter RAM_SEL_WIDTH  = 1,
    parameter RAM_ADDR_WIDTH = 19,
    parameter RAM_SEG_COUNT  = 2,
    parameter RAM_SEG_DATA_WIDTH = 512,
    parameter RAM_SEG_BE_WIDTH = RAM_SEG_DATA_WIDTH/8,
    parameter RAM_SEG_ADDR_WIDTH = RAM_ADDR_WIDTH - $clog2(RAM_SEG_COUNT*RAM_SEG_BE_WIDTH),
    parameter RAM_PIPELINE = 2,
    parameter STAGE_BEATS = 2048,                 // 128 KiB
    parameter [DMA_TAG_WIDTH-1:0] TAG_DATA = 0,
    parameter [DMA_TAG_WIDTH-1:0] TAG_CPL  = 1
)
(
    input  wire                         clk,
    input  wire                         rst,

    input  wire                         i_clear,
    input  wire [7:0]                   i_rec_beats,     // a slot, in beats (even, <= 130)
    input  wire [10:0]                  i_stage_slots,   // floor(STAGE_BEATS / i_rec_beats)
    input  wire [DMA_ADDR_WIDTH-1:0]    i_rec_base,
    input  wire [4:0]                   i_rec_depth_log2,
    input  wire [31:0]                  i_rec_consumer,
    input  wire [DMA_ADDR_WIDTH-1:0]    i_cpl_base,
    input  wire [4:0]                   i_cpl_depth_log2,
    input  wire [31:0]                  i_cpl_consumer,
    input  wire [7:0]                   i_node_id,
    input  wire [47:0]                  i_ptp_tod,

    output reg                          o_room = 1'b0,
    input  wire                         i_wvalid,
    input  wire [511:0]                 i_wdata,
    input  wire                         i_wcommit,

    output wire [31:0]                  o_written,       // records in host memory with their descriptor
    output wire                         o_idle,

    output wire [DMA_ADDR_WIDTH-1:0]    m_axis_data_desc_dma_addr,
    output wire [RAM_SEL_WIDTH-1:0]     m_axis_data_desc_ram_sel,
    output wire [RAM_ADDR_WIDTH-1:0]    m_axis_data_desc_ram_addr,
    output wire [DMA_LEN_WIDTH-1:0]     m_axis_data_desc_len,
    output wire [DMA_TAG_WIDTH-1:0]     m_axis_data_desc_tag,
    output wire                         m_axis_data_desc_valid,
    input  wire                         m_axis_data_desc_ready,
    input  wire [DMA_TAG_WIDTH-1:0]     s_axis_data_status_tag,
    input  wire [3:0]                   s_axis_data_status_error,
    input  wire                         s_axis_data_status_valid,
    input  wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0]  data_ram_rd_cmd_addr,
    input  wire [RAM_SEG_COUNT-1:0]                     data_ram_rd_cmd_valid,
    output wire [RAM_SEG_COUNT-1:0]                     data_ram_rd_cmd_ready,
    output wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0]  data_ram_rd_resp_data,
    output wire [RAM_SEG_COUNT-1:0]                     data_ram_rd_resp_valid,
    input  wire [RAM_SEG_COUNT-1:0]                     data_ram_rd_resp_ready,

    output wire [DMA_ADDR_WIDTH-1:0]    m_axis_ctrl_desc_dma_addr,
    output wire [RAM_SEL_WIDTH-1:0]     m_axis_ctrl_desc_ram_sel,
    output wire [RAM_ADDR_WIDTH-1:0]    m_axis_ctrl_desc_ram_addr,
    output wire [DMA_LEN_WIDTH-1:0]     m_axis_ctrl_desc_len,
    output wire [DMA_TAG_WIDTH-1:0]     m_axis_ctrl_desc_tag,
    output wire                         m_axis_ctrl_desc_valid,
    input  wire                         m_axis_ctrl_desc_ready,
    input  wire [DMA_TAG_WIDTH-1:0]     s_axis_ctrl_status_tag,
    input  wire [3:0]                   s_axis_ctrl_status_error,
    input  wire                         s_axis_ctrl_status_valid,
    input  wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0]  ctrl_ram_rd_cmd_addr,
    input  wire [RAM_SEG_COUNT-1:0]                     ctrl_ram_rd_cmd_valid,
    output wire [RAM_SEG_COUNT-1:0]                     ctrl_ram_rd_cmd_ready,
    output wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0]  ctrl_ram_rd_resp_data,
    output wire [RAM_SEG_COUNT-1:0]                     ctrl_ram_rd_resp_valid,
    input  wire [RAM_SEG_COUNT-1:0]                     ctrl_ram_rd_resp_ready,

    output reg  [31:0]                  o_cnt_errors = 32'd0
);

`include "scar_packet.vh"

// ---------------------------------------------------------------- staging
reg [31:0] staged = 32'd0;         // records committed
reg [31:0] seq = 32'd0;            // records written with their descriptor
reg [31:0] cpl_seq = 32'd0;
reg [16:0] wslot_base = 17'd0;     // first beat of the slot being written
reg [10:0] wslot = 11'd0;
reg [16:0] wbeat = 17'd0;          // beat being written (staging RAM)
reg [16:0] hslot_base = 17'd0;     // first beat of the record at seq
reg [10:0] hslot = 11'd0;

assign o_written = seq;

always @(posedge clk) begin
    o_room <= ((staged - seq) < {21'd0, i_stage_slots} - 32'd1)
           && ((staged - i_rec_consumer) < (32'd1 << i_rec_depth_log2) - 32'd1);
    if (i_wvalid) wbeat <= wbeat + 17'd1;
    if (i_wcommit) begin
        staged <= staged + 32'd1;
        if (wslot + 11'd1 == i_stage_slots) begin
            wslot <= 11'd0; wslot_base <= 17'd0; wbeat <= 17'd0;
        end else begin
            wslot <= wslot + 11'd1;
            wslot_base <= wslot_base + {9'd0, i_rec_beats};
            wbeat <= wslot_base + {9'd0, i_rec_beats};
        end
    end
    if (i_clear || rst) begin
        staged <= 32'd0; wslot <= 11'd0; wslot_base <= 17'd0; wbeat <= 17'd0; o_room <= 1'b0;
    end
end

wire [RAM_SEG_COUNT-1:0] wr_seg = wbeat[0] ? 2'b10 : 2'b01;

dma_psdpram #(
    .SIZE(STAGE_BEATS * 64),
    .SEG_COUNT(RAM_SEG_COUNT),
    .SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH),
    .SEG_BE_WIDTH(RAM_SEG_BE_WIDTH),
    .SEG_ADDR_WIDTH(RAM_SEG_ADDR_WIDTH),
    .PIPELINE(RAM_PIPELINE)
) stage_ram_inst (
    .clk(clk),
    .rst(rst),
    .wr_cmd_be({RAM_SEG_COUNT*RAM_SEG_BE_WIDTH{1'b1}}),
    .wr_cmd_addr({RAM_SEG_COUNT{wbeat[RAM_SEG_ADDR_WIDTH:1]}}),
    .wr_cmd_data({RAM_SEG_COUNT{i_wdata}}),
    .wr_cmd_valid(i_wvalid ? wr_seg : {RAM_SEG_COUNT{1'b0}}),
    .wr_cmd_ready(),
    .wr_done(),
    .rd_cmd_addr(data_ram_rd_cmd_addr),
    .rd_cmd_valid(data_ram_rd_cmd_valid),
    .rd_cmd_ready(data_ram_rd_cmd_ready),
    .rd_resp_data(data_ram_rd_resp_data),
    .rd_resp_valid(data_ram_rd_resp_valid),
    .rd_resp_ready(data_ram_rd_resp_ready)
);

// ---------------------------------------------------------------- the transfers
localparam [2:0] S_IDLE = 3'd0, S_DATA = 3'd1, S_DATA_WAIT = 3'd2, S_CPL = 3'd3, S_CPL_WAIT = 3'd4;
reg [2:0] state = S_IDLE;

reg [DMA_ADDR_WIDTH-1:0] host_off = 0;          // the record at seq, in the host ring
reg [31:0]               host_pos = 32'd0;
reg                      ddesc_valid = 1'b0, cdesc_valid = 1'b0;
reg [DMA_ADDR_WIDTH-1:0] ddesc_addr = 0, cdesc_addr = 0;
reg [RAM_ADDR_WIDTH-1:0] ddesc_ram = 0;
reg [DMA_LEN_WIDTH-1:0]  ddesc_len = 0;
reg [511:0]              cpl = 512'd0;
reg                      pend = 1'b0, cpl_room = 1'b0;

always @(posedge clk) begin
    pend     <= (staged != seq);
    cpl_room <= (cpl_seq - i_cpl_consumer) < (32'd1 << i_cpl_depth_log2);
    case (state)
        S_IDLE: if (pend && cpl_room && staged != seq) begin
            ddesc_addr  <= i_rec_base + host_off;
            ddesc_ram   <= {hslot_base, 6'd0};
            ddesc_len   <= {2'd0, i_rec_beats, 6'd0};
            ddesc_valid <= 1'b1;
            state       <= S_DATA;
        end
        S_DATA: if (m_axis_data_desc_ready) begin
            ddesc_valid <= 1'b0;
            state       <= S_DATA_WAIT;
        end
        S_DATA_WAIT: if (s_axis_data_status_valid && s_axis_data_status_tag == TAG_DATA) begin
            if (s_axis_data_status_error != 4'd0) o_cnt_errors <= o_cnt_errors + 32'd1;
            cpl <= 512'd0;
            cpl[0   +: 32] <= SCAR_CPL_MAGIC;
            cpl[32  +: 16] <= 16'd1;
            cpl[48  +: 8]  <= i_node_id;
            cpl[64  +: 64] <= {32'd0, seq + 32'd1};
            cpl[128 +: 32] <= i_ptp_tod[31:0];
            cpl[160 +: 16] <= i_ptp_tod[47:32];
            cdesc_addr  <= i_cpl_base + ({{(DMA_ADDR_WIDTH-32){1'b0}}, cpl_seq & ((32'd1 << i_cpl_depth_log2) - 32'd1)} << 6);
            cdesc_valid <= 1'b1;
            state       <= S_CPL;
        end
        S_CPL: if (m_axis_ctrl_desc_ready) begin
            cdesc_valid <= 1'b0;
            state       <= S_CPL_WAIT;
        end
        S_CPL_WAIT: if (s_axis_ctrl_status_valid && s_axis_ctrl_status_tag == TAG_CPL) begin
            if (s_axis_ctrl_status_error != 4'd0) o_cnt_errors <= o_cnt_errors + 32'd1;
            seq     <= seq + 32'd1;
            cpl_seq <= cpl_seq + 32'd1;
            if (hslot + 11'd1 == i_stage_slots) begin
                hslot <= 11'd0; hslot_base <= 17'd0;
            end else begin
                hslot <= hslot + 11'd1; hslot_base <= hslot_base + {9'd0, i_rec_beats};
            end
            if (host_pos + 32'd1 == (32'd1 << i_rec_depth_log2)) begin
                host_pos <= 32'd0; host_off <= 0;
            end else begin
                host_pos <= host_pos + 32'd1;
                host_off <= host_off + {{(DMA_ADDR_WIDTH-14){1'b0}}, i_rec_beats, 6'd0};
            end
            pend  <= 1'b0;
            state <= S_IDLE;
        end
        default: state <= S_IDLE;
    endcase

    if (i_clear || rst) begin
        state <= S_IDLE; seq <= 32'd0; cpl_seq <= 32'd0; hslot <= 11'd0; hslot_base <= 17'd0;
        host_pos <= 32'd0; host_off <= 0; ddesc_valid <= 1'b0; cdesc_valid <= 1'b0; pend <= 1'b0;
    end
    if (rst) o_cnt_errors <= 32'd0;
end

assign o_idle = (state == S_IDLE) && (staged == seq);

assign m_axis_data_desc_dma_addr = ddesc_addr;
assign m_axis_data_desc_ram_sel  = {RAM_SEL_WIDTH{1'b0}};
assign m_axis_data_desc_ram_addr = ddesc_ram;
assign m_axis_data_desc_len      = ddesc_len;
assign m_axis_data_desc_tag      = TAG_DATA;
assign m_axis_data_desc_valid    = ddesc_valid;

assign m_axis_ctrl_desc_dma_addr = cdesc_addr;
assign m_axis_ctrl_desc_ram_sel  = {RAM_SEL_WIDTH{1'b0}};
assign m_axis_ctrl_desc_ram_addr = {RAM_ADDR_WIDTH{1'b0}};
assign m_axis_ctrl_desc_len      = 16'd64;
assign m_axis_ctrl_desc_tag      = TAG_CPL;
assign m_axis_ctrl_desc_valid    = cdesc_valid;

// the control DMA reads the descriptor at RAM address 0: every segment answers with it
genvar gs;
generate for (gs = 0; gs < RAM_SEG_COUNT; gs = gs + 1) begin : g_seg
    reg                          resp_valid_reg = 1'b0;
    reg [RAM_SEG_DATA_WIDTH-1:0] resp_data_reg  = {RAM_SEG_DATA_WIDTH{1'b0}};
    wire cmd_ready = !resp_valid_reg || ctrl_ram_rd_resp_ready[gs];
    always @(posedge clk) begin
        if (ctrl_ram_rd_cmd_valid[gs] && cmd_ready) begin
            resp_valid_reg <= 1'b1;
            resp_data_reg  <= cpl;
        end else if (ctrl_ram_rd_resp_ready[gs])
            resp_valid_reg <= 1'b0;
        if (rst) resp_valid_reg <= 1'b0;
    end
    assign ctrl_ram_rd_cmd_ready[gs]  = cmd_ready;
    assign ctrl_ram_rd_resp_valid[gs] = resp_valid_reg;
    assign ctrl_ram_rd_resp_data[gs*RAM_SEG_DATA_WIDTH +: RAM_SEG_DATA_WIDTH] = resp_data_reg;
end endgenerate

endmodule

`resetall
