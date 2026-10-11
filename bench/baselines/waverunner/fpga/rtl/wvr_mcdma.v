`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * wvr_mcdma - the user-space log writer: Waverunner's MCDMA (paper, 4.1 and
 * 4.3) on Corundum's DMA.
 *
 * Messages (wvr_packet.vh: ENTRY, COMMIT, REJECT, HALT) are written into an
 * on-chip staging ring of fixed-size slots, one at a time, beat by beat. The
 * writer moves them to the host's log ring, in order:
 *
 *   batching (4.3): "collects messages until one of two conditions is met:
 *   either a preconfigured batch size is reached or a pre-configured timeout
 *   is reached without new messages" - i_batch and i_batch_timeout (cycles).
 *   i_batch = 1 is no batching, the paper's 1.8 us configuration.
 *
 *   one transfer: the batch's messages, consecutive in both rings, as ONE DMA
 *   write (a batch also ends where either ring wraps); when it has completed,
 *   the 64-byte completion descriptor ("once the MCDMA completes a
 *   transaction, it updates the metadata") on the control DMA. One transfer
 *   at a time.
 *
 * "In the case that Raft traffic arrives too fast to transfer to the host and
 * the MCDMA ring buffer becomes full, the Waverunner hardware will drop the
 * packets": o_room says a message may be started - a free staging slot and
 * room in the host's log ring (counting what is staged); the receive side
 * drops an APPEND without it, the leader's generator waits.
 */

module wvr_mcdma #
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

    input  wire                         i_clear,         // empty it (disabled, idle)
    input  wire [5:0]                   i_msg_beats,     // a slot, in beats (even)
    input  wire [10:0]                  i_stage_slots,   // floor(STAGE_BEATS / i_msg_beats)
    input  wire [DMA_ADDR_WIDTH-1:0]    i_log_base,
    input  wire [4:0]                   i_log_depth_log2,
    input  wire [31:0]                  i_log_consumer,  // messages the host has read
    input  wire [DMA_ADDR_WIDTH-1:0]    i_cpl_base,
    input  wire [4:0]                   i_cpl_depth_log2,
    input  wire [31:0]                  i_cpl_consumer,  // descriptors the host has read
    input  wire [15:0]                  i_batch,         // >= 1
    input  wire [31:0]                  i_batch_timeout, // cycles
    input  wire [7:0]                   i_node_id,
    input  wire [47:0]                  i_ptp_tod,       // {sec[15:0], ns}

    // ---- the message writer (one message at a time)
    output wire                         o_room,
    input  wire                         i_wvalid,        // a beat
    input  wire [511:0]                 i_wdata,
    input  wire                         i_wcommit,       // the message is complete (no beat this cycle)
    input  wire                         i_wdrop,         // forget the beats written (no beat this cycle)

    output wire [31:0]                  o_staged,        // messages committed
    output wire [31:0]                  o_written,       // messages in host memory with their descriptor
    output wire [31:0]                  o_cpl_seq,       // descriptors written
    output wire                         o_idle,

    // ---- data DMA write + its RAM read port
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

    // ---- control DMA write (descriptors) + its RAM read port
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

    output reg  [31:0]                  o_cnt_transfers = 32'd0,
    output reg  [31:0]                  o_cnt_errors = 32'd0
);

`include "wvr_packet.vh"

// ---------------------------------------------------------------- staging
reg [31:0] staged_reg = 32'd0;     // messages committed
reg [31:0] seq_reg = 32'd0;        // messages whose transfer and descriptor are done
reg [31:0] cpl_seq_reg = 32'd0;
reg [10:0] wslot_reg = 11'd0;      // slot being written
reg [16:0] wbase_reg = 17'd0;      // its first beat (slots advance by i_msg_beats: no multiplier)
reg [16:0] wbeat_addr = 17'd0;     // the beat being written
reg [10:0] hslot_reg = 11'd0;      // slot of message seq_reg
reg [16:0] hbase_reg = 17'd0;      // its first beat
reg        room_reg = 1'b0;

// Registered, one message short of full: a message is begun on o_room and
// committed a few cycles later, and the register lags a commit by a cycle.
assign o_room = room_reg;
assign o_staged  = staged_reg;
assign o_written = seq_reg;
assign o_cpl_seq = cpl_seq_reg;

wire [RAM_SEG_COUNT-1:0] wr_seg = wbeat_addr[0] ? 2'b10 : 2'b01;
wire [RAM_SEG_ADDR_WIDTH-1:0] wr_row = wbeat_addr[RAM_SEG_ADDR_WIDTH:1];

