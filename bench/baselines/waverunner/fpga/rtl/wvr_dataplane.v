`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * wvr_dataplane - the Waverunner baseline (NSDI'23) inside Corundum's
 * mqnic_app_block, built as the paper describes it (Figure 3, 4.1-4.4) on the
 * same shell as Synsus: same Corundum, same interface tap (the app block's `if`
 * streams), same DMA engines.
 *
 *   wvr_csr                 the CSRs: the Raft variables of Figure 14, ACC_ENABLE, MACs
 *   leader
 *     wvr_proposal_dma_reader + wvr_req_buffer
 *                           requests from the host (Synsus's proposal ring; every replica's host
 *                           proposes, see wvr_packet.vh); a follower's are forwarded to the leader
 *     wvr_req_buffer (net)  the leader's requests from the followers (REQUEST frames, rev 4)
 *     wvr_leader            FPGA-AppendEntry and FPGA-ReceiveAppendAck (Figure 4), the packet generator;
 *                           a follower's: one REQUEST frame per host request
 *     wvr_retx_ring         the retransmission buffer (4.4): 256 KB, the paper's; a build option
 *   follower
 *     wvr_rx_demux          the packet parser: Raft's UDP frames out of the receive stream
 *     wvr_rx_engine         FPGA-ReceiveAppend (Figure 4); the replies the leader receives
 *   both
 *     wvr_tx_engine         APPENDs from the buffer, replies, onto synsus_tx_mux
 *     wvr_mcdma             the user-space log: messages, batching, completion descriptors (4.3)
 *
 * Everything here follows the paper where it says something and is the plain
 * version where it does not (docs/design.md lists each such choice).
 */
module wvr_dataplane #
(
    parameter APP_ID = 0,
    parameter REG_ADDR_WIDTH    = 24,
    parameter REG_DATA_WIDTH    = 32,
    parameter REG_STRB_WIDTH    = (REG_DATA_WIDTH / 8),
    parameter IF_COUNT      = 2,
    parameter WVR_IF_INDEX  = 0,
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

`include "wvr_packet.vh"

// ---------------------------------------------------------------- sizes
localparam integer REQ_SLOTS     = 32;              // requests between the proposal ring and the generator (Synsus's 32)
localparam integer REQ_PTR_W     = 5;
localparam integer NREQ_SLOTS    = 128;             // the leader's REQUESTs from the followers: 256 KiB
localparam integer NREQ_PTR_W    = 7;
localparam integer NREQ_ADDR_W   = 18;
localparam integer NREQ_SEG_ADDR_W = NREQ_ADDR_W - 7;
localparam integer PROP_INFLIGHT = 16;              // Synsus's reader, as in Synsus
localparam integer NCNT          = 24;
localparam [DMA_TAG_WIDTH-1:0] TAG_PROP = 0;        // data DMA reads: TAG_PROP | request slot
localparam [DMA_TAG_WIDTH-1:0] TAG_LOG  = 0;        // data DMA writes: log messages
localparam [DMA_TAG_WIDTH-1:0] TAG_CPL  = 1;        // control DMA writes: completion descriptors
localparam [15:0] P_TX_TAG = 16'h4000;              // synsus_tx_mux tells our completions by it

initial begin
    if (AXIS_IF_DATA_WIDTH != 512 || RAM_SEG_COUNT != 2 || RAM_SEG_DATA_WIDTH != 512) begin
        $error("wvr_dataplane: built for the AU200's 512-bit interfaces and 2 x 512-bit DMA RAM");
        $finish;
    end
end

// ---------------------------------------------------------------- the clock (one register stage, as in synsus_dataplane)
reg [95:0] ptp_tod_q = 96'd0;
always @(posedge clk) ptp_tod_q <= ptp_sync_ts_tod;
wire [47:0] tod48 = {ptp_tod_q[63:48], ptp_tod_q[47:16]};    // {sec[15:0], ns}

// The retransmission buffer's size, a build option (2026-11-07, E14's buffer
// study): fpga/Makefile RETX_KB=K defines WVR_RETX_KB (config.tcl, the
// fileset's verilog_define); without it the paper's 256 KiB. The host reads it
// back (WVR_REG_RETX_BEATS) to size RETX_SLOTS.
`ifdef WVR_RETX_KB
localparam integer RETX_BEATS = `WVR_RETX_KB * 16;
`else
localparam integer RETX_BEATS = 4096;
`endif
localparam integer RETX_SLOT_W = $clog2(RETX_BEATS / 3 + 1);

