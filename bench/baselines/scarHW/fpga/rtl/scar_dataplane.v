`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * scar_dataplane - the scarHW baseline (arXiv 2608.24622, "scarHW vanilla",
 * Fig. 2a) inside Corundum's mqnic_app_block, built as the paper describes it
 * on the same shell as Synsus: same Corundum, same interface tap (the app
 * block's `if` streams), same DMA engines.
 *
 *   scar_csr                 the hardware settings (scarHW-server's, 3.1)
 *   scar_proposal_dma_reader + scar_req_buffer
 *                            the proposal buffer (MM2S): requests from the host's proposal
 *                            ring, Synsus's intake; the engine's pending requests
 *   scar_engine              the consensus engine (POPUC, Alg. 2, back to back as POPTOB,
 *                            Alg. 4), the round timer, the bootstrapper (sync-start, Alg. 3)
 *   scar_tx                  the packet broadcaster: one unicast UDP frame per destination
 *   scar_rx_demux            the parser's front: scarHW's UDP frames out of the receive stream
 *   scar_s2mm                the decision buffer (S2MM): decision records to the host
 *
 * One engine (the vanilla variant); the paper's pipelined variant runs up to
 * 31 of them behind a dispatcher and an aggregator (Fig. 2b).
 * Everything here follows the paper where it says something and is the plain
 * version where it does not (docs/design.md lists each such choice).
 */
module scar_dataplane #
(
    parameter APP_ID = 0,
    parameter REG_ADDR_WIDTH    = 24,
    parameter REG_DATA_WIDTH    = 32,
    parameter REG_STRB_WIDTH    = (REG_DATA_WIDTH / 8),
    parameter IF_COUNT      = 2,
    parameter SCAR_IF_INDEX  = 0,
    parameter PORTS_PER_IF  = 1,
    parameter SCHED_PER_IF  = PORTS_PER_IF, 
    parameter PORT_COUNT    = IF_COUNT * PORTS_PER_IF,
    parameter PTP_CLK_PERIOD_NS_NUM     = 4,
    parameter PTP_CLK_PERIOD_NS_DENOM   = 1,
    parameter PTP_PORT_CDC_PIPELINE     = 0,
    parameter PTP_PEROUT_ENABLE         = 0,
    parameter PTP_PEROUT_COUNT          = 1,
    parameter PTP_TS_ENABLE     = 1,
    parameter PTP_TS_FMT_TOD    = 0,
    parameter PTP_TS_WIDTH      = PTP_TS_FMT_TOD ? 96 : 48,
    parameter TX_TAG_WIDTH      = 16,
    parameter MAX_TX_SIZE       = 9214,
    parameter MAX_RX_SIZE       = 9214,
    parameter DMA_ADDR_WIDTH = 64,
    parameter DMA_IMM_ENABLE = 0,
    parameter DMA_IMM_WIDTH = 32,
    parameter DMA_LEN_WIDTH = 16,
    parameter DMA_TAG_WIDTH = 13,
    parameter RAM_SEL_WIDTH = 1,
    parameter RAM_ADDR_WIDTH = 19,
    parameter RAM_SEG_COUNT = 2,
    parameter RAM_SEG_DATA_WIDTH = 512 * 2 / RAM_SEG_COUNT,
    parameter RAM_SEG_BE_WIDTH = (RAM_SEG_DATA_WIDTH / 8),
    parameter RAM_SEG_ADDR_WIDTH = RAM_ADDR_WIDTH - $clog2(RAM_SEG_COUNT * RAM_SEG_BE_WIDTH),
    parameter RAM_PIPELINE = 2,
    parameter AXIS_IF_DATA_WIDTH = 512,
    parameter AXIS_IF_KEEP_WIDTH = (AXIS_IF_DATA_WIDTH / 8),
    parameter AXIS_IF_TX_ID_WIDTH = 13,
    parameter AXIS_IF_RX_ID_WIDTH = PORTS_PER_IF > 1 ? $clog2(PORTS_PER_IF) : 1,
    parameter AXIS_IF_TX_DEST_WIDTH = $clog2(PORTS_PER_IF) + 4,
    parameter AXIS_IF_RX_DEST_WIDTH = 9,
    parameter AXIS_IF_TX_USER_WIDTH = TX_TAG_WIDTH + 1,
    parameter AXIS_IF_RX_USER_WIDTH = (PTP_TS_ENABLE ? PTP_TS_WIDTH : 0) + 1,
    parameter P_SYS_CLOCK_FREQ_HZ = 250_000_000
)
(
    input  wire                                     clk,
    input  wire                                     rst,
    input  wire [REG_ADDR_WIDTH-1:0]                reg_wr_addr,
    input  wire [REG_DATA_WIDTH-1:0]                reg_wr_data,
    input  wire [REG_STRB_WIDTH-1:0]                reg_wr_strb,
    input  wire                                     reg_wr_en,
    output wire                                     reg_wr_wait,
    output wire                                     reg_wr_ack,
    input  wire [REG_ADDR_WIDTH-1:0]                reg_rd_addr,
    input  wire                                     reg_rd_en,
    output wire [REG_DATA_WIDTH-1:0]                reg_rd_data,
    output wire                                     reg_rd_wait,
    output wire                                     reg_rd_ack,
    output wire [DMA_ADDR_WIDTH-1:0]                m_axis_data_dma_read_desc_dma_addr,
    output wire [RAM_SEL_WIDTH-1:0]                 m_axis_data_dma_read_desc_ram_sel,
    output wire [RAM_ADDR_WIDTH-1:0]                m_axis_data_dma_read_desc_ram_addr,
    output wire [DMA_LEN_WIDTH-1:0]                 m_axis_data_dma_read_desc_len,
    output wire [DMA_TAG_WIDTH-1:0]                 m_axis_data_dma_read_desc_tag,
    output wire                                     m_axis_data_dma_read_desc_valid,
    input  wire                                     m_axis_data_dma_read_desc_ready,
    input wire [DMA_TAG_WIDTH-1:0]                  s_axis_data_dma_read_desc_status_tag,
    input wire [3:0]                                s_axis_data_dma_read_desc_status_error,
    input wire                                      s_axis_data_dma_read_desc_status_valid,
    output wire [DMA_ADDR_WIDTH-1:0]                m_axis_data_dma_write_desc_dma_addr,
    output wire [RAM_SEL_WIDTH-1:0]                 m_axis_data_dma_write_desc_ram_sel,
    output wire [RAM_ADDR_WIDTH-1:0]                m_axis_data_dma_write_desc_ram_addr,
    output wire [DMA_IMM_WIDTH-1:0]                 m_axis_data_dma_write_desc_imm,
    output wire                                     m_axis_data_dma_write_desc_imm_en,
    output wire [DMA_LEN_WIDTH-1:0]                 m_axis_data_dma_write_desc_len,
    output wire [DMA_TAG_WIDTH-1:0]                 m_axis_data_dma_write_desc_tag,
    output wire                                     m_axis_data_dma_write_desc_valid,
    input  wire                                     m_axis_data_dma_write_desc_ready,
    input wire [DMA_TAG_WIDTH-1:0]                  s_axis_data_dma_write_desc_status_tag,
    input wire [3:0]                                s_axis_data_dma_write_desc_status_error,
    input wire                                      s_axis_data_dma_write_desc_status_valid,
    input wire [RAM_SEG_COUNT*RAM_SEL_WIDTH-1:0]            data_dma_ram_wr_cmd_sel,
    input wire [RAM_SEG_COUNT*RAM_SEG_BE_WIDTH-1:0]         data_dma_ram_wr_cmd_be,
    input wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0]       data_dma_ram_wr_cmd_addr,
    input wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0]       data_dma_ram_wr_cmd_data,
    input wire [RAM_SEG_COUNT-1:0]                          data_dma_ram_wr_cmd_valid,
    output wire [RAM_SEG_COUNT-1:0]                         data_dma_ram_wr_cmd_ready,
    output wire [RAM_SEG_COUNT-1:0]                         data_dma_ram_wr_done,
    input wire [RAM_SEG_COUNT*RAM_SEL_WIDTH-1:0]            data_dma_ram_rd_cmd_sel,
    input wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0]       data_dma_ram_rd_cmd_addr,
    input wire [RAM_SEG_COUNT-1:0]                          data_dma_ram_rd_cmd_valid,
    output wire [RAM_SEG_COUNT-1:0]                         data_dma_ram_rd_cmd_ready,
    output wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0]      data_dma_ram_rd_resp_data,
    output wire [RAM_SEG_COUNT-1:0]                         data_dma_ram_rd_resp_valid,
    input wire [RAM_SEG_COUNT-1:0]                          data_dma_ram_rd_resp_ready,
    output wire [DMA_ADDR_WIDTH-1:0]                m_axis_ctrl_dma_write_desc_dma_addr,
    output wire [RAM_SEL_WIDTH-1:0]                 m_axis_ctrl_dma_write_desc_ram_sel,
    output wire [RAM_ADDR_WIDTH-1:0]                m_axis_ctrl_dma_write_desc_ram_addr,
    output wire [DMA_IMM_WIDTH-1:0]                 m_axis_ctrl_dma_write_desc_imm,
    output wire                                     m_axis_ctrl_dma_write_desc_imm_en,
    output wire [DMA_LEN_WIDTH-1:0]                 m_axis_ctrl_dma_write_desc_len,
    output wire [DMA_TAG_WIDTH-1:0]                 m_axis_ctrl_dma_write_desc_tag,
    output wire                                     m_axis_ctrl_dma_write_desc_valid,
    input  wire                                     m_axis_ctrl_dma_write_desc_ready,
    input  wire [DMA_TAG_WIDTH-1:0]                 s_axis_ctrl_dma_write_desc_status_tag,
    input  wire [3:0]                               s_axis_ctrl_dma_write_desc_status_error,
    input  wire                                     s_axis_ctrl_dma_write_desc_status_valid,
    input  wire [RAM_SEG_COUNT*RAM_SEL_WIDTH-1:0]           ctrl_dma_ram_rd_cmd_sel,
    input  wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0]      ctrl_dma_ram_rd_cmd_addr,
    input  wire [RAM_SEG_COUNT-1:0]                         ctrl_dma_ram_rd_cmd_valid,
    output wire [RAM_SEG_COUNT-1:0]                         ctrl_dma_ram_rd_cmd_ready,
    output wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0]      ctrl_dma_ram_rd_resp_data,
    output wire [RAM_SEG_COUNT-1:0]                         ctrl_dma_ram_rd_resp_valid,
    input  wire [RAM_SEG_COUNT-1:0]                         ctrl_dma_ram_rd_resp_ready,
    input wire                                          ptp_clk,
    input wire                                          ptp_rst,
    input wire                                          ptp_sample_clk,
    input wire                                          ptp_td_sd,
    input wire                                          ptp_pps,
    input wire                                          ptp_pps_str,
    input wire                                          ptp_sync_locked,
    input wire [63:0]                                   ptp_sync_ts_rel,
    input wire                                          ptp_sync_ts_rel_step,
    input wire [95:0]                                   ptp_sync_ts_tod,
    input wire                                          ptp_sync_ts_tod_step,
    input wire                                          ptp_sync_pps,
    input wire                                          ptp_sync_pps_str,
    input wire [PTP_PEROUT_COUNT-1:0]                   ptp_perout_locked,
    input wire [PTP_PEROUT_COUNT-1:0]                   ptp_perout_error,
    input wire [PTP_PEROUT_COUNT-1:0]                   ptp_perout_pulse,
    input  wire [IF_COUNT*AXIS_IF_DATA_WIDTH-1:0]           s_axis_if_tx_tdata,
    input  wire [IF_COUNT*AXIS_IF_KEEP_WIDTH-1:0]           s_axis_if_tx_tkeep,
    input  wire [IF_COUNT-1:0]                              s_axis_if_tx_tvalid,
    output wire [IF_COUNT-1:0]                              s_axis_if_tx_tready,
    input  wire [IF_COUNT-1:0]                              s_axis_if_tx_tlast,
    input  wire [IF_COUNT*AXIS_IF_TX_ID_WIDTH-1:0]          s_axis_if_tx_tid,
    input  wire [IF_COUNT*AXIS_IF_TX_DEST_WIDTH-1:0]        s_axis_if_tx_tdest,
    input  wire [IF_COUNT*AXIS_IF_TX_USER_WIDTH-1:0]        s_axis_if_tx_tuser,
    output wire [IF_COUNT*AXIS_IF_DATA_WIDTH-1:0]           m_axis_if_tx_tdata,
    output wire [IF_COUNT*AXIS_IF_KEEP_WIDTH-1:0]           m_axis_if_tx_tkeep,
    output wire [IF_COUNT-1:0]                              m_axis_if_tx_tvalid,
    input  wire [IF_COUNT-1:0]                              m_axis_if_tx_tready,
    output wire [IF_COUNT-1:0]                              m_axis_if_tx_tlast,
    output wire [IF_COUNT*AXIS_IF_TX_ID_WIDTH-1:0]          m_axis_if_tx_tid,
    output wire [IF_COUNT*AXIS_IF_TX_DEST_WIDTH-1:0]        m_axis_if_tx_tdest,
    output wire [IF_COUNT*AXIS_IF_TX_USER_WIDTH-1:0]        m_axis_if_tx_tuser,
    input  wire [IF_COUNT*PTP_TS_WIDTH-1:0]                 s_axis_if_tx_cpl_ts,
    input  wire [IF_COUNT*TX_TAG_WIDTH-1:0]                 s_axis_if_tx_cpl_tag,
    input  wire [IF_COUNT-1:0]                              s_axis_if_tx_cpl_valid,
    output wire [IF_COUNT-1:0]                              s_axis_if_tx_cpl_ready,
    output wire [IF_COUNT*PTP_TS_WIDTH-1:0]                 m_axis_if_tx_cpl_ts,
    output wire [IF_COUNT*TX_TAG_WIDTH-1:0]                 m_axis_if_tx_cpl_tag,
    output wire [IF_COUNT-1:0]                              m_axis_if_tx_cpl_valid,
    input  wire [IF_COUNT-1:0]                              m_axis_if_tx_cpl_ready,
    input  wire [IF_COUNT*AXIS_IF_DATA_WIDTH-1:0]           s_axis_if_rx_tdata,
    input  wire [IF_COUNT*AXIS_IF_KEEP_WIDTH-1:0]           s_axis_if_rx_tkeep,
    input  wire [IF_COUNT-1:0]                              s_axis_if_rx_tvalid,
    output wire [IF_COUNT-1:0]                              s_axis_if_rx_tready,
    input  wire [IF_COUNT-1:0]                              s_axis_if_rx_tlast,
    input  wire [IF_COUNT*AXIS_IF_RX_ID_WIDTH-1:0]          s_axis_if_rx_tid,
    input  wire [IF_COUNT*AXIS_IF_RX_DEST_WIDTH-1:0]        s_axis_if_rx_tdest,
    input  wire [IF_COUNT*AXIS_IF_RX_USER_WIDTH-1:0]        s_axis_if_rx_tuser,
    output wire [IF_COUNT*AXIS_IF_DATA_WIDTH-1:0]           m_axis_if_rx_tdata,
    output wire [IF_COUNT*AXIS_IF_KEEP_WIDTH-1:0]           m_axis_if_rx_tkeep,
    output wire [IF_COUNT-1:0]                              m_axis_if_rx_tvalid,
    input  wire [IF_COUNT-1:0]                              m_axis_if_rx_tready,
    output wire [IF_COUNT-1:0]                              m_axis_if_rx_tlast,
    output wire [IF_COUNT*AXIS_IF_RX_ID_WIDTH-1:0]          m_axis_if_rx_tid,
    output wire [IF_COUNT*AXIS_IF_RX_DEST_WIDTH-1:0]        m_axis_if_rx_tdest,
    output wire [IF_COUNT*AXIS_IF_RX_USER_WIDTH-1:0]        m_axis_if_rx_tuser
);


`include "scar_packet.vh"