always @(posedge clk) begin
    room_reg <= ((staged_reg - seq_reg) < {21'd0, i_stage_slots} - 32'd1)
             && ((staged_reg - i_log_consumer) < (32'd1 << i_log_depth_log2) - 32'd1);
    if (i_wvalid) wbeat_addr <= wbeat_addr + 17'd1;
    if (i_wdrop) wbeat_addr <= wbase_reg;
    if (i_wcommit) begin
        staged_reg <= staged_reg + 32'd1;
        if (wslot_reg + 11'd1 == i_stage_slots) begin
            wslot_reg <= 11'd0; wbase_reg <= 17'd0; wbeat_addr <= 17'd0;
        end else begin
            wslot_reg  <= wslot_reg + 11'd1;
            wbase_reg  <= wbase_reg + {11'd0, i_msg_beats};
            wbeat_addr <= wbase_reg + {11'd0, i_msg_beats};
        end
    end
    if (i_clear || rst) begin
        wslot_reg  <= 11'd0;
        wbase_reg  <= 17'd0;
        wbeat_addr <= 17'd0;
        staged_reg <= 32'd0;
        room_reg   <= 1'b0;
    end
end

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
    .wr_cmd_addr({RAM_SEG_COUNT{wr_row}}),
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
localparam [2:0] S_IDLE = 3'd0, S_DATA = 3'd1, S_DATA_WAIT = 3'd2, S_CPL = 3'd3, S_CPL_WAIT = 3'd4, S_PREP = 3'd5;
reg [2:0] state_reg = S_IDLE;

reg  [31:0] timer_reg = 32'd0;
reg  [31:0] pending_q = 32'd0, to_log_end_q = 32'd0, to_stage_end_q = 32'd0;
reg         go_q = 1'b0;
reg  [1:0]  settle_reg = 2'd2;
reg  [31:0] log_pos_reg = 32'd0;                  // seq_reg's position in the host ring
reg  [DMA_ADDR_WIDTH-1:0] log_off_reg = 0;        // and its byte offset

// Stage 1 (every cycle, registered): what is pending and how far each ring
// runs before it wraps. While the writer is idle these only grow (messages
// are committed, the host consumes), so a decision made on values a cycle old
// is never too large.
always @(posedge clk) begin
    pending_q      <= staged_reg - seq_reg;
    to_log_end_q   <= (32'd1 << i_log_depth_log2) - log_pos_reg;
    to_stage_end_q <= {21'd0, i_stage_slots - hslot_reg};
    go_q           <= (staged_reg != seq_reg)
                   && ((cpl_seq_reg - i_cpl_consumer) < (32'd1 << i_cpl_depth_log2))
                   && (((staged_reg - seq_reg) >= {16'd0, i_batch}) || (timer_reg >= i_batch_timeout));
end
wire [31:0] cap = (pending_q < {16'd0, i_batch}) ? pending_q : {16'd0, i_batch};
wire [31:0] n_a = (cap < to_log_end_q) ? cap : to_log_end_q;
wire [31:0] n_now = (n_a < to_stage_end_q) ? n_a : to_stage_end_q;

reg [15:0]              n_reg = 16'd0;
reg                     ddesc_valid_reg = 1'b0, cdesc_valid_reg = 1'b0;
reg [DMA_ADDR_WIDTH-1:0] ddesc_addr_reg = 0, cdesc_addr_reg = 0;
reg [RAM_ADDR_WIDTH-1:0] ddesc_ram_reg = 0;
reg [DMA_LEN_WIDTH-1:0]  ddesc_len_reg = 0;
reg [511:0]             cpl_reg = 512'd0;

wire [15:0] msg_bytes = {4'd0, i_msg_beats, 6'd0};

always @(posedge clk) begin
    if (state_reg == S_IDLE && staged_reg != seq_reg) begin
        if (timer_reg != 32'hFFFFFFFF) timer_reg <= timer_reg + 32'd1;
    end else
        timer_reg <= 32'd0;

    case (state_reg)
        S_IDLE: if (settle_reg != 2'd0) settle_reg <= settle_reg - 2'd1;
        else if (go_q) begin
            n_reg          <= n_now[15:0];
            ddesc_addr_reg <= i_log_base + log_off_reg;
            ddesc_ram_reg  <= {hbase_reg, 6'd0};
            state_reg      <= S_PREP;
        end
        S_PREP: begin                                  // stage 2: the length
            ddesc_len_reg   <= n_reg * msg_bytes;
            ddesc_valid_reg <= 1'b1;
            state_reg       <= S_DATA;
        end
        S_DATA: if (m_axis_data_desc_ready) begin
            ddesc_valid_reg <= 1'b0;
            state_reg       <= S_DATA_WAIT;
        end
        S_DATA_WAIT: if (s_axis_data_status_valid && s_axis_data_status_tag == TAG_DATA) begin
            if (s_axis_data_status_error != 4'd0) o_cnt_errors <= o_cnt_errors + 32'd1;
            cpl_reg <= 512'd0;
            cpl_reg[0   +: 32] <= WVR_CPL_MAGIC;
            cpl_reg[32  +: 16] <= n_reg;
            cpl_reg[48  +: 8]  <= i_node_id;
            cpl_reg[64  +: 64] <= {32'd0, seq_reg + {16'd0, n_reg}};
            cpl_reg[128 +: 32] <= i_ptp_tod[31:0];
            cpl_reg[160 +: 16] <= i_ptp_tod[47:32];
            cdesc_addr_reg  <= i_cpl_base + ({{(DMA_ADDR_WIDTH-32){1'b0}}, cpl_seq_reg & ((32'd1 << i_cpl_depth_log2) - 32'd1)} << 6);
            cdesc_valid_reg <= 1'b1;
            state_reg       <= S_CPL;
        end
        S_CPL: if (m_axis_ctrl_desc_ready) begin
            cdesc_valid_reg <= 1'b0;
            state_reg       <= S_CPL_WAIT;
        end
        S_CPL_WAIT: if (s_axis_ctrl_status_valid && s_axis_ctrl_status_tag == TAG_CPL) begin
            if (s_axis_ctrl_status_error != 4'd0) o_cnt_errors <= o_cnt_errors + 32'd1;
            seq_reg         <= seq_reg + {16'd0, n_reg};
            cpl_seq_reg     <= cpl_seq_reg + 32'd1;
            if (hslot_reg + n_reg[10:0] == i_stage_slots) begin
                hslot_reg <= 11'd0; hbase_reg <= 17'd0;
            end else begin
                hslot_reg <= hslot_reg + n_reg[10:0];
                hbase_reg <= hbase_reg + {7'd0, ddesc_len_reg[15:6]};
            end
            if (log_pos_reg + {16'd0, n_reg} == (32'd1 << i_log_depth_log2)) begin
                log_pos_reg <= 32'd0; log_off_reg <= 0;
            end else begin
                log_pos_reg <= log_pos_reg + {16'd0, n_reg};
                log_off_reg <= log_off_reg + {{(DMA_ADDR_WIDTH-DMA_LEN_WIDTH){1'b0}}, ddesc_len_reg};
            end
            o_cnt_transfers <= o_cnt_transfers + 32'd1;
            settle_reg      <= 2'd2;                   // stage 1 has to see the new seq_reg first
            state_reg       <= S_IDLE;
        end
        default: state_reg <= S_IDLE;
    endcase

    if (i_clear || rst) begin
        state_reg       <= S_IDLE;
        seq_reg         <= 32'd0;
        cpl_seq_reg     <= 32'd0;
        hslot_reg       <= 11'd0;
        hbase_reg       <= 17'd0;
        log_pos_reg     <= 32'd0;
        log_off_reg     <= 0;
        settle_reg      <= 2'd2;
        ddesc_valid_reg <= 1'b0;
        cdesc_valid_reg <= 1'b0;
    end
    if (rst) begin
        o_cnt_transfers <= 32'd0;
        o_cnt_errors    <= 32'd0;
    end
end

assign o_idle = (state_reg == S_IDLE) && (staged_reg == seq_reg);

assign m_axis_data_desc_dma_addr = ddesc_addr_reg;
assign m_axis_data_desc_ram_sel  = {RAM_SEL_WIDTH{1'b0}};
assign m_axis_data_desc_ram_addr = ddesc_ram_reg;
assign m_axis_data_desc_len      = ddesc_len_reg;
assign m_axis_data_desc_tag      = TAG_DATA;
assign m_axis_data_desc_valid    = ddesc_valid_reg;

assign m_axis_ctrl_desc_dma_addr = cdesc_addr_reg;
assign m_axis_ctrl_desc_ram_sel  = {RAM_SEL_WIDTH{1'b0}};
assign m_axis_ctrl_desc_ram_addr = {RAM_ADDR_WIDTH{1'b0}};
assign m_axis_ctrl_desc_len      = 16'd64;
assign m_axis_ctrl_desc_tag      = TAG_CPL;
assign m_axis_ctrl_desc_valid    = cdesc_valid_reg;

// the control DMA reads the descriptor at RAM address 0: every segment answers with it
genvar gs;
generate for (gs = 0; gs < RAM_SEG_COUNT; gs = gs + 1) begin : g_seg
    reg                          resp_valid_reg = 1'b0;
    reg [RAM_SEG_DATA_WIDTH-1:0] resp_data_reg  = {RAM_SEG_DATA_WIDTH{1'b0}};
    wire cmd_ready = !resp_valid_reg || ctrl_ram_rd_resp_ready[gs];
    always @(posedge clk) begin
        if (ctrl_ram_rd_cmd_valid[gs] && cmd_ready) begin
            resp_valid_reg <= 1'b1;
            resp_data_reg  <= cpl_reg;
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