// ---------------------------------------------------------------- registers
wire        cfg_enable, cfg_leader, cfg_prop_flush, cfg_prop_clear;
wire [7:0]  cfg_node, cfg_count, cfg_quorum, cfg_leader_id;
wire [15:0] cfg_op, cfg_batch;
wire [31:0] cfg_term, cfg_load_last_term, cfg_prop_producer, cfg_log_consumer, cfg_cpl_consumer, cfg_batch_timeout;
wire [47:0] cfg_load_last, cfg_load_commit, cfg_src_mac;
wire [63:0] cfg_prop_base, cfg_log_base, cfg_cpl_base;
wire [4:0]  cfg_prop_depth, cfg_log_depth, cfg_cpl_depth;
wire [10:0] cfg_stage_slots;
wire [RETX_SLOT_W-1:0] cfg_retx_slots;
wire [8*48-1:0] cfg_peer_mac;

// a run's frame sizes: an APPEND is 128 + OP_BYTES bytes; a log slot is that, in an even number of beats
wire [15:0] op_m1       = cfg_op - 16'd1;
wire [5:0]  frame_beats = 6'd2 + op_m1[11:6] + 6'd1;
wire [5:0]  msg_beats   = frame_beats + {5'd0, frame_beats[0]};

// enabling empties every buffer
reg  en_q = 1'b0;
always @(posedge clk) en_q <= rst ? 1'b0 : cfg_enable;
wire clear = cfg_enable && !en_q;

wire        l_running, l_halted;
wire [7:0]  l_fault;
wire [47:0] l_last, l_commit, f_last;
wire [31:0] l_last_term, f_last_term;
wire [8*48-1:0] l_match;
wire        prop_idle, prop_error, prop_pending;
wire [3:0]  prop_error_code;
wire [31:0] prop_consumer, prop_reads, prop_fetch, prop_inflight, prop_read_errors;
wire [31:0] log_staged, log_written, cpl_seq, log_transfers, log_errors;
wire        log_idle;
wire [31:0] c_requests, c_commits, c_rejects_in, c_retx_in, c_msg_drops, c_retx_started, c_frames_sent,
            c_tx_appends, c_tx_replies, c_reply_drops, c_rx_appended, c_rx_ignored, c_retx_sent, c_reject_sent,
            c_rx_no_room, c_rx_bad, c_replies_in, c_nreq_in, c_nreq_drop;

wire running = cfg_leader ? l_running : cfg_enable;

wvr_csr #(
    .APP_ID(APP_ID),
    .RETX_BEATS(RETX_BEATS),
    .RETX_SLOT_W(RETX_SLOT_W),
    .REG_ADDR_WIDTH(REG_ADDR_WIDTH),
    .REG_DATA_WIDTH(REG_DATA_WIDTH),
    .REG_STRB_WIDTH(REG_STRB_WIDTH),
    .NCNT(NCNT)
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
    .o_is_leader(cfg_leader),
    .o_prop_flush(cfg_prop_flush),
    .o_prop_clear(cfg_prop_clear),
    .o_node_id(cfg_node),
    .o_node_count(cfg_count),
    .o_quorum(cfg_quorum),
    .o_leader_id(cfg_leader_id),
    .o_op_bytes(cfg_op),
    .o_term(cfg_term),
    .o_load_last_term(cfg_load_last_term),
    .o_load_last_index(cfg_load_last),
    .o_load_commit(cfg_load_commit),
    .o_prop_base(cfg_prop_base),
    .o_prop_depth_log2(cfg_prop_depth),
    .o_prop_producer(cfg_prop_producer),
    .o_log_base(cfg_log_base),
    .o_log_depth_log2(cfg_log_depth),
    .o_log_consumer(cfg_log_consumer),
    .o_cpl_base(cfg_cpl_base),
    .o_cpl_depth_log2(cfg_cpl_depth),
    .o_cpl_consumer(cfg_cpl_consumer),
    .o_src_mac(cfg_src_mac),
    .o_stage_slots(cfg_stage_slots),
    .o_retx_slots(cfg_retx_slots),
    .o_batch(cfg_batch),
    .o_batch_timeout(cfg_batch_timeout),
    .o_peer_mac(cfg_peer_mac),
    .i_running(running),
    .i_halted(l_halted),
    .i_fault(l_fault),
    .i_prop_error(prop_error),
    .i_prop_pending(prop_pending),
    .i_idle(log_idle),
    .i_last_term(cfg_leader ? l_last_term : f_last_term),
    .i_last_index(cfg_leader ? l_last : f_last),
    .i_commit(l_commit),
    .i_prop_consumer(prop_consumer),
    .i_prop_reads(prop_reads),
    .i_log_producer(log_written),
    .i_cpl_producer(cpl_seq),
    .i_match(l_match),
    .i_counters({c_nreq_drop, c_nreq_in, log_staged, prop_read_errors, prop_reads, log_errors, log_transfers,
                 c_replies_in, c_rx_bad, c_rx_no_room, c_reject_sent, c_retx_sent, c_rx_ignored, c_rx_appended,
                 c_reply_drops, c_tx_replies, c_tx_appends, c_frames_sent, c_retx_started,
                 c_msg_drops, c_retx_in, c_rejects_in, c_commits, c_requests})
);