// ---------------------------------------------------------------- sizes
localparam integer REQ_SLOTS     = 32;              // pending requests on chip (Synsus's 32)
localparam integer REQ_PTR_W     = 5;
localparam integer PROP_INFLIGHT = 16;              // Synsus's reader, as in Synsus
localparam integer NCNT          = 16;
// the replication units built (scarHW pipelined, Fig. 2b); ENGINES chooses how
// many are used. 8 would fill a 100G port with 1 KiB values at N = 3 (each unit's
// round 2 sends two ~3.1 KB frames every two rounds), but 8 units of 512-bit
// datapaths did not fit the AU200's SLR next to Corundum: routing congestion
// level 5-6, WNS -1.1 ns, Corundum's own AXI-lite paths failing too (2026-10-10);
// with the slices and receive FIFOs below 6 units routed at -0.302 ns and 8 at -0.339
// (2026-10-11). 4 is what the chip carries here; the paper's 31 units on a U50 are not reachable
localparam integer UNITS         = 4;
localparam [DMA_TAG_WIDTH-1:0] TAG_PROP = 0;        // data DMA reads: TAG_PROP | request slot
localparam [DMA_TAG_WIDTH-1:0] TAG_REC  = 0;        // data DMA writes: decision records
localparam [DMA_TAG_WIDTH-1:0] TAG_CPL  = 1;        // control DMA writes: completion descriptors
localparam [15:0] P_TX_TAG = 16'h4000;              // synsus_tx_mux tells our completions by it