// ================================================================ the leader: requests in, APPENDs out
wire                 resv_ready, resv, done, settled, rewind, flush, hold, req_commit;
wire [REQ_PTR_W-1:0] resv_slot, done_slot;
wire [RAM_ADDR_WIDTH-1:0] resv_addr;
wire [REQ_PTR_W:0]   req_retained;

wvr_proposal_dma_reader #(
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
    .i_enable(running),            // a follower's host proposes too (forwarded)
    .i_flush(cfg_prop_flush),
    .i_clear_error(cfg_prop_clear),
    .i_ring_base(cfg_prop_base),
    .i_depth_log2(cfg_prop_depth),
    .i_producer(cfg_prop_producer),
    .i_read_len(cfg_op + 16'd64),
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
wire [NREQ_PTR_W-1:0] rq_slot;
wire [REQ_PTR_W-1:0] req_head;
wire [5:0]           rq_beats;

wvr_req_buffer #(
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
    .i_rd_slot(rq_slot[REQ_PTR_W-1:0]),
    .i_rd_beats(rq_beats),
    .o_rd_busy(),
    .o_rd_data(rq_data),
    .o_rd_valid(rq_valid),
    .i_rd_ready(rq_ready),
    .o_rd_last(rq_last)
);

// ---- the leader's requests from the followers: REQUEST frames, written by
// wvr_rx_engine beat by beat into the slot the buffer would reserve next
// (nothing else reserves in it) and handed over whole: reserve and done in
// one pulse. The RAM takes a write in the cycle it is given, so the beats are
// in place before the slot can be read.
wire                  nreq_room, nreq_wvalid, nreq_commit;
wire [511:0]          nreq_wdata;
wire [5:0]            nreq_wbeat;
wire [NREQ_PTR_W-1:0] nreq_slot, nreq_head;
wire [NREQ_PTR_W:0]   nreq_retained;
wire [511:0]          nrq_data;
wire                  nrq_valid, nrq_ready, nrq_last, nrq_start, nrq_release;
wire [NREQ_SEG_ADDR_W-1:0] nreq_row = {nreq_slot, 4'd0} + (nreq_wbeat >> 1);

wvr_req_buffer #(
    .DMA_LEN_WIDTH(DMA_LEN_WIDTH),
    .RAM_ADDR_WIDTH(NREQ_ADDR_W),
    .RAM_SEG_COUNT(RAM_SEG_COUNT),
    .RAM_SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH),
    .RAM_SEG_BE_WIDTH(RAM_SEG_BE_WIDTH),
    .RAM_SEG_ADDR_WIDTH(NREQ_SEG_ADDR_W),
    .RAM_PIPELINE(RAM_PIPELINE),
    .PROPOSAL_SLOT_BYTES(2048),
    .PROPOSAL_SLOT_COUNT(NREQ_SLOTS),
    .SLOT_PTR_WIDTH(NREQ_PTR_W)
) net_req_buffer_inst (
    .clk(clk),
    .rst(rst),
    .o_resv_ready(nreq_room),
    .o_resv_slot(nreq_slot),
    .o_resv_addr(),
    .i_resv(nreq_commit),
    .i_done(nreq_commit),
    .i_done_slot(nreq_slot),
    .o_commit(),
    .o_settled(),
    .i_rewind(1'b0),
    .i_flush(1'b0),
    .i_hold(1'b0),
    .i_clear(clear),
    .i_release(nrq_release),
    .o_retained(nreq_retained),
    .o_head_slot(nreq_head),
    .dma_ram_wr_cmd_be(nreq_wbeat[0] ? {{RAM_SEG_BE_WIDTH{1'b1}}, {RAM_SEG_BE_WIDTH{1'b0}}}
                                     : {{RAM_SEG_BE_WIDTH{1'b0}}, {RAM_SEG_BE_WIDTH{1'b1}}}),
    .dma_ram_wr_cmd_data({nreq_wdata, nreq_wdata}),
    .dma_ram_wr_cmd_addr({nreq_row, nreq_row}),
    .dma_ram_wr_cmd_valid(nreq_wvalid ? (nreq_wbeat[0] ? 2'b10 : 2'b01) : 2'b00),
    .dma_ram_wr_cmd_ready(),
    .dma_ram_wr_done(),
    .i_rd_start(nrq_start),
    .i_rd_slot(rq_slot),
    .i_rd_beats(rq_beats),
    .o_rd_busy(),
    .o_rd_data(nrq_data),
    .o_rd_valid(nrq_valid),
    .i_rd_ready(nrq_ready),
    .o_rd_last(nrq_last)
);

wire         log_room;
wire         l_log_valid, l_log_commit;
wire [511:0] l_log_data;
wire         ring_valid, ring_ready, ring_last, ring_retx, ring_wrapped;
wire [511:0] ring_data;
wire [47:0]  ring_index, ring_oldest;
wire         ack_v;
wire [7:0]   ack_type, ack_src;
wire [31:0]  ack_term;
wire [47:0]  ack_index;

wvr_leader #(
    .SLOT_PTR_W(NREQ_PTR_W)
) leader_inst (
    .clk(clk),
    .rst(rst),
    .i_enable(cfg_enable),
    .i_is_leader(cfg_leader),
    .i_node_id(cfg_node),
    .i_node_count(cfg_count),
    .i_quorum(cfg_quorum),
    .i_term(cfg_term),
    .i_load_last_index(cfg_load_last),
    .i_load_last_term(cfg_load_last_term),
    .i_load_commit(cfg_load_commit),
    .i_op_bytes(cfg_op),
    .i_src_mac(cfg_src_mac),
    .i_peer_mac(cfg_peer_mac),
    .i_leader_id(cfg_leader_id),
    .o_clear(),
    .i_req_avail(req_retained != {(REQ_PTR_W+1){1'b0}}),
    .i_req_slot({{(NREQ_PTR_W-REQ_PTR_W){1'b0}}, req_head}),
    .o_rd_start(rq_start),
    .o_rd_slot(rq_slot),
    .o_rd_beats(rq_beats),
    .i_rd_data(rq_data),
    .i_rd_valid(rq_valid),
    .i_rd_last(rq_last),
    .o_rd_ready(rq_ready),
    .o_release(rq_release),
    .i_nreq_avail(nreq_retained != {(NREQ_PTR_W+1){1'b0}}),
    .i_nreq_slot(nreq_head),
    .o_nrd_start(nrq_start),
    .i_nrd_data(nrq_data),
    .i_nrd_valid(nrq_valid),
    .i_nrd_last(nrq_last),
    .o_nrd_ready(nrq_ready),
    .o_nrelease(nrq_release),
    .i_log_room(log_room),
    .o_log_valid(l_log_valid),
    .o_log_data(l_log_data),
    .o_log_commit(l_log_commit),
    .o_ring_valid(ring_valid),
    .i_ring_ready(ring_ready),
    .o_ring_data(ring_data),
    .o_ring_last(ring_last),
    .o_ring_index(ring_index),
    .o_ring_retx(ring_retx),
    .i_ring_wrapped(ring_wrapped),
    .i_ring_oldest(ring_oldest),
    .i_ack(ack_v),
    .i_ack_type(ack_type),
    .i_ack_src(ack_src),
    .i_ack_term(ack_term),
    .i_ack_index(ack_index),
    .o_running(l_running),
    .o_halted(l_halted),
    .o_fault(l_fault),
    .o_last_index(l_last),
    .o_last_term(l_last_term),
    .o_commit(l_commit),
    .o_match(l_match),
    .o_cnt_requests(c_requests),
    .o_cnt_net_requests(),
    .o_cnt_commits(c_commits),
    .o_cnt_rejects(c_rejects_in),
    .o_cnt_retx(c_retx_in),
    .o_cnt_msg_drops(c_msg_drops)
);

wire         tx_ring_valid, tx_ring_ready, tx_ring_last;
wire [511:0] tx_ring_data;

wvr_retx_ring #(
    .BEATS(RETX_BEATS),
    .SLOT_W(RETX_SLOT_W)
) retx_ring_inst (
    .clk(clk),
    .rst(rst),
    .i_clear(clear),
    .i_frame_beats(frame_beats),
    .i_slots(cfg_retx_slots),
    .i_wr_valid(ring_valid),
    .o_wr_ready(ring_ready),
    .i_wr_data(ring_data),
    .i_wr_last(ring_last),
    .i_wr_index(ring_index),
    .o_tx_valid(tx_ring_valid),
    .i_tx_ready(tx_ring_ready),
    .o_tx_data(tx_ring_data),
    .o_tx_last(tx_ring_last),
    .i_retx(ring_retx),
    .o_wrapped(ring_wrapped),
    .o_oldest_index(ring_oldest),
    .o_retx_count(c_retx_started),
    .o_sent_count(c_frames_sent)
);

// ================================================================ the follower's receive side, and replies
wire [511:0] wrx_tdata;
wire [63:0]  wrx_tkeep;
wire         wrx_tvalid, wrx_tready, wrx_tlast;
wire [AXIS_IF_RX_USER_WIDTH-1:0] wrx_tuser;
wire         f_log_valid, f_log_commit, f_log_drop;
wire [511:0] f_log_data;
wire         reply_v;
wire [7:0]   reply_type, reply_dst;
wire [47:0]  reply_index;

wvr_rx_engine #(
    .AXIS_DATA_WIDTH(AXIS_IF_DATA_WIDTH),
    .AXIS_USER_WIDTH(AXIS_IF_RX_USER_WIDTH)
) rx_engine_inst (
    .clk(clk),
    .rst(rst),
    .i_enable(running),
    .i_is_leader(cfg_leader),
    .i_node_id(cfg_node),
    .i_term(cfg_term),
    .i_load_last_index(cfg_load_last),
    .i_load_last_term(cfg_load_last_term),
    .i_msg_beats(msg_beats),
    .s_axis_tdata(wrx_tdata),
    .s_axis_tvalid(wrx_tvalid),
    .s_axis_tready(wrx_tready),
    .s_axis_tlast(wrx_tlast),
    .s_axis_tuser(wrx_tuser),
    .o_last_index(f_last),
    .o_last_term(f_last_term),
    .i_log_room(log_room),
    .o_log_valid(f_log_valid),
    .o_log_data(f_log_data),
    .o_log_commit(f_log_commit),
    .o_log_drop(f_log_drop),
    .o_reply(reply_v),
    .o_reply_type(reply_type),
    .o_reply_dst(reply_dst),
    .o_reply_index(reply_index),
    .o_ack(ack_v),
    .o_ack_type(ack_type),
    .o_ack_src(ack_src),
    .o_ack_term(ack_term),
    .o_ack_index(ack_index),
    .i_nreq_room(nreq_room),
    .o_nreq_wvalid(nreq_wvalid),
    .o_nreq_wdata(nreq_wdata),
    .o_nreq_wbeat(nreq_wbeat),
    .o_nreq_commit(nreq_commit),
    .o_cnt_appended(c_rx_appended),
    .o_cnt_ignored(c_rx_ignored),
    .o_cnt_retx_req(c_retx_sent),
    .o_cnt_rejected(c_reject_sent),
    .o_cnt_no_room(c_rx_no_room),
    .o_cnt_bad(c_rx_bad),
    .o_cnt_replies_in(c_replies_in),
    .o_cnt_req_in(c_nreq_in),
    .o_cnt_req_drop(c_nreq_drop)
);

wire [511:0] wtx_tdata;
wire [63:0]  wtx_tkeep;
wire         wtx_tvalid, wtx_tready, wtx_tlast;
wire [AXIS_IF_TX_USER_WIDTH-1:0] wtx_tuser;

wvr_tx_engine #(
    .AXIS_DATA_WIDTH(AXIS_IF_DATA_WIDTH),
    .AXIS_USER_WIDTH(AXIS_IF_TX_USER_WIDTH),
    .P_TX_CPL_TAG(P_TX_TAG)
) tx_engine_inst (
    .clk(clk),
    .rst(rst),
    .i_src_mac(cfg_src_mac),
    .i_peer_mac(cfg_peer_mac),
    .i_node_id(cfg_node),
    .i_term(cfg_term),
    .i_op_bytes(cfg_op),
    .i_ring_valid(tx_ring_valid),
    .o_ring_ready(tx_ring_ready),
    .i_ring_data(tx_ring_data),
    .i_ring_last(tx_ring_last),
    .i_reply(reply_v),
    .i_reply_type(reply_type),
    .i_reply_dst(reply_dst),
    .i_reply_index(reply_index),
    .m_axis_tdata(wtx_tdata),
    .m_axis_tkeep(wtx_tkeep),
    .m_axis_tvalid(wtx_tvalid),
    .m_axis_tready(wtx_tready),
    .m_axis_tlast(wtx_tlast),
    .m_axis_tuser(wtx_tuser),
    .o_cnt_appends(c_tx_appends),
    .o_cnt_replies(c_tx_replies),
    .o_cnt_reply_drops(c_reply_drops)
);

// ================================================================ the host log (both roles)
wvr_mcdma #(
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
    .TAG_DATA(TAG_LOG),
    .TAG_CPL(TAG_CPL)
) mcdma_inst (
    .clk(clk),
    .rst(rst),
    .i_clear(clear),
    .i_msg_beats(msg_beats),
    .i_stage_slots(cfg_stage_slots),
    .i_log_base(cfg_log_base),
    .i_log_depth_log2(cfg_log_depth),
    .i_log_consumer(cfg_log_consumer),
    .i_cpl_base(cfg_cpl_base),
    .i_cpl_depth_log2(cfg_cpl_depth),
    .i_cpl_consumer(cfg_cpl_consumer),
    .i_batch(cfg_batch),
    .i_batch_timeout(cfg_batch_timeout),
    .i_node_id(cfg_node),
    .i_ptp_tod(tod48),
    .o_room(log_room),
    .i_wvalid(cfg_leader ? l_log_valid  : f_log_valid),
    .i_wdata(cfg_leader ? l_log_data   : f_log_data),
    .i_wcommit(cfg_leader ? l_log_commit : f_log_commit),
    .i_wdrop(cfg_leader ? 1'b0         : f_log_drop),
    .o_staged(log_staged),
    .o_written(log_written),
    .o_cpl_seq(cpl_seq),
    .o_idle(log_idle),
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
    .o_cnt_transfers(log_transfers),
    .o_cnt_errors(log_errors)
);
assign m_axis_data_dma_write_desc_imm    = {DMA_IMM_WIDTH{1'b0}};
assign m_axis_data_dma_write_desc_imm_en = 1'b0;
assign m_axis_ctrl_dma_write_desc_imm    = {DMA_IMM_WIDTH{1'b0}};
assign m_axis_ctrl_dma_write_desc_imm_en = 1'b0;

// ================================================================ the interfaces
// Interface WVR_IF_INDEX: synsus_tx_mux merges our frames into the host's
// transmit stream (and keeps their completions from the driver), and
// wvr_rx_demux (the paper's packet parser) takes Raft's UDP frames out of
// the receive stream. Every other interface passes through untouched.
genvar n;
generate for (n = 0; n < IF_COUNT; n = n + 1) begin : g_if
    if (n == WVR_IF_INDEX) begin : g_wvr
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
            .s_axis_synsus_tdata(wtx_tdata),
            .s_axis_synsus_tkeep(wtx_tkeep),
            .s_axis_synsus_tvalid(wtx_tvalid),
            .s_axis_synsus_tready(wtx_tready),
            .s_axis_synsus_tlast(wtx_tlast),
            .s_axis_synsus_tuser(wtx_tuser),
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

        wvr_rx_demux #(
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
            .m_axis_wvr_tdata(wrx_tdata),
            .m_axis_wvr_tkeep(wrx_tkeep),
            .m_axis_wvr_tvalid(wrx_tvalid),
            .m_axis_wvr_tready(wrx_tready),
            .m_axis_wvr_tlast(wrx_tlast),
            .m_axis_wvr_tuser(wrx_tuser),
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