initial begin
    if (AXIS_IF_DATA_WIDTH != 512 || RAM_SEG_COUNT != 2 || RAM_SEG_DATA_WIDTH != 512) begin
        $error("scar_dataplane: built for the AU200's 512-bit interfaces and 2 x 512-bit DMA RAM");
        $finish;
    end
end

// ---------------------------------------------------------------- the clock (one register stage, as in synsus_dataplane)
reg [95:0] ptp_tod_q = 96'd0;
reg [47:0] ptp_rel_q = 48'd0;
always @(posedge clk) begin
    ptp_tod_q <= ptp_sync_ts_tod;
    ptp_rel_q <= ptp_sync_ts_rel[63:16];
end
wire [47:0] tod48 = {ptp_tod_q[63:48], ptp_tod_q[47:16]};    // {sec[15:0], ns}

// ---------------------------------------------------------------- registers
wire        cfg_enable, cfg_join, cfg_prop_flush, cfg_prop_clear;
wire [7:0]  cfg_node, cfg_count;
wire [15:0] cfg_value_bytes;
wire [31:0] cfg_round_ns, cfg_adj_ns, cfg_boot_ns, cfg_prop_producer, cfg_rec_consumer, cfg_cpl_consumer;
wire [47:0] cfg_src_mac;
wire [63:0] cfg_prop_base, cfg_rec_base, cfg_cpl_base;
wire [4:0]  cfg_prop_depth, cfg_rec_depth, cfg_cpl_depth;
wire [10:0] cfg_stage_slots;
wire [7:0]  cfg_engines;
wire [8*48-1:0] cfg_peer_mac;

// a run's sizes: a value is vbeats x 64 bytes; a record is its header and N value slots, in an even number of beats
wire [15:0] vb_m1     = cfg_value_bytes - 16'd1;
wire [4:0]  vbeats    = {1'b0, vb_m1[9:6]} + 5'd1;
reg  [7:0]  rec_beats = 8'd4;
always @(posedge clk) rec_beats <= ((8'd1 + cfg_count * {3'd0, vbeats}) + 8'd1) & 8'hFE;

// enabling empties every buffer
reg  en_q = 1'b0;
always @(posedge clk) en_q <= rst ? 1'b0 : cfg_enable;
wire clear = cfg_enable && !en_q;

wire        e_started, e_running, e_halted;
wire [7:0]  e_reason, e_round, e_values, e_locked, e_suspect;
wire [63:0] e_inst;
wire        prop_idle, prop_error, prop_pending;
wire [3:0]  prop_error_code;
wire [31:0] prop_consumer, prop_reads, prop_fetch, prop_inflight, prop_read_errors;
wire [31:0] rec_written, rec_errors, tx_frames;
wire        rec_idle;
wire [31:0] c_decided, c_late, c_rounds, c_catchups, c_merged, c_discarded, c_proposed, c_heartbeats, c_starts;

scar_csr #(
    .APP_ID(APP_ID),
    .REG_ADDR_WIDTH(REG_ADDR_WIDTH),
    .REG_DATA_WIDTH(REG_DATA_WIDTH),
    .REG_STRB_WIDTH(REG_STRB_WIDTH),
    .NCNT(NCNT),
    .UNITS(UNITS)
) csr_inst (
    .clk(clk),
    .rst(rst),
    .reg_wr_addr(reg_wr_addr),
    .reg_wr_data(reg_wr_data),
    .reg_wr_strb(reg_wr_strb),
    .reg_wr_en(reg_wr_en),
    .reg_wr_wait(reg_wr_wait),
    .reg_wr_ack(reg_wr_ack),
    .reg_rd_addr(reg_rd_addr),
    .reg_rd_en(reg_rd_en),
    .reg_rd_data(reg_rd_data),
    .reg_rd_wait(reg_rd_wait),
    .reg_rd_ack(reg_rd_ack),
    .o_enable(cfg_enable),
    .o_join(cfg_join),
    .o_prop_flush(cfg_prop_flush),
    .o_prop_clear(cfg_prop_clear),
    .o_node_id(cfg_node),
    .o_node_count(cfg_count),
    .o_value_bytes(cfg_value_bytes),
    .o_round_ns(cfg_round_ns),
    .o_adj_ns(cfg_adj_ns),
    .o_boot_ns(cfg_boot_ns),
    .o_stage_slots(cfg_stage_slots),
    .o_engines(cfg_engines),
    .o_prop_base(cfg_prop_base),
    .o_prop_depth_log2(cfg_prop_depth),
    .o_prop_producer(cfg_prop_producer),
    .o_rec_base(cfg_rec_base),
    .o_rec_depth_log2(cfg_rec_depth),
    .o_rec_consumer(cfg_rec_consumer),
    .o_cpl_base(cfg_cpl_base),
    .o_cpl_depth_log2(cfg_cpl_depth),
    .o_cpl_consumer(cfg_cpl_consumer),
    .o_src_mac(cfg_src_mac),
    .o_peer_mac(cfg_peer_mac),
    .i_started(e_started),
    .i_running(e_running),
    .i_halted(e_halted),
    .i_reason(e_reason),
    .i_prop_error(prop_error),
    .i_prop_pending(prop_pending),
    .i_idle(rec_idle),
    .i_inst(e_inst),
    .i_engine({e_suspect, e_locked, e_values, e_round}),
    .i_prop_consumer(prop_consumer),
    .i_prop_reads(prop_reads),
    .i_rec_producer(rec_written),
    .i_counters({prop_read_errors, rec_errors, tx_frames, c_starts, c_heartbeats, c_proposed, c_discarded,
                 c_merged, c_catchups, c_rounds, c_late, c_decided, prop_reads, rec_written, 32'd0, c_dispatched})
);

// ================================================================ the proposal buffer: requests in
wire                 resv_ready, resv, done, settled, rewind, flush, hold, req_commit;
wire [REQ_PTR_W-1:0] resv_slot, done_slot;
wire [RAM_ADDR_WIDTH-1:0] resv_addr;
wire [REQ_PTR_W:0]   req_retained;

scar_proposal_dma_reader #(
    .DMA_ADDR_WIDTH(DMA_ADDR_WIDTH),
    .DMA_LEN_WIDTH(DMA_LEN_WIDTH),
    .DMA_TAG_WIDTH(DMA_TAG_WIDTH),
    .RAM_SEL_WIDTH(RAM_SEL_WIDTH),
    .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
    .RAM_SEL_PROP(0),
    .DMA_TAG_PROP(TAG_PROP),
    .PROPOSAL_SLOT_BYTES(2048),
    .PROPOSAL_SLOT_COUNT(REQ_SLOTS),
    .MAX_INFLIGHT(PROP_INFLIGHT)
) proposal_dma_reader_inst (
    .clk(clk),
    .rst(rst),
    .i_enable(cfg_enable && !e_halted),
    .i_flush(cfg_prop_flush),
    .i_clear_error(cfg_prop_clear),
    .i_ring_base(cfg_prop_base),
    .i_depth_log2(cfg_prop_depth),
    .i_producer(cfg_prop_producer),
    .i_read_len(cfg_value_bytes + 16'd64),
    .i_ptp_tod(tod48),
    .o_idle(prop_idle),
    .o_error(prop_error),
    .o_pending(prop_pending),
    .o_error_code(prop_error_code),
    .o_fetch(prop_fetch),
    .o_inflight(prop_inflight),
    .o_reads(prop_reads),
    .o_read_errors(prop_read_errors),
    .m_axis_dma_read_desc_dma_addr(m_axis_data_dma_read_desc_dma_addr),
    .m_axis_dma_read_desc_ram_sel(m_axis_data_dma_read_desc_ram_sel),
    .m_axis_dma_read_desc_ram_addr(m_axis_data_dma_read_desc_ram_addr),
    .m_axis_dma_read_desc_len(m_axis_data_dma_read_desc_len),
    .m_axis_dma_read_desc_tag(m_axis_data_dma_read_desc_tag),
    .m_axis_dma_read_desc_valid(m_axis_data_dma_read_desc_valid),
    .m_axis_dma_read_desc_ready(m_axis_data_dma_read_desc_ready),
    .s_axis_dma_read_desc_status_tag(s_axis_data_dma_read_desc_status_tag),
    .s_axis_dma_read_desc_status_error(s_axis_data_dma_read_desc_status_error),
    .s_axis_dma_read_desc_status_valid(s_axis_data_dma_read_desc_status_valid),
    .i_resv_ready(resv_ready),
    .i_resv_slot(resv_slot),
    .i_resv_addr(resv_addr),
    .o_resv(resv),
    .o_resv_db_ts(),
    .o_resv_issue_ts(),
    .o_done(done),
    .o_done_slot(done_slot),
    .i_commit(req_commit),
    .i_settled(settled),
    .o_rewind(rewind),
    .o_flush(flush),
    .o_hold(hold),
    .o_consumer(prop_consumer)
);

wire [511:0]         rq_data;
wire                 rq_valid, rq_ready, rq_last, rq_start, rq_release;
wire [REQ_PTR_W-1:0] rq_slot, req_head;

scar_req_buffer #(
    .DMA_LEN_WIDTH(DMA_LEN_WIDTH),
    .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
    .RAM_SEG_COUNT(RAM_SEG_COUNT),
    .RAM_SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH),
    .RAM_SEG_BE_WIDTH(RAM_SEG_BE_WIDTH),
    .RAM_SEG_ADDR_WIDTH(RAM_SEG_ADDR_WIDTH),
    .RAM_PIPELINE(RAM_PIPELINE),
    .PROPOSAL_SLOT_BYTES(2048),
    .PROPOSAL_SLOT_COUNT(REQ_SLOTS),
    .SLOT_PTR_WIDTH(REQ_PTR_W)
) req_buffer_inst (
    .clk(clk),
    .rst(rst),
    .o_resv_ready(resv_ready),
    .o_resv_slot(resv_slot),
    .o_resv_addr(resv_addr),
    .i_resv(resv),
    .i_done(done),
    .i_done_slot(done_slot),
    .o_commit(req_commit),
    .o_settled(settled),
    .i_rewind(rewind),
    .i_flush(flush),
    .i_hold(hold),
    .i_clear(clear),
    .i_release(rq_release),
    .o_retained(req_retained),
    .o_head_slot(req_head),
    .dma_ram_wr_cmd_be(data_dma_ram_wr_cmd_be),
    .dma_ram_wr_cmd_data(data_dma_ram_wr_cmd_data),
    .dma_ram_wr_cmd_addr(data_dma_ram_wr_cmd_addr),
    .dma_ram_wr_cmd_valid(data_dma_ram_wr_cmd_valid),
    .dma_ram_wr_cmd_ready(data_dma_ram_wr_cmd_ready),
    .dma_ram_wr_done(data_dma_ram_wr_done),
    .i_rd_start(rq_start),
    .i_rd_slot(rq_slot),
    .i_rd_beats({1'b0, vbeats}),
    .o_rd_busy(),
    .o_rd_data(rq_data),
    .o_rd_valid(rq_valid),
    .i_rd_ready(rq_ready),
    .o_rd_last(rq_last)
);

// ================================================================ the replication units (scarHW pipelined, Fig. 2b)
// UNITS green modules are built; ENGINES (G) of them are used, units 0..G-1.
// Unit u: a request FIFO (filled by the dispatcher), the consensus engine
// (round timer, bootstrapper, its value store), the packet broadcaster, a record
// FIFO (emptied by the aggregator). G = 1 is scarHW vanilla.
wire [7:0]   units = cfg_engines;

wire [511:0] srx_tdata;
wire [63:0]  srx_tkeep;
wire         srx_tvalid, srx_tready, srx_tlast;
wire [AXIS_IF_RX_USER_WIDTH-1:0] srx_tuser;
wire [UNITS-1:0] u_rx_tvalid, u_rx_tready;          // the demux's outputs (data: grx_*)
wire [513:0]     grx_data;                          // {bad, last, data} after the first slice
wire             grx_tvalid, grx_tready;
wire [514*UNITS-1:0] urx_data;                      // a unit's slice output
wire [UNITS-1:0] urx_tvalid, urx_tready;

wire [UNITS-1:0] rf_room, rf_avail, rf_rd_start, rf_rd_valid, rf_rd_ready, rf_rd_last, rf_release;
wire [UNITS-1:0] d_wvalid, d_wcommit;
wire [511:0]     d_wdata;
wire [512*UNITS-1:0] rf_rd_data;
wire             boot;
wire [31:0]      c_dispatched;

wire [UNITS-1:0] rec_room_u, rec_wvalid_u, rec_wcommit_u, rec_avail_u, rec_rd_en_u, rec_pop_u;
wire [512*UNITS-1:0] rec_wdata_u, rec_rd_data_u;
wire [8*UNITS-1:0]   rec_len_u;
wire [6:0]       rec_rd_beat;

wire [512*UNITS-1:0] utx_tdata;
wire [UNITS-1:0]     utx_tvalid, utx_tready, utx_tlast;
wire [AXIS_IF_TX_USER_WIDTH-1:0] utx_tuser;

wire [UNITS-1:0] u_started, u_running, u_halted;
wire [8*UNITS-1:0]  u_reason, u_round, u_values, u_locked, u_suspect;
wire [64*UNITS-1:0] u_inst;
wire [32*UNITS-1:0] u_decided, u_late, u_rounds, u_catchups, u_merged, u_discarded, u_proposed, u_heartbeats,
                    u_starts, u_frames;

scar_dispatcher #(
    .K(UNITS),
    .SLOT_PTR_W(REQ_PTR_W)
) dispatcher_inst (
    .clk(clk),
    .rst(rst || clear),
    .i_units(units),
    .i_vbeats(vbeats),
    .i_req_avail(req_retained != 0),
    .i_req_head(req_head),
    .o_rd_start(rq_start),
    .o_rd_slot(rq_slot),
    .i_rd_data(rq_data),
    .i_rd_valid(rq_valid),
    .o_rd_ready(rq_ready),
    .i_rd_last(rq_last),
    .o_release(rq_release),
    .i_room(rf_room),
    .o_wvalid(d_wvalid),
    .o_wdata(d_wdata),
    .o_wcommit(d_wcommit),
    .o_boot(boot),
    .o_cnt_dispatched(c_dispatched)
);

scar_skid #(
    .W(514)
) rx_slice_inst (
    .clk(clk),
    .rst(rst),
    .s_data({srx_tuser[0], srx_tlast, srx_tdata}),
    .s_valid(srx_tvalid),
    .s_ready(srx_tready),
    .m_data(grx_data),
    .m_valid(grx_tvalid),
    .m_ready(grx_tready)
);

scar_group_demux #(
    .K(UNITS)
) group_demux_inst (
    .clk(clk),
    .rst(rst),
    .i_units(units),
    .s_tdata(grx_data[511:0]),
    .s_tvalid(grx_tvalid),
    .s_tready(grx_tready),
    .s_tlast(grx_data[512]),
    .m_tvalid(u_rx_tvalid),
    .m_tready(u_rx_tready)
);

genvar gu;
generate for (gu = 0; gu < UNITS; gu = gu + 1) begin : g_unit
    wire         tx_start, tx_busy, tx_rd_en;
    wire [1:0]   tx_kind;
    wire [63:0]  tx_inst;
    wire [7:0]   tx_round, tx_values, tx_hb, tx_locked, tx_dest;
    wire [6:0]   tx_rd_addr;
    wire [511:0] st_rd_data;
    wire [63:0]  tx_tkeep;
    wire [AXIS_IF_TX_USER_WIDTH-1:0] tx_tuser;
    // the unit's own copy of the clock, a cycle later on every unit and node alike
    // (one register fanned out to eight engines' round timers missed by 0.68 ns)
    reg  [47:0]  rel_u = 48'd0, tod_u = 48'd0;
    always @(posedge clk) begin
        rel_u <= ptp_rel_q;
        tod_u <= tod48;
    end
    wire [511:0] ptx_tdata;
    wire         ptx_tvalid, ptx_tready, ptx_tlast;
    // a unit not used is held in its clear state: it neither starts nor sends
    wire         u_en = cfg_enable && (gu < units);

    // The unit's own receive buffer: 256 beats (16 KiB), more than every frame it may
    // hold back at once (a peer's next-round message waits until the unit's own round
    // changes: up to two frames of 49 beats from each of N-1 peers), so one unit that
    // does not take frames never holds up the others' (the paper's units each have their
    // own parser). It was added for the 4-unit halts of 2026-10-11 and did NOT cure them:
    // those were the groups' round-2 frames queueing at the receiver's port (tb t9).
    axis_fifo #(
        .DEPTH(256),
        .DATA_WIDTH(512),
        .KEEP_ENABLE(0),
        .LAST_ENABLE(1),
        .ID_ENABLE(0),
        .DEST_ENABLE(0),
        .USER_ENABLE(1),
        .USER_WIDTH(1),
        .RAM_PIPELINE(1),
        .OUTPUT_FIFO_ENABLE(1),             // the engine's ready, decoded from its state, must not reach the RAM's read enable (-0.17 ns)
        .FRAME_FIFO(0)
    ) urx_fifo_inst (
        .clk(clk),
        .rst(rst),
        .s_axis_tdata(grx_data[511:0]),
        .s_axis_tkeep(64'd0),
        .s_axis_tvalid(u_rx_tvalid[gu]),
        .s_axis_tready(u_rx_tready[gu]),
        .s_axis_tlast(grx_data[512]),
        .s_axis_tid(8'd0),
        .s_axis_tdest(8'd0),
        .s_axis_tuser(grx_data[513]),
        .m_axis_tdata(urx_data[514*gu +: 512]),
        .m_axis_tkeep(),
        .m_axis_tvalid(urx_tvalid[gu]),
        .m_axis_tready(urx_tready[gu]),
        .m_axis_tlast(urx_data[514*gu + 512]),
        .m_axis_tid(),
        .m_axis_tdest(),
        .m_axis_tuser(urx_data[514*gu + 513]),
        .pause_req(1'b0),
        .pause_ack(),
        .status_depth(),
        .status_depth_commit(),
        .status_overflow(),
        .status_bad_frame(),
        .status_good_frame()
    );

    scar_req_fifo #(
        .DEPTH(4)
    ) req_fifo_inst (
        .clk(clk),
        .rst(rst || clear),
        .o_room(rf_room[gu]),
        .i_wvalid(d_wvalid[gu]),
        .i_wdata(d_wdata),
        .i_wcommit(d_wcommit[gu]),
        .o_avail(rf_avail[gu]),
        .i_rd_start(rf_rd_start[gu]),
        .i_rd_beats({1'b0, vbeats}),
        .o_rd_data(rf_rd_data[512*gu +: 512]),
        .o_rd_valid(rf_rd_valid[gu]),
        .i_rd_ready(rf_rd_ready[gu]),
        .o_rd_last(rf_rd_last[gu]),
        .i_release(rf_release[gu])
    );

    scar_engine #(
        .SLOT_PTR_W(REQ_PTR_W),
        .GROUP(gu)
    ) engine_inst (
        .clk(clk),
        .rst(rst),
        .i_clear(clear),
        .i_enable(u_en),
        .i_join(cfg_join),
        .i_node(cfg_node),
        .i_count(cfg_count),
        .i_round_ns(cfg_round_ns),
        .i_adj_ns(cfg_adj_ns),
        .i_boot_ns(cfg_boot_ns),
        .i_vbeats(vbeats),
        .i_rel(rel_u),
        .i_tod(tod_u),
        .i_req_avail(rf_avail[gu]),
        .i_req_head({REQ_PTR_W{1'b0}}),
        .o_req_rd_start(rf_rd_start[gu]),
        .o_req_rd_slot(),
        .i_req_data(rf_rd_data[512*gu +: 512]),
        .i_req_valid(rf_rd_valid[gu]),
        .o_req_ready(rf_rd_ready[gu]),
        .i_req_last(rf_rd_last[gu]),
        .o_req_release(rf_release[gu]),
        .i_prop_error(prop_error),
        .i_boot(boot),
        .s_rx_tdata(urx_data[514*gu +: 512]),
        .s_rx_tvalid(urx_tvalid[gu]),
        .s_rx_tready(urx_tready[gu]),
        .s_rx_tlast(urx_data[514*gu + 512]),
        .s_rx_tbad(urx_data[514*gu + 513]),
        .o_tx_start(tx_start),
        .o_tx_kind(tx_kind),
        .o_tx_inst(tx_inst),
        .o_tx_round(tx_round),
        .o_tx_values(tx_values),
        .o_tx_hb(tx_hb),
        .o_tx_locked(tx_locked),
        .o_tx_dest(tx_dest),
        .i_tx_busy(tx_busy),
        .i_tx_rd_en(tx_rd_en),
        .i_tx_rd_addr(tx_rd_addr),
        .o_rd_data(st_rd_data),
        .i_rec_room(rec_room_u[gu]),
        .o_rec_wvalid(rec_wvalid_u[gu]),
        .o_rec_wdata(rec_wdata_u[512*gu +: 512]),
        .o_rec_wcommit(rec_wcommit_u[gu]),
        .o_started(u_started[gu]),
        .o_running(u_running[gu]),
        .o_halted(u_halted[gu]),
        .o_reason(u_reason[8*gu +: 8]),
        .o_inst(u_inst[64*gu +: 64]),
        .o_round(u_round[8*gu +: 8]),
        .o_values(u_values[8*gu +: 8]),
        .o_locked(u_locked[8*gu +: 8]),
        .o_suspect(u_suspect[8*gu +: 8]),
        .o_cnt_decided(u_decided[32*gu +: 32]),
        .o_cnt_late_decided(u_late[32*gu +: 32]),
        .o_cnt_rounds(u_rounds[32*gu +: 32]),
        .o_cnt_catchups(u_catchups[32*gu +: 32]),
        .o_cnt_merged(u_merged[32*gu +: 32]),
        .o_cnt_discarded(u_discarded[32*gu +: 32]),
        .o_cnt_proposed(u_proposed[32*gu +: 32]),
        .o_cnt_heartbeats(u_heartbeats[32*gu +: 32]),
        .o_cnt_starts(u_starts[32*gu +: 32])
    );

    scar_tx #(
        .USER_WIDTH(AXIS_IF_TX_USER_WIDTH),
        .TX_TAG(P_TX_TAG),
        .GROUP(gu)
    ) bcast_inst (
        .clk(clk),
        .rst(rst || clear),
        .i_node(cfg_node),
        .i_src_mac(cfg_src_mac),
        .i_peer_mac(cfg_peer_mac),
        .i_vbeats(vbeats),
        .i_start(tx_start),
        .i_kind(tx_kind),
        .i_inst(tx_inst),
        .i_round(tx_round),
        .i_values(tx_values),
        .i_hb(tx_hb),
        .i_locked(tx_locked),
        .i_dest(tx_dest),
        .o_busy(tx_busy),
        .o_rd_en(tx_rd_en),
        .o_rd_addr(tx_rd_addr),
        .i_rd_data(st_rd_data),
        .m_axis_tdata(ptx_tdata),
        .m_axis_tkeep(tx_tkeep),
        .m_axis_tvalid(ptx_tvalid),
        .m_axis_tready(ptx_tready),
        .m_axis_tlast(ptx_tlast),
        .m_axis_tuser(tx_tuser),
        .o_cnt_frames(u_frames[32*gu +: 32])
    );

    // a register slice between the unit and the arbiter (timing: the unit's FIFO
    // read through the arbiter's mux into Corundum's tx FIFO missed by 1.06 ns)
    scar_skid #(
        .W(513)
    ) utx_slice_inst (
        .clk(clk),
        .rst(rst),
        .s_data({ptx_tlast, ptx_tdata}),
        .s_valid(ptx_tvalid),
        .s_ready(ptx_tready),
        .m_data({utx_tlast[gu], utx_tdata[512*gu +: 512]}),
        .m_valid(utx_tvalid[gu]),
        .m_ready(utx_tready[gu])
    );
    if (gu == 0) begin : g_user
        assign utx_tuser = tx_tuser;
    end

    scar_rec_fifo #(
        .DEPTH(8)
    ) rec_fifo_inst (
        .clk(clk),
        .rst(rst || clear),
        .o_room(rec_room_u[gu]),
        .i_wvalid(rec_wvalid_u[gu]),
        .i_wdata(rec_wdata_u[512*gu +: 512]),
        .i_wcommit(rec_wcommit_u[gu]),
        .o_avail(rec_avail_u[gu]),
        .o_len(rec_len_u[8*gu +: 8]),
        .i_rd_en(rec_rd_en_u[gu]),
        .i_rd_beat(rec_rd_beat),
        .o_rd_data(rec_rd_data_u[512*gu +: 512]),
        .i_pop(rec_pop_u[gu])
    );
end endgenerate

wire [511:0] stx_tdata;
wire [63:0]  stx_tkeep;
wire         stx_tvalid, stx_tready, stx_tlast;
wire [AXIS_IF_TX_USER_WIDTH-1:0] stx_tuser;
wire [511:0] atx_tdata;
wire         atx_tvalid, atx_tready, atx_tlast;

scar_tx_arb #(
    .K(UNITS),
    .USER_WIDTH(AXIS_IF_TX_USER_WIDTH)
) tx_arb_inst (
    .clk(clk),
    .rst(rst),
    .s_tdata(utx_tdata),
    .s_tvalid(utx_tvalid),
    .s_tready(utx_tready),
    .s_tlast(utx_tlast),
    .s_tuser(utx_tuser),
    .m_tdata(atx_tdata),
    .m_tkeep(),
    .m_tvalid(atx_tvalid),
    .m_tready(atx_tready),
    .m_tlast(atx_tlast),
    .m_tuser()
);

// and one after it, towards the tx mux (every beat is whole; the user field is constant)
scar_skid #(
    .W(513)
) tx_slice_inst (
    .clk(clk),
    .rst(rst),
    .s_data({atx_tlast, atx_tdata}),
    .s_valid(atx_tvalid),
    .s_ready(atx_tready),
    .m_data({stx_tlast, stx_tdata}),
    .m_valid(stx_tvalid),
    .m_ready(stx_tready)
);
assign stx_tkeep = {64{1'b1}};
assign stx_tuser = utx_tuser;

wire         rec_room, rec_wvalid, rec_wcommit;
wire [511:0] rec_wdata;

scar_aggregator #(
    .K(UNITS)
) aggregator_inst (
    .clk(clk),
    .rst(rst || clear),
    .i_units(units),
    .i_avail(rec_avail_u),
    .i_len(rec_len_u),
    .o_rd_en(rec_rd_en_u),
    .o_rd_beat(rec_rd_beat),
    .i_rd_data(rec_rd_data_u),
    .o_pop(rec_pop_u),
    .i_room(rec_room),
    .o_wvalid(rec_wvalid),
    .o_wdata(rec_wdata),
    .o_wcommit(rec_wcommit)
);

// status: any unit halted is the NIC halted (its group stops; the aggregator
// then waits for it); the first halted unit's reason; unit 0's live state
function [7:0] first_reason(input [UNITS-1:0] h, input [8*UNITS-1:0] r);
    integer k;
    begin
        first_reason = 8'd0;
        for (k = UNITS - 1; k >= 0; k = k - 1)
            if (h[k]) first_reason = r[8*k +: 8];
    end
endfunction
function [31:0] sum32(input [32*UNITS-1:0] v);
    integer k;
    begin
        sum32 = 32'd0;
        for (k = 0; k < UNITS; k = k + 1) sum32 = sum32 + v[32*k +: 32];
    end
endfunction
assign e_started = |u_started;
assign e_running = |u_running;
assign e_halted  = |u_halted;
assign e_reason  = first_reason(u_halted, u_reason);
assign e_inst    = u_inst[63:0];
assign e_round   = u_round[7:0];
assign e_values  = u_values[7:0];
assign e_locked  = u_locked[7:0];
assign e_suspect = u_suspect[7:0];
reg [31:0] s_decided = 0, s_late = 0, s_rounds = 0, s_catchups = 0, s_merged = 0, s_discarded = 0,
           s_proposed = 0, s_heartbeats = 0, s_starts = 0, s_frames = 0;
always @(posedge clk) begin          // registered: counters only
    s_decided <= sum32(u_decided);   s_late <= sum32(u_late);         s_rounds <= sum32(u_rounds);
    s_catchups <= sum32(u_catchups); s_merged <= sum32(u_merged);     s_discarded <= sum32(u_discarded);
    s_proposed <= sum32(u_proposed); s_heartbeats <= sum32(u_heartbeats); s_starts <= sum32(u_starts);
    s_frames <= sum32(u_frames);
end
assign c_decided = s_decided; assign c_late = s_late; assign c_rounds = s_rounds; assign c_catchups = s_catchups;
assign c_merged = s_merged; assign c_discarded = s_discarded; assign c_proposed = s_proposed;
assign c_heartbeats = s_heartbeats; assign c_starts = s_starts; assign tx_frames = s_frames;

// ================================================================ the decision buffer: records out
scar_s2mm #(
    .DMA_ADDR_WIDTH(DMA_ADDR_WIDTH),
    .DMA_LEN_WIDTH(DMA_LEN_WIDTH),
    .DMA_TAG_WIDTH(DMA_TAG_WIDTH),
    .RAM_SEL_WIDTH(RAM_SEL_WIDTH),
    .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
    .RAM_SEG_COUNT(RAM_SEG_COUNT),
    .RAM_SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH),
    .RAM_SEG_BE_WIDTH(RAM_SEG_BE_WIDTH),
    .RAM_SEG_ADDR_WIDTH(RAM_SEG_ADDR_WIDTH),
    .RAM_PIPELINE(RAM_PIPELINE),
    .TAG_DATA(TAG_REC),
    .TAG_CPL(TAG_CPL)
) s2mm_inst (
    .clk(clk),
    .rst(rst),
    .i_clear(clear),
    .i_rec_beats(rec_beats),
    .i_stage_slots(cfg_stage_slots),
    .i_rec_base(cfg_rec_base),
    .i_rec_depth_log2(cfg_rec_depth),
    .i_rec_consumer(cfg_rec_consumer),
    .i_cpl_base(cfg_cpl_base),
    .i_cpl_depth_log2(cfg_cpl_depth),
    .i_cpl_consumer(cfg_cpl_consumer),
    .i_node_id(cfg_node),
    .i_ptp_tod(tod48),
    .o_room(rec_room),
    .i_wvalid(rec_wvalid),
    .i_wdata(rec_wdata),
    .i_wcommit(rec_wcommit),
    .o_written(rec_written),
    .o_idle(rec_idle),
    .m_axis_data_desc_dma_addr(m_axis_data_dma_write_desc_dma_addr),
    .m_axis_data_desc_ram_sel(m_axis_data_dma_write_desc_ram_sel),
    .m_axis_data_desc_ram_addr(m_axis_data_dma_write_desc_ram_addr),
    .m_axis_data_desc_len(m_axis_data_dma_write_desc_len),
    .m_axis_data_desc_tag(m_axis_data_dma_write_desc_tag),
    .m_axis_data_desc_valid(m_axis_data_dma_write_desc_valid),
    .m_axis_data_desc_ready(m_axis_data_dma_write_desc_ready),
    .s_axis_data_status_tag(s_axis_data_dma_write_desc_status_tag),
    .s_axis_data_status_error(s_axis_data_dma_write_desc_status_error),
    .s_axis_data_status_valid(s_axis_data_dma_write_desc_status_valid),
    .data_ram_rd_cmd_addr(data_dma_ram_rd_cmd_addr),
    .data_ram_rd_cmd_valid(data_dma_ram_rd_cmd_valid),
    .data_ram_rd_cmd_ready(data_dma_ram_rd_cmd_ready),
    .data_ram_rd_resp_data(data_dma_ram_rd_resp_data),
    .data_ram_rd_resp_valid(data_dma_ram_rd_resp_valid),
    .data_ram_rd_resp_ready(data_dma_ram_rd_resp_ready),
    .m_axis_ctrl_desc_dma_addr(m_axis_ctrl_dma_write_desc_dma_addr),
    .m_axis_ctrl_desc_ram_sel(m_axis_ctrl_dma_write_desc_ram_sel),
    .m_axis_ctrl_desc_ram_addr(m_axis_ctrl_dma_write_desc_ram_addr),
    .m_axis_ctrl_desc_len(m_axis_ctrl_dma_write_desc_len),
    .m_axis_ctrl_desc_tag(m_axis_ctrl_dma_write_desc_tag),
    .m_axis_ctrl_desc_valid(m_axis_ctrl_dma_write_desc_valid),
    .m_axis_ctrl_desc_ready(m_axis_ctrl_dma_write_desc_ready),
    .s_axis_ctrl_status_tag(s_axis_ctrl_dma_write_desc_status_tag),
    .s_axis_ctrl_status_error(s_axis_ctrl_dma_write_desc_status_error),
    .s_axis_ctrl_status_valid(s_axis_ctrl_dma_write_desc_status_valid),
    .ctrl_ram_rd_cmd_addr(ctrl_dma_ram_rd_cmd_addr),
    .ctrl_ram_rd_cmd_valid(ctrl_dma_ram_rd_cmd_valid),
    .ctrl_ram_rd_cmd_ready(ctrl_dma_ram_rd_cmd_ready),
    .ctrl_ram_rd_resp_data(ctrl_dma_ram_rd_resp_data),
    .ctrl_ram_rd_resp_valid(ctrl_dma_ram_rd_resp_valid),
    .ctrl_ram_rd_resp_ready(ctrl_dma_ram_rd_resp_ready),
    .o_cnt_errors(rec_errors)
);
assign m_axis_data_dma_write_desc_imm    = {DMA_IMM_WIDTH{1'b0}};
assign m_axis_data_dma_write_desc_imm_en = 1'b0;
assign m_axis_ctrl_dma_write_desc_imm    = {DMA_IMM_WIDTH{1'b0}};
assign m_axis_ctrl_dma_write_desc_imm_en = 1'b0;

// ================================================================ the interfaces
// Interface SCAR_IF_INDEX: synsus_tx_mux merges our frames into the host's
// transmit stream (and keeps their completions from the driver), and
// scar_rx_demux (the parser's front) takes scarHW's UDP frames out of
// the receive stream. Every other interface passes through untouched.
genvar n;
generate for (n = 0; n < IF_COUNT; n = n + 1) begin : g_if
    if (n == SCAR_IF_INDEX) begin : g_scar
        synsus_tx_mux #(
            .AXIS_DATA_WIDTH(AXIS_IF_DATA_WIDTH),
            .AXIS_KEEP_WIDTH(AXIS_IF_KEEP_WIDTH),
            .AXIS_ID_WIDTH(AXIS_IF_TX_ID_WIDTH),
            .AXIS_DEST_WIDTH(AXIS_IF_TX_DEST_WIDTH),
            .TX_TAG_WIDTH(TX_TAG_WIDTH),
            .AXIS_USER_WIDTH(AXIS_IF_TX_USER_WIDTH),
            .PTP_TS_WIDTH(PTP_TS_WIDTH),
            .P_SYNSUS_TAG(P_TX_TAG)
        ) tx_mux_inst (
            .clk(clk),
            .rst(rst),
            .s_axis_synsus_tdata(stx_tdata),
            .s_axis_synsus_tkeep(stx_tkeep),
            .s_axis_synsus_tvalid(stx_tvalid),
            .s_axis_synsus_tready(stx_tready),
            .s_axis_synsus_tlast(stx_tlast),
            .s_axis_synsus_tuser(stx_tuser),
            .s_axis_synsus_tid({AXIS_IF_TX_ID_WIDTH{1'b0}}),
            .s_axis_synsus_tdest({AXIS_IF_TX_DEST_WIDTH{1'b0}}),
            .s_axis_dma_tdata(s_axis_if_tx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH]),
            .s_axis_dma_tkeep(s_axis_if_tx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH]),
            .s_axis_dma_tvalid(s_axis_if_tx_tvalid[n]),
            .s_axis_dma_tready(s_axis_if_tx_tready[n]),
            .s_axis_dma_tlast(s_axis_if_tx_tlast[n]),
            .s_axis_dma_tuser(s_axis_if_tx_tuser[n*AXIS_IF_TX_USER_WIDTH +: AXIS_IF_TX_USER_WIDTH]),
            .s_axis_dma_tid(s_axis_if_tx_tid[n*AXIS_IF_TX_ID_WIDTH +: AXIS_IF_TX_ID_WIDTH]),
            .s_axis_dma_tdest(s_axis_if_tx_tdest[n*AXIS_IF_TX_DEST_WIDTH +: AXIS_IF_TX_DEST_WIDTH]),
            .m_axis_tx_tdata(m_axis_if_tx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH]),
            .m_axis_tx_tkeep(m_axis_if_tx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH]),
            .m_axis_tx_tvalid(m_axis_if_tx_tvalid[n]),
            .m_axis_tx_tready(m_axis_if_tx_tready[n]),
            .m_axis_tx_tlast(m_axis_if_tx_tlast[n]),
            .m_axis_tx_tuser(m_axis_if_tx_tuser[n*AXIS_IF_TX_USER_WIDTH +: AXIS_IF_TX_USER_WIDTH]),
            .m_axis_tx_tid(m_axis_if_tx_tid[n*AXIS_IF_TX_ID_WIDTH +: AXIS_IF_TX_ID_WIDTH]),
            .m_axis_tx_tdest(m_axis_if_tx_tdest[n*AXIS_IF_TX_DEST_WIDTH +: AXIS_IF_TX_DEST_WIDTH]),
            .s_axis_tx_cpl_ts(s_axis_if_tx_cpl_ts[n*PTP_TS_WIDTH +: PTP_TS_WIDTH]),
            .s_axis_tx_cpl_tag(s_axis_if_tx_cpl_tag[n*TX_TAG_WIDTH +: TX_TAG_WIDTH]),
            .s_axis_tx_cpl_valid(s_axis_if_tx_cpl_valid[n]),
            .s_axis_tx_cpl_ready(s_axis_if_tx_cpl_ready[n]),
            .m_axis_tx_cpl_ts(m_axis_if_tx_cpl_ts[n*PTP_TS_WIDTH +: PTP_TS_WIDTH]),
            .m_axis_tx_cpl_tag(m_axis_if_tx_cpl_tag[n*TX_TAG_WIDTH +: TX_TAG_WIDTH]),
            .m_axis_tx_cpl_valid(m_axis_if_tx_cpl_valid[n]),
            .m_axis_tx_cpl_ready(m_axis_if_tx_cpl_ready[n]),
            .o_synsus_cpl_ts(),
            .o_synsus_cpl_pulse(),
            .o_synsus_cpl_count(),
            .o_synsus_cpl_overrun(),
            .i_synsus_cpl_ack(1'b0),
            .o_synsus_frame_count(),
            .o_dma_frame_count()
        );

        scar_rx_demux #(
            .AXIS_DATA_WIDTH(AXIS_IF_DATA_WIDTH),
            .AXIS_KEEP_WIDTH(AXIS_IF_KEEP_WIDTH),
            .AXIS_USER_WIDTH(AXIS_IF_RX_USER_WIDTH),
            .AXIS_ID_WIDTH(AXIS_IF_RX_ID_WIDTH),
            .AXIS_DEST_WIDTH(AXIS_IF_RX_DEST_WIDTH)
        ) rx_demux_inst (
            .clk(clk),
            .rst(rst),
            .i_enable(cfg_enable),
            .s_axis_tdata(s_axis_if_rx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH]),
            .s_axis_tkeep(s_axis_if_rx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH]),
            .s_axis_tvalid(s_axis_if_rx_tvalid[n]),
            .s_axis_tready(s_axis_if_rx_tready[n]),
            .s_axis_tlast(s_axis_if_rx_tlast[n]),
            .s_axis_tid(s_axis_if_rx_tid[n*AXIS_IF_RX_ID_WIDTH +: AXIS_IF_RX_ID_WIDTH]),
            .s_axis_tdest(s_axis_if_rx_tdest[n*AXIS_IF_RX_DEST_WIDTH +: AXIS_IF_RX_DEST_WIDTH]),
            .s_axis_tuser(s_axis_if_rx_tuser[n*AXIS_IF_RX_USER_WIDTH +: AXIS_IF_RX_USER_WIDTH]),
            .m_axis_scar_tdata(srx_tdata),
            .m_axis_scar_tkeep(srx_tkeep),
            .m_axis_scar_tvalid(srx_tvalid),
            .m_axis_scar_tready(srx_tready),
            .m_axis_scar_tlast(srx_tlast),
            .m_axis_scar_tuser(srx_tuser),
            .m_axis_dma_tdata(m_axis_if_rx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH]),
            .m_axis_dma_tkeep(m_axis_if_rx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH]),
            .m_axis_dma_tvalid(m_axis_if_rx_tvalid[n]),
            .m_axis_dma_tready(m_axis_if_rx_tready[n]),
            .m_axis_dma_tlast(m_axis_if_rx_tlast[n]),
            .m_axis_dma_tid(m_axis_if_rx_tid[n*AXIS_IF_RX_ID_WIDTH +: AXIS_IF_RX_ID_WIDTH]),
            .m_axis_dma_tdest(m_axis_if_rx_tdest[n*AXIS_IF_RX_DEST_WIDTH +: AXIS_IF_RX_DEST_WIDTH]),
            .m_axis_dma_tuser(m_axis_if_rx_tuser[n*AXIS_IF_RX_USER_WIDTH +: AXIS_IF_RX_USER_WIDTH])
        );
    end else begin : g_pass
        assign m_axis_if_tx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH] = s_axis_if_tx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH];
        assign m_axis_if_tx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH] = s_axis_if_tx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH];
        assign m_axis_if_tx_tvalid[n] = s_axis_if_tx_tvalid[n];
        assign s_axis_if_tx_tready[n] = m_axis_if_tx_tready[n];
        assign m_axis_if_tx_tlast[n]  = s_axis_if_tx_tlast[n];
        assign m_axis_if_tx_tid[n*AXIS_IF_TX_ID_WIDTH +: AXIS_IF_TX_ID_WIDTH] = s_axis_if_tx_tid[n*AXIS_IF_TX_ID_WIDTH +: AXIS_IF_TX_ID_WIDTH];
        assign m_axis_if_tx_tdest[n*AXIS_IF_TX_DEST_WIDTH +: AXIS_IF_TX_DEST_WIDTH] = s_axis_if_tx_tdest[n*AXIS_IF_TX_DEST_WIDTH +: AXIS_IF_TX_DEST_WIDTH];
        assign m_axis_if_tx_tuser[n*AXIS_IF_TX_USER_WIDTH +: AXIS_IF_TX_USER_WIDTH] = s_axis_if_tx_tuser[n*AXIS_IF_TX_USER_WIDTH +: AXIS_IF_TX_USER_WIDTH];
        assign m_axis_if_tx_cpl_ts[n*PTP_TS_WIDTH +: PTP_TS_WIDTH] = s_axis_if_tx_cpl_ts[n*PTP_TS_WIDTH +: PTP_TS_WIDTH];
        assign m_axis_if_tx_cpl_tag[n*TX_TAG_WIDTH +: TX_TAG_WIDTH] = s_axis_if_tx_cpl_tag[n*TX_TAG_WIDTH +: TX_TAG_WIDTH];
        assign m_axis_if_tx_cpl_valid[n] = s_axis_if_tx_cpl_valid[n];
        assign s_axis_if_tx_cpl_ready[n] = m_axis_if_tx_cpl_ready[n];
        assign m_axis_if_rx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH] = s_axis_if_rx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH];
        assign m_axis_if_rx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH] = s_axis_if_rx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH];
        assign m_axis_if_rx_tvalid[n] = s_axis_if_rx_tvalid[n];
        assign s_axis_if_rx_tready[n] = m_axis_if_rx_tready[n];
        assign m_axis_if_rx_tlast[n]  = s_axis_if_rx_tlast[n];
        assign m_axis_if_rx_tid[n*AXIS_IF_RX_ID_WIDTH +: AXIS_IF_RX_ID_WIDTH] = s_axis_if_rx_tid[n*AXIS_IF_RX_ID_WIDTH +: AXIS_IF_RX_ID_WIDTH];
        assign m_axis_if_rx_tdest[n*AXIS_IF_RX_DEST_WIDTH +: AXIS_IF_RX_DEST_WIDTH] = s_axis_if_rx_tdest[n*AXIS_IF_RX_DEST_WIDTH +: AXIS_IF_RX_DEST_WIDTH];
        assign m_axis_if_rx_tuser[n*AXIS_IF_RX_USER_WIDTH +: AXIS_IF_RX_USER_WIDTH] = s_axis_if_rx_tuser[n*AXIS_IF_RX_USER_WIDTH +: AXIS_IF_RX_USER_WIDTH];
    end
end endgenerate

endmodule

`resetall
