`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_dataplane - the Synsus application inside Corundum's mqnic_app_block.
 *
 * -----------------------------------------------------
 *            Modules, and how they are named
 * -----------------------------------------------------
 * Every Synsus file and module is synsus_<name>, one module per file, file name =
 * module name. Corundum has its own tx_engine, rx_engine and dma_* modules in
 * the same file list; the prefix is what keeps them apart. Instances drop the
 * prefix: synsus_tx_engine is tx_engine_inst.
 *
 *   synsus_csr                  every host-visible register, one map (see its header)
 *   synsus_core                 PTP rounds, the consensus pipeline, halt
 *   transmit
 *     synsus_proposal_dma_reader  host proposal ring -> DMA reads (doorbell, CONSUMER)
 *     synsus_proposal_buffer      32 slots, commits in ring order, streams beats 1..15
 *     synsus_tx_engine            control frame, then fragments as they arrive, paced, until the cutoff
 *     synsus_tx_mux               Synsus and host frames onto the port
 *   receive
 *     synsus_rx_demux             ethertype 0x88B5 -> Synsus, everything else -> host
 *     synsus_rx_engine            the header ladder, the ack rung: trusted peers, payload
 *     synsus_fragment_stage        256 slots of received frames on their way to the host
 *     synsus_fragment_dma_writer   a staged frame -> one DMA write to its host page
 *     synsus_dma_tag_pool         tags for those writes, and the per-round fence
 *     synsus_presence_tracker     how many fragments we hold of each node -> our ack vector
 *     synsus_verdict_dma_writer   the 64-byte verdict record, fenced behind its pages
 *   headers: synsus_packet.vh (the frame), synsus_verdict.vh (the record)
 *
 * -----------------------------------------------------
 *            Registers
 * -----------------------------------------------------
 * All of them are in synsus_csr, one 4 KiB page at the bottom of the app's
 * register space; synsus_csr's header is the map and kernel/synsus_regs.h copies it.
 * No other module has a register bus: settings go down to them as ports and
 * what the host may read comes back up as ports, all wired in this file.
 *
 * -----------------------------------------------------
 *         The receive side, end to end
 * -----------------------------------------------------
 *
 *   port -> synsus_rx_demux -> synsus_rx_engine -+-> synsus_core             (trusted peers)
 *                                          +-> synsus_presence_tracker (fragment counts)
 *                                          +-> synsus_fragment_stage -> synsus_fragment_dma_writer -> host pages
 *   synsus_core -> synsus_verdict_dma_writer -> host record, fenced behind the pages
 *
 *   The two writers use the two DMA paths Corundum gives an app block. Pages
 *   go on the data DMA, whose RAM read port reads the staging RAM. The verdict
 *   record goes on the control DMA, whose RAM read port the verdict writer
 *   answers from its record register. Corundum arbitrates control ahead of
 *   data (mqnic_core.v, "data/control DMA mux (priority)"), so a verdict does
 *   not queue behind the NIC's own packet writes on either interface - only
 *   behind whatever operation is already in the write engine.
 */

module synsus_dataplane #
(
    parameter APP_ID = 0,

    // Register interface configuration
    parameter REG_ADDR_WIDTH    = 24,
    parameter REG_DATA_WIDTH    = 32,
    parameter REG_STRB_WIDTH    = (REG_DATA_WIDTH / 8),
    // Defaults are the AU200 build (fpga/config.tcl + Corundum's fpga_100g
    // top); docs/au200_parameters.md derives each one.
    //
    // The AU200 has two interfaces, one per QSFP28 cage. Synsus runs on one of
    // them, SYNSUS_IF_INDEX; every other lane goes straight through untouched.
    parameter IF_COUNT      = 2,
    parameter SYNSUS_IF_INDEX  = 0,
    parameter PORTS_PER_IF  = 1,
    parameter SCHED_PER_IF  = PORTS_PER_IF, // number of schedulers per interface (must be <= PORTS_PER_IF)
    parameter PORT_COUNT    = IF_COUNT * PORTS_PER_IF,

    // PTP configuration parameters
    parameter PTP_CLK_PERIOD_NS_NUM     = 4,
    parameter PTP_CLK_PERIOD_NS_DENOM   = 1,
    parameter PTP_PORT_CDC_PIPELINE     = 0,
    parameter PTP_PEROUT_ENABLE         = 0,
    parameter PTP_PEROUT_COUNT          = 1,

    // Interface configuration
    parameter PTP_TS_ENABLE     = 1,
    // The interface timestamps (tx completion, rx tuser). 48-bit relative on
    // the AU200. Synsus's own time comes from ptp_sync_ts_tod, which is always
    // the 96-bit ToD whatever this is.
    parameter PTP_TS_FMT_TOD    = 0,
    parameter PTP_TS_WIDTH      = PTP_TS_FMT_TOD ? 96 : 48,
    parameter TX_TAG_WIDTH      = 16,
    parameter MAX_TX_SIZE       = 9214,
    parameter MAX_RX_SIZE       = 9214,

    // DMA interface configuration
    parameter DMA_ADDR_WIDTH = 64,
    parameter DMA_IMM_ENABLE = 0,
    parameter DMA_IMM_WIDTH = 32,
    parameter DMA_LEN_WIDTH = 16,
    parameter DMA_TAG_WIDTH = 13,
    parameter RAM_SEL_WIDTH = 1,
    parameter RAM_ADDR_WIDTH = 18,
    parameter RAM_SEG_COUNT = 2,
    // One segment is one 512-bit frame beat; a RAM row is RAM_SEG_COUNT of
    // them side by side (1024 bits on the AU200's Gen3 x16).
    parameter RAM_SEG_DATA_WIDTH = 512 * 2 / RAM_SEG_COUNT,
    parameter RAM_SEG_BE_WIDTH = (RAM_SEG_DATA_WIDTH / 8),
    parameter RAM_SEG_ADDR_WIDTH = RAM_ADDR_WIDTH - $clog2(RAM_SEG_COUNT * RAM_SEG_BE_WIDTH),
    parameter RAM_PIPELINE = 2,

    // One proposal slot is one FRAME is one PAGE: 64 bytes of header (beat 0,
    // left for synsus_tx_engine) and 960 of the host's payload from offset 64. Must
    // equal synsus_packet.vh's SYNSUS_FRAME_BYTES; synsus_tx_engine and synsus_rx_engine check the
    // payload half of it at elaboration.
    parameter RAM_BUFF_SLOT_BYTES = 1024, // size of a proposal slot in bytes
    // 32 slots x 1024 B = 32 KiB, inside the 2^19 RAM address space: the
    // NIC holds two rounds' fragments at 16 a round (rev104's 8 us) so the
    // host can stage the next round while this one drains. synsus_tx_engine sends
    // whatever the buffer holds, paced, until the cutoff; what is left goes
    // next round.
    parameter RAM_BUFF_SLOT_COUNT = 32,

    // Ethernet interface configuration (interface)
    parameter AXIS_IF_DATA_WIDTH = 512,
    parameter AXIS_IF_KEEP_WIDTH = (AXIS_IF_DATA_WIDTH / 8),
    parameter AXIS_IF_TX_ID_WIDTH = 13,
    parameter AXIS_IF_RX_ID_WIDTH = PORTS_PER_IF > 1 ? $clog2(PORTS_PER_IF) : 1,
    parameter AXIS_IF_TX_DEST_WIDTH = $clog2(PORTS_PER_IF) + 4,
    parameter AXIS_IF_RX_DEST_WIDTH = 9,
    // These MUST match what mqnic_app_block passes down. They used to default to
    // 1, which silently dropped the transmit tag out of tuser for anything that
    // instantiated this module on its defaults - including the shadow copy in
    // synsus_dataplane_test.v. The tag is what tells a Synsus frame's completion from
    // a host frame's, so a 1-bit tuser makes the completion filter unbuildable.
    parameter AXIS_IF_TX_USER_WIDTH = TX_TAG_WIDTH + 1,
    parameter AXIS_IF_RX_USER_WIDTH = (PTP_TS_ENABLE ? PTP_TS_WIDTH : 0) + 1,

    // ---- the cluster and the round: RESET DEFAULTS ONLY ----
    // None of these is a build constant any more. They are the reset values of
    // synsus_csr's 0x040 block, which synsusd overwrites from synsus.cfg before the
    // first activation (the FPGA derives nothing: synsusd computes the instants
    // below from the round length, the propagation delay, the guard time, the
    // node count and the BUILD register). They exist so that a bench that
    // programs nothing runs the AU200 build, node 0 of 3, at 4000 ns. The
    // formulas beside them are an early derivation (2 KiB frames, prop 250 ns,
    // the control frame after a prop dead zone), not synsusd's current one.
    parameter P_NODE_ID = 0,
    parameter P_NODE_COUNT = 3,
    parameter P_QUORUM = (P_NODE_COUNT >> 1) + 1,
    parameter [47:0] P_SRC_MAC = 48'h02_00_00_00_00_00,
    parameter P_SLOT_DURATION_NS = 4000,
    parameter P_TX_START_NS = 332,          // prop 250 + guard 50 + settle 32
    parameter P_CTRL_DEADLINE_NS = 646,     // 2*prop + (N-1)*t_ctrl + 2*guard + settle
    parameter P_PAY_CUTOFF_NS = 3502,       // round - frame 166 - prop - guard - settle
    parameter P_PACE_PERIOD_CYCLES = 85,    // (N-1) x 165.76 ns x 1.02, start to start, in cycles
    parameter P_PAY_GAP_CYCLES = 32,        // 2*guard + t_ctrl, in cycles
    parameter P_FRAGS_PER_ROUND = 5,
    // ---- build constants, published in BUILD (0x024) for synsusd's derivation ----
    parameter P_SYS_CLOCK_FREQ_HZ = 250_000_000,
    parameter P_PRESENT_SETTLE_NS = 32,     // how long synsus_presence_tracker needs after the last arrival
    parameter P_LINE_RATE_GBPS = 100,
    parameter P_DATA_WIDTH = 512,
    parameter P_KEEP_WIDTH = P_DATA_WIDTH / 8,
    parameter P_ETHERNET_TYPE = 16'h88B5,

    // ---- speculative delivery ----
    // Slots in the receive staging RAM, one frame each: the whole of a
    // round's arrivals from every peer, (N-1) x frags_per_round, while PCIe
    // drains them. 256 x 1 KiB = 256 KiB, the whole 2^18 RAM address space
    // (config.tcl RAM_ADDR_WIDTH). A pipelined round holds D x that (D + 1 with
    // x past the settle, docs/pipeline.md): the most any configuration in use
    // needs is 2 x 45 x 2 = 180 (8 us, D = 2). The slot count costs nothing in
    // URAM: the RAM is two 512-bit segments, 16 URAM at any depth to 512 slots.
    parameter P_PAY_SLOT_COUNT      = 256,
    // Rounds synsus_presence_tracker holds, and the modulus of the DMA fence. At
    // least D+1 - round R is decided at round R+D's control deadline - and a
    // power of two; 4 allows D = 3 and leaves slack at smaller D for a verdict
    // held back by a slow PCIe.
    parameter P_ROUND_DEPTH         = 4,
    // DMA write descriptors in flight at once (the tag pool).
    parameter P_DMA_TAG_COUNT       = 16,
    // The host payload ring's geometry is set at run time (CFG_PAY_GEOMETRY,
    // docs/rev104.md 2): synsusd sizes a region for the round's fragments and
    // fits as many rounds as the driver's ring holds. These are the largest
    // it may name - 128 pages a region, 4096 rounds - and the reset value
    // (64 pages, 64 rounds).
    parameter P_REGION_SHIFT_MAX    = 17,
    parameter P_HOST_DEPTH_LOG2_MAX = 12,
    // The most nodes this build serves, 2..8 (LIMITS2[31:24]): the frame format
    // has eight (the ack vector's bytes), the per-node state only what a build
    // needs. The benches build 8 (and 128-page regions); the AU200 build 6 and
    // 64 pages (mqnic_app_block: every configuration the paper runs).
    parameter P_NODE_MAX            = 8,
    parameter P_REGION_SHIFT        = 16,
    parameter P_HOST_DEPTH_LOG2     = 6,
    // log2 of the host verdict ring, in records: 4096 x 64 B = 256 KiB, 32 ms
    // at 8 us, longer than the payload ring at every round length.
    parameter P_VERDICT_DEPTH_LOG2  = 12,
    // Proposal DMA reads outstanding at once. A read measured ~2.5 us doorbell
    // to data; a 32 us round sent 86 fragments (rev104, 2 KiB), 2.7 per us,
    // so sixteen in flight. At most RAM_BUFF_SLOT_COUNT.
    parameter P_PROP_MAX_INFLIGHT   = 16
    // (THE PIPELINE, docs/pipeline.md, is always built: CFG_PIPE_DEPTH = D may
    // be 1..3, the rounds synsus_presence_tracker holds (P_ROUND_DEPTH) less one.
    // Until rev111 the parameter P_PIPE_MAX_DEPTH, 1 building the round without
    // a pipeline.)
)
(
    input  wire                                     clk,
    input  wire                                     rst,

    // --------------------------------------------------------------
    //                 Control/Status Register interface
    // --------------------------------------------------------------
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

    // --------------------------------------------------------------
    //                          DMA interface
    // --------------------------------------------------------------
    // DMA read descriptor output interface
    output wire [DMA_ADDR_WIDTH-1:0]                m_axis_data_dma_read_desc_dma_addr,
    output wire [RAM_SEL_WIDTH-1:0]                 m_axis_data_dma_read_desc_ram_sel,
    output wire [RAM_ADDR_WIDTH-1:0]                m_axis_data_dma_read_desc_ram_addr,
    output wire [DMA_LEN_WIDTH-1:0]                 m_axis_data_dma_read_desc_len,
    output wire [DMA_TAG_WIDTH-1:0]                 m_axis_data_dma_read_desc_tag,
    output wire                                     m_axis_data_dma_read_desc_valid,
    input  wire                                     m_axis_data_dma_read_desc_ready,

    // DMA read descriptor status input interface
    input wire [DMA_TAG_WIDTH-1:0]                  s_axis_data_dma_read_desc_status_tag,
    input wire [3:0]                                s_axis_data_dma_read_desc_status_error,
    input wire                                      s_axis_data_dma_read_desc_status_valid,

    // DMA write descriptor output interface
    output wire [DMA_ADDR_WIDTH-1:0]                m_axis_data_dma_write_desc_dma_addr,
    output wire [RAM_SEL_WIDTH-1:0]                 m_axis_data_dma_write_desc_ram_sel,
    output wire [RAM_ADDR_WIDTH-1:0]                m_axis_data_dma_write_desc_ram_addr,
    output wire [DMA_IMM_WIDTH-1:0]                 m_axis_data_dma_write_desc_imm,
    output wire                                     m_axis_data_dma_write_desc_imm_en,
    output wire [DMA_LEN_WIDTH-1:0]                 m_axis_data_dma_write_desc_len,
    output wire [DMA_TAG_WIDTH-1:0]                 m_axis_data_dma_write_desc_tag,
    output wire                                     m_axis_data_dma_write_desc_valid,
    input  wire                                     m_axis_data_dma_write_desc_ready,


    // DMA write descriptor status input interface
    input wire [DMA_TAG_WIDTH-1:0]                  s_axis_data_dma_write_desc_status_tag,
    input wire [3:0]                                s_axis_data_dma_write_desc_status_error,
    input wire                                      s_axis_data_dma_write_desc_status_valid,
    
    // DMA RAM write interface
    input wire [RAM_SEG_COUNT*RAM_SEL_WIDTH-1:0]            data_dma_ram_wr_cmd_sel,
    input wire [RAM_SEG_COUNT*RAM_SEG_BE_WIDTH-1:0]         data_dma_ram_wr_cmd_be,
    input wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0]       data_dma_ram_wr_cmd_addr,
    input wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0]       data_dma_ram_wr_cmd_data,
    input wire [RAM_SEG_COUNT-1:0]                          data_dma_ram_wr_cmd_valid,
    output wire [RAM_SEG_COUNT-1:0]                         data_dma_ram_wr_cmd_ready,
    output wire [RAM_SEG_COUNT-1:0]                         data_dma_ram_wr_done,
    
    // DMA RAM read interface
    input wire [RAM_SEG_COUNT*RAM_SEL_WIDTH-1:0]            data_dma_ram_rd_cmd_sel,
    input wire [RAM_SEG_COUNT*RAM_SEG_ADDR_WIDTH-1:0]       data_dma_ram_rd_cmd_addr,
    input wire [RAM_SEG_COUNT-1:0]                          data_dma_ram_rd_cmd_valid,
    output wire [RAM_SEG_COUNT-1:0]                         data_dma_ram_rd_cmd_ready,
    output wire [RAM_SEG_COUNT*RAM_SEG_DATA_WIDTH-1:0]      data_dma_ram_rd_resp_data,
    output wire [RAM_SEG_COUNT-1:0]                         data_dma_ram_rd_resp_valid,
    input wire [RAM_SEG_COUNT-1:0]                          data_dma_ram_rd_resp_ready,

    // --------------------------------------------------------------
    //              Control DMA: the verdict record only
    // --------------------------------------------------------------
    // Corundum's top-level DMA mux gives the control DMA strict priority over
    // the data DMA (mqnic_core.v, "data/control DMA mux (priority)"), so a
    // verdict never queues behind the NIC's own packet writes - only behind
    // the one operation already in the write engine. Only the write side is
    // used: the descriptor, its status, and this path's own RAM read port,
    // through which the engine fetches the 64 bytes.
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

    // --------------------------------------------------------------
    //                          PTP clock
    // --------------------------------------------------------------
    input wire                                          ptp_clk,
    input wire                                          ptp_rst,
    input wire                                          ptp_sample_clk,
    input wire                                          ptp_td_sd,
    input wire                                          ptp_pps,
    input wire                                          ptp_pps_str,
    input wire                                          ptp_sync_locked,
    // These two do not follow PTP_TS_WIDTH: mqnic_ptp always produces a 64-bit
    // relative time {ns[47:0], fns[15:0]} and a 96-bit ToD
    // {sec[47:0], ns[31:0], fns[15:0]}.
    input wire [63:0]                                   ptp_sync_ts_rel,
    input wire                                          ptp_sync_ts_rel_step,
    input wire [95:0]                                   ptp_sync_ts_tod,
    input wire                                          ptp_sync_ts_tod_step,
    input wire                                          ptp_sync_pps,
    input wire                                          ptp_sync_pps_str,
    input wire [PTP_PEROUT_COUNT-1:0]                   ptp_perout_locked,
    input wire [PTP_PEROUT_COUNT-1:0]                   ptp_perout_error,
    input wire [PTP_PEROUT_COUNT-1:0]                   ptp_perout_pulse,

    // --------------------------------------------------------------
    //                      Ethernet interfaces
    // --------------------------------------------------------------
    // Ethernet (internal at interface module)
    // TX interface (from DMA to MAC) from host to MAC
    input  wire [IF_COUNT*AXIS_IF_DATA_WIDTH-1:0]           s_axis_if_tx_tdata,
    input  wire [IF_COUNT*AXIS_IF_KEEP_WIDTH-1:0]           s_axis_if_tx_tkeep,
    input  wire [IF_COUNT-1:0]                              s_axis_if_tx_tvalid,
    output wire [IF_COUNT-1:0]                              s_axis_if_tx_tready,
    input  wire [IF_COUNT-1:0]                              s_axis_if_tx_tlast,
    input  wire [IF_COUNT*AXIS_IF_TX_ID_WIDTH-1:0]          s_axis_if_tx_tid,
    input  wire [IF_COUNT*AXIS_IF_TX_DEST_WIDTH-1:0]        s_axis_if_tx_tdest,
    input  wire [IF_COUNT*AXIS_IF_TX_USER_WIDTH-1:0]        s_axis_if_tx_tuser,

    // TX interface (from MAC to DMA) output from tx arbiter to MAC
    output wire [IF_COUNT*AXIS_IF_DATA_WIDTH-1:0]           m_axis_if_tx_tdata,
    output wire [IF_COUNT*AXIS_IF_KEEP_WIDTH-1:0]           m_axis_if_tx_tkeep,
    output wire [IF_COUNT-1:0]                              m_axis_if_tx_tvalid,
    input  wire [IF_COUNT-1:0]                              m_axis_if_tx_tready,
    output wire [IF_COUNT-1:0]                              m_axis_if_tx_tlast,
    output wire [IF_COUNT*AXIS_IF_TX_ID_WIDTH-1:0]          m_axis_if_tx_tid,
    output wire [IF_COUNT*AXIS_IF_TX_DEST_WIDTH-1:0]        m_axis_if_tx_tdest,
    output wire [IF_COUNT*AXIS_IF_TX_USER_WIDTH-1:0]        m_axis_if_tx_tuser,

    // TX CPL from MAC
    input  wire [IF_COUNT*PTP_TS_WIDTH-1:0]                 s_axis_if_tx_cpl_ts,
    input  wire [IF_COUNT*TX_TAG_WIDTH-1:0]                 s_axis_if_tx_cpl_tag,
    input  wire [IF_COUNT-1:0]                              s_axis_if_tx_cpl_valid,
    output wire [IF_COUNT-1:0]                              s_axis_if_tx_cpl_ready,

    // TX CPL to DMA
    output wire [IF_COUNT*PTP_TS_WIDTH-1:0]                 m_axis_if_tx_cpl_ts,
    output wire [IF_COUNT*TX_TAG_WIDTH-1:0]                 m_axis_if_tx_cpl_tag,
    output wire [IF_COUNT-1:0]                              m_axis_if_tx_cpl_valid,
    input  wire [IF_COUNT-1:0]                              m_axis_if_tx_cpl_ready,

    // RX interface (from MAC to DMA) from MAC to rx splitter
    input  wire [IF_COUNT*AXIS_IF_DATA_WIDTH-1:0]           s_axis_if_rx_tdata,
    input  wire [IF_COUNT*AXIS_IF_KEEP_WIDTH-1:0]           s_axis_if_rx_tkeep,
    input  wire [IF_COUNT-1:0]                              s_axis_if_rx_tvalid,
    output wire [IF_COUNT-1:0]                              s_axis_if_rx_tready,
    input  wire [IF_COUNT-1:0]                              s_axis_if_rx_tlast,
    input  wire [IF_COUNT*AXIS_IF_RX_ID_WIDTH-1:0]          s_axis_if_rx_tid,
    input  wire [IF_COUNT*AXIS_IF_RX_DEST_WIDTH-1:0]        s_axis_if_rx_tdest,
    input  wire [IF_COUNT*AXIS_IF_RX_USER_WIDTH-1:0]        s_axis_if_rx_tuser,

    // RX interface (from DMA to MAC) from rx splitter to host DMA
    output wire [IF_COUNT*AXIS_IF_DATA_WIDTH-1:0]           m_axis_if_rx_tdata,
    output wire [IF_COUNT*AXIS_IF_KEEP_WIDTH-1:0]           m_axis_if_rx_tkeep,
    output wire [IF_COUNT-1:0]                              m_axis_if_rx_tvalid,
    input  wire [IF_COUNT-1:0]                              m_axis_if_rx_tready,
    output wire [IF_COUNT-1:0]                              m_axis_if_rx_tlast,
    output wire [IF_COUNT*AXIS_IF_RX_ID_WIDTH-1:0]          m_axis_if_rx_tid,
    output wire [IF_COUNT*AXIS_IF_RX_DEST_WIDTH-1:0]        m_axis_if_rx_tdest,
    output wire [IF_COUNT*AXIS_IF_RX_USER_WIDTH-1:0]        m_axis_if_rx_tuser
);

// ---------------------------------------------------------------- the round
// THE ROUND IS DERIVED IN SOFTWARE. The rate cap (a period of (N-1) frame
// times from one fragment's start to the next, so that a receiver taking from
// N-1 peers never sees more than line rate), the skew gap after the control
// frame, the control frame's instant, the control deadline and the payload
// cutoff are all
// numbers synsusd computes from synsus.cfg and this bitstream's BUILD register,
// and writes into synsus_csr's 0x040 block; the modules below only compare
// against them. The derivation, and the checks that a round's paced payload
// fits before the cutoff, used to be localparams and $error()s here - they
// are in control/synsusd.cpp now, where a wrong number is a message and not a
// failed elaboration.
localparam integer SYNSUS_FRAME_BYTES_LOCAL = RAM_BUFF_SLOT_BYTES;          // a slot IS a frame
localparam integer SYNSUS_FRAG_BYTES_LOCAL  = RAM_BUFF_SLOT_BYTES - 64;     // less its header row
localparam integer SYS_CLK_MHZ           = P_SYS_CLOCK_FREQ_HZ / 1_000_000;

// ---------------------------------------------------------------- host layout
// A node's region in the host payload ring holds one round's fragments, a
// page each, in a power of two so the address is a shift. Its size is synsusd's
// (CFG_PAY_GEOMETRY), up to P_REGION_SHIFT_MAX: 128 KiB, 128 pages, which is
// SYNSUS_MAX_FRAGS. synsus_rx_engine refuses a frag_idx at or past the configured
// count and synsusd refuses a count past the region, so no frame can be
// addressed outside its region.

initial begin
    // The staging RAM is one ram_sel's address space.
    if (P_PAY_SLOT_COUNT * RAM_BUFF_SLOT_BYTES > (1 << RAM_ADDR_WIDTH)) begin
        $error("synsus_dataplane: %0d staging slots of %0d bytes do not fit a %0d-bit RAM (instance %m)",
               P_PAY_SLOT_COUNT, RAM_BUFF_SLOT_BYTES, RAM_ADDR_WIDTH);
        $finish;
    end
    // The staging RAM must hold a whole round's arrivals from every peer while
    // PCIe is slow: (N-1) peers x fragments per round x the rounds still
    // arriving. All are synsusd's numbers
    // now; it checks them against LIMITS (0x028) before writing them.
end

// Kept equal to synsus_packet.vh's SYNSUS_ETHERTYPE and synsus_rx_engine's P_ETHERTYPE.
localparam [15:0] SYNSUS_ETHERTYPE_PARAM = 16'h88B5;

// The proposal ring: DMA reads land in synsus_proposal_buffer's RAM.
localparam RAM_SEL_PROP = 0;
localparam DMA_TAG_PROP = 0;

// The two writers each have a DMA path of their own - pages on the data DMA,
// the verdict record on the control DMA - and each path has its own RAM read
// port, so neither needs a ram_sel to find its bytes, and each path reports
// completions on its own status stream, so their tags cannot collide: the
// payload writer owns tags 0..P_DMA_TAG_COUNT-1 on the data DMA, the verdict
// writer tag 0 on the control DMA.
localparam [RAM_SEL_WIDTH-1:0] RAM_SEL_PAYLOAD  = 0;
localparam [RAM_SEL_WIDTH-1:0] RAM_SEL_VERDICT  = 0;
localparam [DMA_TAG_WIDTH-1:0] DMA_TAG_PAY_BASE = 0;
localparam [DMA_TAG_WIDTH-1:0] DMA_TAG_VERDICT  = 0;

initial begin
    if (P_DMA_TAG_COUNT > (1 << DMA_TAG_WIDTH)) begin
        $error("synsus_dataplane: %0d payload tags do not fit %0d tag bits (instance %m)",
               P_DMA_TAG_COUNT, DMA_TAG_WIDTH);
        $finish;
    end
    if (SYNSUS_IF_INDEX >= IF_COUNT) begin
        $error("synsus_dataplane: SYNSUS_IF_INDEX (%0d) names no interface, IF_COUNT is %0d (instance %m)",
               SYNSUS_IF_INDEX, IF_COUNT);
        $finish;
    end
end

// --------------------------------------------------------------
//                 Tx Modules
// --------------------------------------------------------------

// The two receive windows: the levels that say a frame arriving now is still
// in time. They differ because the two frame
// kinds have different deadlines - a control frame must be in before the
// evaluation instant, a payload frame may arrive at any point in the round -
// and synsus_rx_engine selects between them with the frame's own KIND field.
//
// synsus_rx_engine consumes both COMBINATIONALLY - see the note on the core's
// filter-state exports; a register here would judge a frame against the
// window of the cycle before.
wire rx_ctrl_window_from_core;
// Not a window: "the protocol is running". Payload is admitted on this plus the
// round_id in the frame header, with no time bound at all.
wire rx_pay_window_from_core;
wire round_start_pulse;
wire round_commit_pulse;
wire core_ctrl_end_pulse;      // the evaluation instant: round R is decided here, in round R+D


// --------------------------------------------------------------
//                 Rx Modules
// --------------------------------------------------------------
wire [31:0] rxdmx_dma_frames;

wire [AXIS_IF_DATA_WIDTH-1:0]           axis_cons_rx_tdata;
wire [AXIS_IF_KEEP_WIDTH-1:0]           axis_cons_rx_tkeep;
wire                                    axis_cons_rx_tvalid;
wire                                    axis_cons_rx_tready;
wire                                    axis_cons_rx_tlast;
wire [AXIS_IF_RX_ID_WIDTH-1:0]          axis_cons_rx_tid;
wire [AXIS_IF_RX_DEST_WIDTH-1:0]        axis_cons_rx_tdest;
wire [AXIS_IF_RX_USER_WIDTH-1:0]        axis_cons_rx_tuser;

// synsus_rx_engine -> synsus_core: "this peer is trusted for this round", nothing
// else. Everything the filter needs comes back the other way (the core's
// run / round / sound set, and our own ack vector from synsus_presence_tracker).
wire        rx_valid;
wire [7:0]  rx_node_id;

// synsus_rx_engine -> synsus_fragment_stage: the payload, tagged with whose it is.
wire        rx_pl_sof, rx_pl_valid, rx_pl_last, rx_pl_ready;
wire        rx_pl_commit, rx_pl_drop;
wire [7:0]  rx_pl_node_id;
wire [63:0] rx_pl_round_id;
wire [15:0] rx_pl_len;
wire [AXIS_IF_DATA_WIDTH-1:0] rx_pl_data;

wire [15:0] rx_pl_frag_idx;
// The header beat, valid with rx_pl_sof. synsus_fragment_stage stages it as beat 0 of
// the slot; it has no other consumer.
wire [AXIS_IF_DATA_WIDTH-1:0] rx_pl_hdr_data;

// Our ack vector about round cur - D, from synsus_presence_tracker: what our
// control frame carries, and what a peer's must equal to be trusted.
wire [63:0] pres_prev_ack;

wire [31:0] rx_frame_count, rx_accept_count, rx_ctrl_count, rx_ack_disagree_count;
wire [31:0] rx_malformed_count;
wire        rx_foreign_seen;
wire [31:0] rx_window_drop_count, rx_ctrl_late_count, rx_member_drop_count, rx_sound_drop_count;
wire [31:0] rx_run_drop_count, rx_round_drop_count, rx_stall_count;

// ---- speculative delivery: the counters the delivery block reads ----
wire [31:0] stage_push_count, stage_full_count;
wire        stage_oversize_seen, stage_overlap_seen, stage_len_mismatch_seen;
wire [31:0] pay_desc_count, pay_cpl_count, pay_starve_count;
wire [$clog2(P_DMA_TAG_COUNT+1)-1:0] pay_high_water;
wire [P_ROUND_DEPTH-1:0] pay_unit_idle;
wire [31:0] pres_late_count;
wire [63:0] verdict_seq;
wire [31:0] verdict_record_count, verdict_overflow_count, verdict_stale_count;

// ---- synsus_tx_mux: the last Synsus completion, and its counters ----
wire [31:0] synsus_cpl_ns, mux_dma_frames;

// --------------------------------------------------------------
//                 Consensus Core
// --------------------------------------------------------------

wire [63:0] current_round_id;
wire system_halt;

// ---------------------------------------------------------------- the Synsus lane
// The IF streams are IF_COUNT lanes wide, one per interface. Synsus sits on lane
// SYNSUS_IF_INDEX: its tx, completion and rx streams are cut out into the lane_*
// wires below, which synsus_tx_mux and synsus_rx_demux connect to. Every other lane
// is wired straight through, as if the app block were not there.
//
//   lane_s_* : into Synsus on that lane    (host frames, MAC completions, MAC rx)
//   lane_m_* : out of Synsus on that lane  (to the MAC, to the host)
wire [AXIS_IF_DATA_WIDTH-1:0]        lane_s_tx_tdata;
wire [AXIS_IF_KEEP_WIDTH-1:0]        lane_s_tx_tkeep;
wire                                 lane_s_tx_tvalid;
wire                                 lane_s_tx_tready;
wire                                 lane_s_tx_tlast;
wire [AXIS_IF_TX_ID_WIDTH-1:0]       lane_s_tx_tid;
wire [AXIS_IF_TX_DEST_WIDTH-1:0]     lane_s_tx_tdest;
wire [AXIS_IF_TX_USER_WIDTH-1:0]     lane_s_tx_tuser;

wire [AXIS_IF_DATA_WIDTH-1:0]        lane_m_tx_tdata;
wire [AXIS_IF_KEEP_WIDTH-1:0]        lane_m_tx_tkeep;
wire                                 lane_m_tx_tvalid;
wire                                 lane_m_tx_tready;
wire                                 lane_m_tx_tlast;
wire [AXIS_IF_TX_ID_WIDTH-1:0]       lane_m_tx_tid;
wire [AXIS_IF_TX_DEST_WIDTH-1:0]     lane_m_tx_tdest;
wire [AXIS_IF_TX_USER_WIDTH-1:0]     lane_m_tx_tuser;

wire [PTP_TS_WIDTH-1:0]              lane_s_tx_cpl_ts;
wire [TX_TAG_WIDTH-1:0]              lane_s_tx_cpl_tag;
wire                                 lane_s_tx_cpl_valid;
wire                                 lane_s_tx_cpl_ready;

wire [PTP_TS_WIDTH-1:0]              lane_m_tx_cpl_ts;
wire [TX_TAG_WIDTH-1:0]              lane_m_tx_cpl_tag;
wire                                 lane_m_tx_cpl_valid;
wire                                 lane_m_tx_cpl_ready;

wire [AXIS_IF_DATA_WIDTH-1:0]        lane_s_rx_tdata;
wire [AXIS_IF_KEEP_WIDTH-1:0]        lane_s_rx_tkeep;
wire                                 lane_s_rx_tvalid;
wire                                 lane_s_rx_tready;
wire                                 lane_s_rx_tlast;
wire [AXIS_IF_RX_ID_WIDTH-1:0]       lane_s_rx_tid;
wire [AXIS_IF_RX_DEST_WIDTH-1:0]     lane_s_rx_tdest;
wire [AXIS_IF_RX_USER_WIDTH-1:0]     lane_s_rx_tuser;

wire [AXIS_IF_DATA_WIDTH-1:0]        lane_m_rx_tdata;
wire [AXIS_IF_KEEP_WIDTH-1:0]        lane_m_rx_tkeep;
wire                                 lane_m_rx_tvalid;
wire                                 lane_m_rx_tready;
wire                                 lane_m_rx_tlast;
wire [AXIS_IF_RX_ID_WIDTH-1:0]       lane_m_rx_tid;
wire [AXIS_IF_RX_DEST_WIDTH-1:0]     lane_m_rx_tdest;
wire [AXIS_IF_RX_USER_WIDTH-1:0]     lane_m_rx_tuser;

genvar n;
generate
for (n = 0; n < IF_COUNT; n = n + 1) begin : g_if_lane
    if (n == SYNSUS_IF_INDEX) begin : g_synsus
        assign lane_s_tx_tdata = s_axis_if_tx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH];
        assign m_axis_if_tx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH] = lane_m_tx_tdata;
        assign lane_s_tx_tkeep = s_axis_if_tx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH];
        assign m_axis_if_tx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH] = lane_m_tx_tkeep;
        assign lane_s_tx_tvalid = s_axis_if_tx_tvalid[n];
        assign m_axis_if_tx_tvalid[n] = lane_m_tx_tvalid;
        assign s_axis_if_tx_tready[n] = lane_s_tx_tready;
        assign lane_m_tx_tready = m_axis_if_tx_tready[n];
        assign lane_s_tx_tlast = s_axis_if_tx_tlast[n];
        assign m_axis_if_tx_tlast[n] = lane_m_tx_tlast;
        assign lane_s_tx_tid = s_axis_if_tx_tid[n*AXIS_IF_TX_ID_WIDTH +: AXIS_IF_TX_ID_WIDTH];
        assign m_axis_if_tx_tid[n*AXIS_IF_TX_ID_WIDTH +: AXIS_IF_TX_ID_WIDTH] = lane_m_tx_tid;
        assign lane_s_tx_tdest = s_axis_if_tx_tdest[n*AXIS_IF_TX_DEST_WIDTH +: AXIS_IF_TX_DEST_WIDTH];
        assign m_axis_if_tx_tdest[n*AXIS_IF_TX_DEST_WIDTH +: AXIS_IF_TX_DEST_WIDTH] = lane_m_tx_tdest;
        assign lane_s_tx_tuser = s_axis_if_tx_tuser[n*AXIS_IF_TX_USER_WIDTH +: AXIS_IF_TX_USER_WIDTH];
        assign m_axis_if_tx_tuser[n*AXIS_IF_TX_USER_WIDTH +: AXIS_IF_TX_USER_WIDTH] = lane_m_tx_tuser;
        assign lane_s_tx_cpl_ts = s_axis_if_tx_cpl_ts[n*PTP_TS_WIDTH +: PTP_TS_WIDTH];
        assign m_axis_if_tx_cpl_ts[n*PTP_TS_WIDTH +: PTP_TS_WIDTH] = lane_m_tx_cpl_ts;
        assign lane_s_tx_cpl_tag = s_axis_if_tx_cpl_tag[n*TX_TAG_WIDTH +: TX_TAG_WIDTH];
        assign m_axis_if_tx_cpl_tag[n*TX_TAG_WIDTH +: TX_TAG_WIDTH] = lane_m_tx_cpl_tag;
        assign lane_s_tx_cpl_valid = s_axis_if_tx_cpl_valid[n];
        assign m_axis_if_tx_cpl_valid[n] = lane_m_tx_cpl_valid;
        assign s_axis_if_tx_cpl_ready[n] = lane_s_tx_cpl_ready;
        assign lane_m_tx_cpl_ready = m_axis_if_tx_cpl_ready[n];
        assign lane_s_rx_tdata = s_axis_if_rx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH];
        assign m_axis_if_rx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH] = lane_m_rx_tdata;
        assign lane_s_rx_tkeep = s_axis_if_rx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH];
        assign m_axis_if_rx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH] = lane_m_rx_tkeep;
        assign lane_s_rx_tvalid = s_axis_if_rx_tvalid[n];
        assign m_axis_if_rx_tvalid[n] = lane_m_rx_tvalid;
        assign s_axis_if_rx_tready[n] = lane_s_rx_tready;
        assign lane_m_rx_tready = m_axis_if_rx_tready[n];
        assign lane_s_rx_tlast = s_axis_if_rx_tlast[n];
        assign m_axis_if_rx_tlast[n] = lane_m_rx_tlast;
        assign lane_s_rx_tid = s_axis_if_rx_tid[n*AXIS_IF_RX_ID_WIDTH +: AXIS_IF_RX_ID_WIDTH];
        assign m_axis_if_rx_tid[n*AXIS_IF_RX_ID_WIDTH +: AXIS_IF_RX_ID_WIDTH] = lane_m_rx_tid;
        assign lane_s_rx_tdest = s_axis_if_rx_tdest[n*AXIS_IF_RX_DEST_WIDTH +: AXIS_IF_RX_DEST_WIDTH];
        assign m_axis_if_rx_tdest[n*AXIS_IF_RX_DEST_WIDTH +: AXIS_IF_RX_DEST_WIDTH] = lane_m_rx_tdest;
        assign lane_s_rx_tuser = s_axis_if_rx_tuser[n*AXIS_IF_RX_USER_WIDTH +: AXIS_IF_RX_USER_WIDTH];
        assign m_axis_if_rx_tuser[n*AXIS_IF_RX_USER_WIDTH +: AXIS_IF_RX_USER_WIDTH] = lane_m_rx_tuser;
    end else begin : g_pass
        assign m_axis_if_tx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH] = s_axis_if_tx_tdata[n*AXIS_IF_DATA_WIDTH +: AXIS_IF_DATA_WIDTH];
        assign m_axis_if_tx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH] = s_axis_if_tx_tkeep[n*AXIS_IF_KEEP_WIDTH +: AXIS_IF_KEEP_WIDTH];
        assign m_axis_if_tx_tvalid[n] = s_axis_if_tx_tvalid[n];
        assign s_axis_if_tx_tready[n] = m_axis_if_tx_tready[n];
        assign m_axis_if_tx_tlast[n] = s_axis_if_tx_tlast[n];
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
        assign m_axis_if_rx_tlast[n] = s_axis_if_rx_tlast[n];
        assign m_axis_if_rx_tid[n*AXIS_IF_RX_ID_WIDTH +: AXIS_IF_RX_ID_WIDTH] = s_axis_if_rx_tid[n*AXIS_IF_RX_ID_WIDTH +: AXIS_IF_RX_ID_WIDTH];
        assign m_axis_if_rx_tdest[n*AXIS_IF_RX_DEST_WIDTH +: AXIS_IF_RX_DEST_WIDTH] = s_axis_if_rx_tdest[n*AXIS_IF_RX_DEST_WIDTH +: AXIS_IF_RX_DEST_WIDTH];
        assign m_axis_if_rx_tuser[n*AXIS_IF_RX_USER_WIDTH +: AXIS_IF_RX_USER_WIDTH] = s_axis_if_rx_tuser[n*AXIS_IF_RX_USER_WIDTH +: AXIS_IF_RX_USER_WIDTH];
    end
end
endgenerate

// ==============================================================
//                      SYNSUS CORE LOGIC
// ==============================================================

// synsus_core (rtl/synsus_core.v): the PTP round generator, the consensus pipeline
// and the halt record (its registers are synsus_csr's).
//
// PTP: the round number is derived from the ToD, {sec[47:0], ns[31:0],
// fns[15:0]}, already synchronised to clk by mqnic_ptp. i_ptp_time_valid is
// tied high because nothing upstream currently reports PTP lock - synsus_core.v treats
// a loss of validity as a timing fault and halts, so wiring a real lock signal
// here is what turns that protection on. TODO.
//
// ONE REGISTER STAGE ON THE CLOCK. mqnic_ptp's leaf registers sit wherever the
// placer put Corundum's PTP logic, far from Synsus; the round id is derived from
// the seconds through a 48-bit compare and a 64-bit add in one cycle, and in
// the 2026-10-03 build (the 512 KiB stage made Synsus larger) that path failed
// timing by 0.215 ns, 0.59 of it clock skew to the distant source. Everything
// Synsus reads of the clock - the core, the probes, the step - goes through
// this stage, so the whole dataplane sees the time 4 ns late, consistently:
// the instants of a round shift by 4 ns on every node alike, far inside the
// guard, and a stamp and a round boundary still compare in one time base.
reg [95:0] ptp_tod_q      = 96'd0;
reg [63:0] ptp_rel_q      = 64'd0;
reg        ptp_tod_step_q = 1'b0;
always @(posedge clk) begin
    ptp_tod_q      <= ptp_sync_ts_tod;
    ptp_rel_q      <= ptp_sync_ts_rel;
    ptp_tod_step_q <= ptp_sync_ts_tod_step;
end
wire [47:0] core_ptp_tod_sec = ptp_tod_q[95:48];
wire [31:0] core_ptp_tod_ns  = ptp_tod_q[47:16];
// THE PRODUCT BUILD (SYNSUS_PRODUCT; fpga/Makefile PRODUCT=1, docs/product_build.md)
// leaves out what only measures: every latency stamp (the probe header's stamps
// in the payload, decide_ts / landed_ts / last_frag_ts / last_ctrl_ts in the
// verdict record, the doorbell FIFO behind t_db, synsus_probe) and
// port 0's host path (synsus_rx_demux drops every frame that is not Synsus's). The
// stamps are cut where they leave the dataplane - into the payload, the record
// and the CSR - so synthesis removes every register and RAM that only fed them;
// the register map, the record layout and the protocol stay as they are, and the
// fields read 0. Without the define this build is the research build, unchanged.
`ifdef SYNSUS_PRODUCT
localparam P_STAMPS = 0;
`else
localparam P_STAMPS = 1;
`endif
// The latency probes' clock: {sec[15:0], ns[31:0]} of the ToD, and the ns of
// the relative clock (the base the MAC's frame timestamps are in).
wire [47:0] probe_tod    = {ptp_tod_q[63:48], ptp_tod_q[47:16]};
wire [31:0] probe_rel_ns = ptp_rel_q[47:16];
wire [31:0] tx_ctrl_ns;
wire [47:0] buf_tx_tod;
wire [31:0] buf_tx_db, buf_tx_issue;            // the slot's ts_db and ts_issue, stamps
wire        probe_rx_valid, synsus_cpl_pulse;
wire [7:0]  probe_rx_node;
wire [31:0] probe_rx_ns;
wire [31:0] probe_rx_pipe;
wire [31:0] tx_mac_ns;
wire [8*32-1:0] rx_mac_ns, rx_ladder_ns;

wire        core_tx_start_pulse;   // the whole transmit interface from the core
wire [63:0] core_tx_round_id;
wire [31:0] core_tx_run_id;
wire        core_tx_pay_open;      // the transmit cutoff, as a level
wire        core_tx_pay_pre_open;  // fragments before our control frame (rev107)
wire        core_ack_open;         // round cur - D still counting (control frame mid-round)
wire        core_rx_accepted;
wire [31:0] core_rx_run_id;
wire [7:0]  core_rx_sound_set;
wire        core_commit_valid;
wire [63:0] core_commit_round_id;
wire [7:0]  core_commit_set;
wire [7:0]  core_commit_used_set;
wire [31:0] core_commit_last_ctrl;
// Nothing upstream reports PTP lock yet; see the note above.
wire        core_ptp_time_valid = 1'b1;
// For the registers.
wire        core_activate_taken, core_timing_armed, core_config_excludes_self;
wire [7:0]  core_cur_membership;
wire [3:0]  core_halt_reason;
wire [63:0] core_halt_round_id, core_round_count, core_commit_count;
wire [7:0]  core_halt_witness, core_halt_membership, core_halt_sound_set, core_halt_prev_sound_set;
wire [31:0] core_halt_count, core_time_fault_count;
wire [63:0] core_halt_self_ack;
wire        core_running;
wire [23:0] csr_watchdog_rounds;
wire        csr_watchdog_kick, core_watchdog_fired;
wire        core_event_valid;
wire [1:0]  core_event_kind;
wire [7:0]  core_event_reason, core_event_set, core_event_witness, core_event_used_set;
wire [63:0] core_event_round_id, core_event_row;
wire [31:0] core_event_run_id;

// THE ACK VECTOR WE SEND, and the one every peer's must equal (docs/count_ack.md
// section 13). Entry k is
//     0 (bottom)              k outside our sound set in force
//     count(k) + 1            k a member: its heartbeat (our control frame or its
//                             own, always counted) plus its fragments we hold
//                             (for ourselves: those we sent)
// so a member's entry is never 0, and two vectors are equal exactly when the two
// senders believe the same sound set AND hold the same counts of its members:
// the set needs no byte of its own. (With a plain 0 for "outside" a member that
// sent nothing would read like an excluded node and two different sets could
// match; the recovery rule's proof then fails, count_ack.md section 13.)
// Counts are at most 128 (LIMITS), so count + 1 fits the byte.
//
// The set is the one our evaluation of round cur - D - 1 left: that evaluation
// is at the deadline of the round before this one (deadline + settle < T,
// synsusd's derive_round), so the set does not move between the boundary and our
// control frame at x, nor before the deadline that closes the peers' control
// frames for this round; it moves at this round's evaluation, after the last
// reader. The counts are final by x - settle (synsus_presence_tracker), and the
// vector is combinational from the tracker's register and the core's, as the
// masked compare before it was: synsus_rx_engine judges a frame against the value
// on its header beat, and a register here would hand it the previous round's
// vector for a cycle after every boundary (tb_synsus_dataplane's peers, which
// answer at once, found that). The increment sits on a register-to-compare
// path beside the frame data, not after it. Two readers: the control frame
// (synsus_tx_engine) and the witness test (synsus_rx_engine).
//
// self_row is the same vector in plain counts (0 outside the set): the halt
// record's row (synsus_core, read at the evaluation edge, still under the old set).
// What is committed is the same: synsus_verdict_dma_writer zeroes the tracker's
// counts by the set the decision was taken under (o_commit_used_set), this one.
// So records and registers keep plain counts and the host is unchanged.
wire [63:0] sent_ack;
wire [63:0] self_row;
genvar sa;
generate
    for (sa = 0; sa < 8; sa = sa + 1) begin : g_sent_ack
        assign self_row[sa*8 +: 8] = pres_prev_ack[sa*8 +: 8] & {8{core_rx_sound_set[sa]}};
        assign sent_ack[sa*8 +: 8] = core_rx_sound_set[sa] ? pres_prev_ack[sa*8 +: 8] + 8'd1 : 8'd0;
    end
endgenerate

synsus_core #(
    .P_SETTLE_NS(P_PRESENT_SETTLE_NS),
    .P_NODE_MAX(P_NODE_MAX)
) core_inst (
    .clk(clk),
    .rst(rst),
    .i_enable(csr_core_enable),
    .i_reboot(csr_core_reboot),
    .i_activate_pending(csr_activate_pending),
    .o_activate_taken(core_activate_taken),
    .i_cfg_run_id(csr_cfg_run_id),
    .i_cfg_membership(csr_cfg_membership),
    .i_cfg_effective_round(csr_cfg_effective_round),

    .i_cfg_node_id(cfg_node_id),
    .i_cfg_node_count(cfg_node_count),
    .i_cfg_quorum(cfg_quorum),
    .i_cfg_round_ns(cfg_round_ns),
    .i_cfg_rounds_per_sec(cfg_rounds_per_sec),
    .i_cfg_tx_start_ns(cfg_tx_start_ns),
    .i_cfg_ctrl_deadline_ns(cfg_ctrl_deadline_ns),
    .i_cfg_pay_cutoff_ns(cfg_pay_cutoff_ns),
    .i_cfg_pay_pre_end_ns(cfg_pay_pre_end_ns),
    .i_cfg_round_offset(cfg_round_offset),
    .i_cfg_pipe_depth(pipe_depth),

    .i_ptp_tod_sec(core_ptp_tod_sec),
    .i_ptp_tod_ns(core_ptp_tod_ns),
    .i_ptp_time_valid(core_ptp_time_valid),
    .i_ptp_step(ptp_tod_step_q),

    .o_round_id(current_round_id),
    .o_round_start_pulse(round_start_pulse),
    .o_round_boundary_pulse(round_commit_pulse),
    .o_ctrl_end_pulse(core_ctrl_end_pulse),
    .o_tx_start_pulse(core_tx_start_pulse),
    .o_rx_ctrl_window(rx_ctrl_window_from_core),
    .o_rx_pay_enable(rx_pay_window_from_core),

    .o_tx_round_id(core_tx_round_id),
    .o_tx_run_id(core_tx_run_id),
    .o_tx_pay_open(core_tx_pay_open),
    .o_tx_pay_pre_open(core_tx_pay_pre_open),
    .o_ack_open(core_ack_open),

    // The filter's state, out to synsus_rx_engine. The run id changes only at a
    // round boundary, the sound set only at the evaluation (synsus_core's note on
    // these exports); synsus_rx_engine reads them combinationally.
    .o_rx_run_id(core_rx_run_id),
    .o_rx_sound_set(core_rx_sound_set),

    .i_self_ack(self_row),

    .i_rx_valid(rx_valid),
    .i_rx_node_id(rx_node_id),
    .o_rx_accepted(core_rx_accepted),

    .o_commit_valid(core_commit_valid),
    .o_commit_round_id(core_commit_round_id),
    .o_commit_set(core_commit_set),
    .o_commit_used_set(core_commit_used_set),
    .o_commit_last_ctrl_ts(core_commit_last_ctrl),
    .o_event_valid(core_event_valid),
    .o_event_kind(core_event_kind),
    .o_event_reason(core_event_reason),
    .o_event_round_id(core_event_round_id),
    .o_event_run_id(core_event_run_id),
    .o_event_set(core_event_set),
    .o_event_witness(core_event_witness),
    .o_event_used_set(core_event_used_set),
    .o_event_row(core_event_row),
    .i_cfg_watchdog_rounds(csr_watchdog_rounds),
    .i_watchdog_kick(csr_watchdog_kick),
    .o_watchdog_fired(core_watchdog_fired),

    .o_halt(system_halt),
    .o_time_fault(),

    .o_timing_armed(core_timing_armed),
    .o_config_excludes_self(core_config_excludes_self),
    .o_cur_membership(core_cur_membership),
    .o_halt_reason(core_halt_reason),
    .o_halt_round_id(core_halt_round_id),
    .o_halt_witness(core_halt_witness),
    .o_halt_membership(core_halt_membership),
    .o_halt_sound_set(core_halt_sound_set),
    .o_halt_prev_sound_set(core_halt_prev_sound_set),
    .o_halt_self_ack(core_halt_self_ack),
    .o_running(core_running),
    .o_round_count(core_round_count),
    .o_commit_count(core_commit_count),
    .o_halt_count(core_halt_count),
    .o_time_fault_count(core_time_fault_count)
);

// ==============================================================
//                          TX datapath
// ==============================================================

// synsus_proposal_dma_reader <-> synsus_proposal_buffer: reserve a slot for a read, report
// its completion, learn when slots commit (in ring order).
localparam integer PROP_SLOT_PTR_W = $clog2(RAM_BUFF_SLOT_COUNT);
wire                            proposal_resv_ready;
wire [PROP_SLOT_PTR_W-1:0]      proposal_resv_slot;
wire [RAM_ADDR_WIDTH-1:0]       proposal_resv_addr;
wire                            proposal_resv;
wire [31:0]                     proposal_resv_db, proposal_resv_issue;
wire                            proposal_done;
wire [PROP_SLOT_PTR_W-1:0]      proposal_done_slot;
wire                            proposal_commit;
wire                            proposal_settled;
wire                            proposal_rewind;
wire                            proposal_flush;
wire                            proposal_hold;
wire [31:0]                     proposal_consumer;   // -> synsus_own_log, PROP_CONSUMER
wire [7:0]                      proposal_slot_count; // committed slots not yet gone -> synsus_own_log
wire                            proposal_head_started;
wire                            prop_idle, prop_error, prop_pending;
wire [3:0]                      prop_error_code;
wire [31:0]                     prop_fetch, prop_inflight, prop_reads, prop_read_errors;

// proposal -> synsus_tx_engine/sink
wire [RAM_SEG_DATA_WIDTH-1:0]                   proposal_buf_rd_data;   // one beat = one RAM segment
wire [RAM_SEG_BE_WIDTH-1:0]                     proposal_buf_rd_be;
wire                                            proposal_buf_rd_valid;
wire                                            proposal_buf_rd_ready;
wire                                            proposal_buf_tx_last;
wire [DMA_LEN_WIDTH-1:0]                        proposal_buf_tx_len;

// One frame per proposal slot: a 64-byte header beat followed by the slot,
// row for row. The length and the end of the payload both come from
// synsus_proposal_buffer, so this instance carries no slot geometry of its own.
// The tag on Synsus's frames: top bit clear (Corundum's own frames all have it
// set, and it ignores completions without it), the bit below set. synsus_tx_mux.
localparam [15:0] SYNSUS_TX_CPL_TAG = 1 << (TX_TAG_WIDTH-2);

wire [AXIS_IF_DATA_WIDTH-1:0] synsus_tx_tdata;
wire [AXIS_IF_KEEP_WIDTH-1:0] synsus_tx_tkeep;
wire                          synsus_tx_tvalid, synsus_tx_tready, synsus_tx_tlast;
wire [AXIS_IF_TX_USER_WIDTH-1:0] synsus_tx_tuser;

wire [31:0] tx_ctrl_frame_count, tx_pay_frame_count, tx_empty_count;
wire [31:0] tx_overrun_count;

// One of our own fragments left: synsus_presence_tracker counts it as ack[self].
wire        synsus_local_sent;
wire [63:0] synsus_local_sent_round;

synsus_tx_engine #(
    .AXIS_DATA_WIDTH(AXIS_IF_DATA_WIDTH),
    .AXIS_KEEP_WIDTH(AXIS_IF_KEEP_WIDTH),
    .AXIS_USER_WIDTH(AXIS_IF_TX_USER_WIDTH),
    .P_TX_CPL_TAG(SYNSUS_TX_CPL_TAG),
    .RAM_SEG_COUNT(RAM_SEG_COUNT),
    .RAM_SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH)
) tx_engine_inst (
    .clk(clk),
    .rst(rst),

    .i_cfg_node_id(cfg_node_id),
    .i_cfg_src_mac(cfg_src_mac),
    .i_cfg_frags_per_round(cfg_frags_per_round),
    .i_cfg_pay_gap(cfg_pay_gap),
    .i_cfg_pace_period(cfg_pace_period),
    .i_cfg_probe(cfg_probe),
    .i_ptp_tod(probe_tod),
    .o_tx_ctrl_ns(tx_ctrl_ns),

    .i_tx_start_pulse(core_tx_start_pulse),
    .i_tx_round_id(core_tx_round_id),
    .i_tx_run_id(core_tx_run_id),
    .i_tx_pay_open(core_tx_pay_open),
    .i_round_open(round_start_pulse),
    .i_tx_pay_pre_open(core_tx_pay_pre_open),
    .i_tx_ack(sent_ack),

    .i_buf_rd_data(proposal_buf_rd_data),
    .i_buf_rd_valid(proposal_buf_rd_valid),
    .o_buf_rd_ready(proposal_buf_rd_ready),
    .i_buf_tx_last(proposal_buf_tx_last),
    .i_buf_tx_tod(buf_tx_tod),
    .i_buf_tx_db(buf_tx_db),
    .i_buf_tx_issue(buf_tx_issue),

    .m_axis_tdata(synsus_tx_tdata),
    .m_axis_tkeep(synsus_tx_tkeep),
    .m_axis_tvalid(synsus_tx_tvalid),
    .m_axis_tready(synsus_tx_tready),
    .m_axis_tlast(synsus_tx_tlast),
    .m_axis_tuser(synsus_tx_tuser),

    .o_local_sent(synsus_local_sent),
    .o_local_sent_round(synsus_local_sent_round),

    .o_ctrl_frame_count(tx_ctrl_frame_count),
    .o_pay_frame_count(tx_pay_frame_count),
    .o_empty_count(tx_empty_count),
    .o_overrun_count(tx_overrun_count)
);


synsus_tx_mux #(
    .AXIS_DATA_WIDTH(AXIS_IF_DATA_WIDTH),
    .AXIS_KEEP_WIDTH(AXIS_IF_KEEP_WIDTH),
    .AXIS_ID_WIDTH(AXIS_IF_TX_ID_WIDTH),
    .AXIS_DEST_WIDTH(AXIS_IF_TX_DEST_WIDTH),
    .TX_TAG_WIDTH(TX_TAG_WIDTH),
    .AXIS_USER_WIDTH(AXIS_IF_TX_USER_WIDTH),
    .PTP_TS_WIDTH(PTP_TS_WIDTH),
    .P_SYNSUS_TAG(SYNSUS_TX_CPL_TAG)
) synsus_tx_mux_inst (
    .clk(clk),
    .rst(rst),

    .s_axis_synsus_tdata(synsus_tx_tdata),
    .s_axis_synsus_tkeep(synsus_tx_tkeep),
    .s_axis_synsus_tvalid(synsus_tx_tvalid),
    .s_axis_synsus_tready(synsus_tx_tready),
    .s_axis_synsus_tlast(synsus_tx_tlast),
    .s_axis_synsus_tuser(synsus_tx_tuser),
    .s_axis_synsus_tid({AXIS_IF_TX_ID_WIDTH{1'b0}}),
    .s_axis_synsus_tdest({AXIS_IF_TX_DEST_WIDTH{1'b0}}),

    .s_axis_dma_tdata(lane_s_tx_tdata),
    .s_axis_dma_tkeep(lane_s_tx_tkeep),
    .s_axis_dma_tvalid(lane_s_tx_tvalid),
    .s_axis_dma_tready(lane_s_tx_tready),
    .s_axis_dma_tlast(lane_s_tx_tlast),
    .s_axis_dma_tuser(lane_s_tx_tuser),
    .s_axis_dma_tid(lane_s_tx_tid),
    .s_axis_dma_tdest(lane_s_tx_tdest),

    .m_axis_tx_tdata(lane_m_tx_tdata),
    .m_axis_tx_tkeep(lane_m_tx_tkeep),
    .m_axis_tx_tvalid(lane_m_tx_tvalid),
    .m_axis_tx_tready(lane_m_tx_tready),
    .m_axis_tx_tlast(lane_m_tx_tlast),
    .m_axis_tx_tuser(lane_m_tx_tuser),
    .m_axis_tx_tid(lane_m_tx_tid),
    .m_axis_tx_tdest(lane_m_tx_tdest),

    .s_axis_tx_cpl_ts(lane_s_tx_cpl_ts),
    .s_axis_tx_cpl_tag(lane_s_tx_cpl_tag),
    .s_axis_tx_cpl_valid(lane_s_tx_cpl_valid),
    .s_axis_tx_cpl_ready(lane_s_tx_cpl_ready),

    .m_axis_tx_cpl_ts(lane_m_tx_cpl_ts),
    .m_axis_tx_cpl_tag(lane_m_tx_cpl_tag),
    .m_axis_tx_cpl_valid(lane_m_tx_cpl_valid),
    .m_axis_tx_cpl_ready(lane_m_tx_cpl_ready),

    .o_synsus_cpl_ns(synsus_cpl_ns),
    .o_synsus_cpl_pulse(synsus_cpl_pulse),

    .o_synsus_frame_count(),              // = TX_CTRL_FRAMES + TX_PAY_FRAMES
    .o_dma_frame_count(mux_dma_frames)
);


// ------------------------------------------------
//      instance of proposal DMA reader
// ------------------------------------------------
synsus_proposal_dma_reader #(
    .DMA_ADDR_WIDTH(DMA_ADDR_WIDTH),
    .DMA_LEN_WIDTH(DMA_LEN_WIDTH),
    .DMA_TAG_WIDTH(DMA_TAG_WIDTH),

    .RAM_SEL_WIDTH(RAM_SEL_WIDTH),
    .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),

    .RAM_SEL_PROP(RAM_SEL_PROP),
    .DMA_TAG_PROP(DMA_TAG_PROP),
    .PROPOSAL_SLOT_BYTES(RAM_BUFF_SLOT_BYTES),
    .PROPOSAL_SLOT_COUNT(RAM_BUFF_SLOT_COUNT),
    .MAX_INFLIGHT(P_PROP_MAX_INFLIGHT)
)
proposal_dma_reader_inst (
    .clk(clk),
    .rst(rst),

    .i_enable(csr_prop_enable),
    .i_flush(csr_prop_flush),
    .i_clear_error(csr_prop_clear_error),
    .i_ring_base(csr_prop_base),
    .i_depth_log2(csr_prop_depth_log2),
    .i_producer(csr_prop_producer),
    .i_ptp_tod(probe_tod),

    .o_idle(prop_idle),
    .o_error(prop_error),
    .o_pending(prop_pending),
    .o_error_code(prop_error_code),
    .o_fetch(prop_fetch),
    .o_inflight(prop_inflight),
    .o_reads(prop_reads),
    .o_read_errors(prop_read_errors),

    // DMA read descriptor output interface
    .m_axis_dma_read_desc_dma_addr(m_axis_data_dma_read_desc_dma_addr),
    .m_axis_dma_read_desc_ram_sel(m_axis_data_dma_read_desc_ram_sel),
    .m_axis_dma_read_desc_ram_addr(m_axis_data_dma_read_desc_ram_addr),
    .m_axis_dma_read_desc_len(m_axis_data_dma_read_desc_len),
    .m_axis_dma_read_desc_tag(m_axis_data_dma_read_desc_tag),
    .m_axis_dma_read_desc_valid(m_axis_data_dma_read_desc_valid),
    .m_axis_dma_read_desc_ready(m_axis_data_dma_read_desc_ready),

    // DMA read descriptor status input interface
    .s_axis_dma_read_desc_status_tag(s_axis_data_dma_read_desc_status_tag),
    .s_axis_dma_read_desc_status_error(s_axis_data_dma_read_desc_status_error),
    .s_axis_dma_read_desc_status_valid(s_axis_data_dma_read_desc_status_valid),

    // synsus_proposal_buffer's reader side
    .i_resv_ready(proposal_resv_ready),
    .i_resv_slot(proposal_resv_slot),
    .i_resv_addr(proposal_resv_addr),
    .o_resv(proposal_resv),
    .o_resv_db_ts(proposal_resv_db),
    .o_resv_issue_ts(proposal_resv_issue),
    .o_done(proposal_done),
    .o_done_slot(proposal_done_slot),
    .i_commit(proposal_commit),
    .i_settled(proposal_settled),
    .o_rewind(proposal_rewind),
    .o_flush(proposal_flush),
    .o_hold(proposal_hold),

    .o_consumer(proposal_consumer)
);

// -------------------------------------------------
//     instance of proposal buffer
// -------------------------------------------------
synsus_proposal_buffer #(
    .DMA_LEN_WIDTH(DMA_LEN_WIDTH),

    .RAM_SEL_WIDTH(RAM_SEL_WIDTH),
    .RAM_SEL_PROP(RAM_SEL_PROP),

    .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
    .RAM_SEG_COUNT(RAM_SEG_COUNT),
    .RAM_SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH),
    .RAM_SEG_BE_WIDTH(RAM_SEG_BE_WIDTH),
    .RAM_SEG_ADDR_WIDTH(RAM_SEG_ADDR_WIDTH),
    .RAM_PIPELINE(RAM_PIPELINE),

    .PROPOSAL_SLOT_BYTES(RAM_BUFF_SLOT_BYTES),
    .PROPOSAL_SLOT_COUNT(RAM_BUFF_SLOT_COUNT)
)
proposal_buffer_inst (
    .clk(clk),
    .rst(rst),

    // Direct DMA RAM write endpoint
    .dma_ram_wr_cmd_sel(data_dma_ram_wr_cmd_sel),
    .dma_ram_wr_cmd_be(data_dma_ram_wr_cmd_be),
    .dma_ram_wr_cmd_addr(data_dma_ram_wr_cmd_addr),
    .dma_ram_wr_cmd_data(data_dma_ram_wr_cmd_data),
    .dma_ram_wr_cmd_valid(data_dma_ram_wr_cmd_valid),
    .dma_ram_wr_cmd_ready(data_dma_ram_wr_cmd_ready),
    .dma_ram_wr_done(data_dma_ram_wr_done),

    // The reader's side
    .o_resv_ready(proposal_resv_ready),
    .o_resv_slot(proposal_resv_slot),
    .o_resv_addr(proposal_resv_addr),
    .i_resv(proposal_resv),
    .i_resv_db_ts(proposal_resv_db),
    .i_resv_issue_ts(proposal_resv_issue),
    .i_done(proposal_done),
    .i_done_slot(proposal_done_slot),
    .o_commit(proposal_commit),
    .o_settled(proposal_settled),
    .i_rewind(proposal_rewind),
    .i_flush(proposal_flush),
    .i_hold(proposal_hold),

    // Stream to synsus_tx_engine/sink
    .o_buf_rd_data(proposal_buf_rd_data),
    .o_buf_rd_be(proposal_buf_rd_be),
    .o_buf_rd_valid(proposal_buf_rd_valid),
    .i_buf_rd_ready(proposal_buf_rd_ready),
    .o_buf_tx_last(proposal_buf_tx_last),
    .o_buf_tx_len(proposal_buf_tx_len),
    .i_ptp_tod(probe_tod),
    .o_buf_tx_tod(buf_tx_tod),
    .o_buf_tx_db(buf_tx_db),
    .o_buf_tx_issue(buf_tx_issue),
    .o_buf_slot_count(proposal_slot_count),
    .o_head_started(proposal_head_started)
);

// -------------------------------------------------
//     local delivery: which ring entries each round sent
// -------------------------------------------------
// synsus_own_log (docs/local_delivery.md): own_first per round for the commit
// records, and the sent counts of the rounds a halt or leave leaves unjudged.
wire [31:0] own_commit_first;
wire [31:0] own_event_first, own_event_counts, own_next;
wire [1:0]  verdict_head_kind;
wire [7:0]  verdict_head_reason;
wire [63:0] verdict_head_round_id;
wire        verdict_hold;

synsus_own_log own_log_inst (
    .clk(clk),
    .rst(rst),
    .i_consumer(proposal_consumer),
    .i_committed(proposal_slot_count),
    .i_head_started(proposal_head_started),
    .i_round_start(round_start_pulse),
    .i_round_id(current_round_id),
    .i_cfg_pipe_depth(pipe_depth),
    .i_hold(verdict_hold),
    .i_commit_round_id(core_commit_round_id),
    .o_commit_first(own_commit_first),
    .i_event_kind(verdict_head_kind),
    .i_event_reason(verdict_head_reason),
    .i_event_round_id(verdict_head_round_id),
    .o_event_first(own_event_first),
    .o_event_counts(own_event_counts),
    .o_next(own_next)
);

// ==============================================================
//                          RX datapath
// ==============================================================
//
//   port -> synsus_rx_demux -> synsus_rx_engine -+-> synsus_core      trusted peers
//                                      +-> synsus_presence_tracker    fragment counts
//                                      +-> synsus_fragment_stage       the bytes
//                                             |
//                                             v
//                                      synsus_fragment_dma_writer -> host pages
//   synsus_core -> synsus_verdict_dma_writer -> host record
//
// synsus_rx_engine replaced consensus_rx, which used to parse the frame AND hand the
// core a run id and a round id for the core to re-check. The core now exports
// the filter's state instead and synsus_rx_engine applies it once, on the header beat:
// one arbiter, one rejection ladder, one counter per reason.
//
// Everything after synsus_rx_engine is speculative delivery (docs/speculative_delivery.md):
// a payload frame is DMA'd to the host the moment it lands, up to D rounds and a
// control period before the round is decided (round R is decided at round
// R+D's control deadline), and the decision follows as a 64-byte record
// fenced behind the pages.

synsus_rx_engine #(
    .P_MAX_PAYLOAD_BYTES(SYNSUS_FRAG_BYTES_LOCAL),  // == SYNSUS_FRAG_BYTES, checked inside
    .P_ETHERTYPE(P_ETHERNET_TYPE),
    .AXIS_DATA_WIDTH(AXIS_IF_DATA_WIDTH),
    .AXIS_KEEP_WIDTH(AXIS_IF_KEEP_WIDTH),
    .AXIS_USER_WIDTH(AXIS_IF_RX_USER_WIDTH),
    .RAM_SEG_COUNT(RAM_SEG_COUNT),
    .RAM_SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH)
) rx_engine_inst (
    .clk(clk),
    .rst(rst),

    .i_cfg_node_id(cfg_node_id),
    .i_cfg_node_count(cfg_node_count),
    .i_cfg_frags_per_round(cfg_frags_per_round),   // frag_idx past this would leave the region
    .i_cfg_pipe_depth(pipe_depth),
    .i_rx_ack_open(core_ack_open),
    .i_cfg_probe(cfg_probe),
    .i_ptp_tod(probe_tod),
    .i_rel_ns(probe_rel_ns),
    .o_probe_valid(probe_rx_valid),
    .o_probe_node(probe_rx_node),
    .o_probe_ns(probe_rx_ns),
    .o_probe_pipe(probe_rx_pipe),

    .s_axis_tdata(axis_cons_rx_tdata),
    .s_axis_tkeep(axis_cons_rx_tkeep),
    .s_axis_tvalid(axis_cons_rx_tvalid),
    .s_axis_tready(axis_cons_rx_tready),
    .s_axis_tlast(axis_cons_rx_tlast),
    .s_axis_tuser(axis_cons_rx_tuser),

    // The filter's state, straight from the core with no register in between.
    .i_rx_ctrl_window(rx_ctrl_window_from_core),
    .i_rx_pay_enable(rx_pay_window_from_core),
    .i_rx_run_id(core_rx_run_id),
    .i_rx_round_id(current_round_id),
    .i_rx_sound_set(core_rx_sound_set),
    .i_rx_self_ack(sent_ack),

    .o_rx_valid(rx_valid),
    .o_rx_node_id(rx_node_id),

    .o_pl_sof(rx_pl_sof),
    .o_pl_node_id(rx_pl_node_id),
    .o_pl_round_id(rx_pl_round_id),
    .o_pl_len(rx_pl_len),
    .o_pl_frag_idx(rx_pl_frag_idx),
    .o_pl_hdr_data(rx_pl_hdr_data),
    .o_pl_valid(rx_pl_valid),
    .o_pl_data(rx_pl_data),
    .o_pl_last(rx_pl_last),
    .i_pl_ready(rx_pl_ready),
    .o_pl_commit(rx_pl_commit),
    .o_pl_drop(rx_pl_drop),

    .o_frame_count(rx_frame_count),
    .o_accept_count(rx_accept_count),
    .o_ctrl_count(rx_ctrl_count),
    .o_foreign_seen(rx_foreign_seen),
    .o_malformed_count(rx_malformed_count),
    .o_window_drop_count(rx_window_drop_count),
    .o_ctrl_late_count(rx_ctrl_late_count),
    .o_member_drop_count(rx_member_drop_count),
    .o_sound_drop_count(rx_sound_drop_count),
    .o_run_drop_count(rx_run_drop_count),
    .o_round_drop_count(rx_round_drop_count),
    .o_ack_disagree_count(rx_ack_disagree_count),
    .o_stall_count(rx_stall_count)
);

// ---------------------------------------------------------------- staging
// A frame lands here whole - header row and payload rows - in one slot of a
// small ring, and leaves as one DMA write descriptor. The slot is not reused
// until that descriptor's completion comes back: Corundum's write engine reads
// the RAM asynchronously after accepting the descriptor.

wire                        stage_staged;      // a frame was stored, on its commit cycle
wire                        stage_head_valid;
wire [RAM_ADDR_WIDTH-1:0]   stage_head_addr;
wire [DMA_LEN_WIDTH-1:0]    stage_head_len;
wire [63:0]                 stage_head_round_id;
wire [7:0]                  stage_head_node_id;
wire [15:0]                 stage_head_frag_idx;
wire                        stage_head_pop;
wire                        stage_desc_done;

synsus_fragment_stage #(
    .AXIS_DATA_WIDTH(AXIS_IF_DATA_WIDTH),
    .DMA_LEN_WIDTH(DMA_LEN_WIDTH),
    .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
    .RAM_SEG_COUNT(RAM_SEG_COUNT),
    .RAM_SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH),
    .RAM_SEG_BE_WIDTH(RAM_SEG_BE_WIDTH),
    .RAM_SEG_ADDR_WIDTH(RAM_SEG_ADDR_WIDTH),
    .RAM_PIPELINE(RAM_PIPELINE),
    .PAY_SLOT_BYTES(RAM_BUFF_SLOT_BYTES),
    .PAY_SLOT_COUNT(P_PAY_SLOT_COUNT)
) fragment_stage_inst (
    .clk(clk),
    .rst(rst),

    .i_pl_sof(rx_pl_sof),
    .i_pl_node_id(rx_pl_node_id),
    .i_pl_round_id(rx_pl_round_id),
    .i_pl_len(rx_pl_len),
    .i_pl_frag_idx(rx_pl_frag_idx),
    .i_pl_hdr_data(rx_pl_hdr_data),
    .i_pl_valid(rx_pl_valid),
    .i_pl_data(rx_pl_data),
    .o_pl_ready(rx_pl_ready),
    .i_pl_commit(rx_pl_commit),
    .i_pl_drop(rx_pl_drop),

    .o_staged(stage_staged),

    .o_head_valid(stage_head_valid),
    .o_head_addr(stage_head_addr),
    .o_head_len(stage_head_len),
    .o_head_round_id(stage_head_round_id),
    .o_head_node_id(stage_head_node_id),
    .o_head_frag_idx(stage_head_frag_idx),
    .i_head_pop(stage_head_pop),
    .i_desc_done(stage_desc_done),

    .o_push_count(stage_push_count),
    .o_full_count(stage_full_count),
    .o_oversize_seen(stage_oversize_seen),
    .o_overlap_seen(stage_overlap_seen),
    .o_len_mismatch_seen(stage_len_mismatch_seen),

    // the data DMA's RAM read port: only pages are read through it
    // (data_dma_ram_rd_cmd_sel is always RAM_SEL_PAYLOAD and not looked at)
    .dma_ram_rd_cmd_addr(data_dma_ram_rd_cmd_addr),
    .dma_ram_rd_cmd_valid(data_dma_ram_rd_cmd_valid),
    .dma_ram_rd_cmd_ready(data_dma_ram_rd_cmd_ready),
    .dma_ram_rd_resp_data(data_dma_ram_rd_resp_data),
    .dma_ram_rd_resp_valid(data_dma_ram_rd_resp_valid),
    .dma_ram_rd_resp_ready(data_dma_ram_rd_resp_ready)
);

// ---------------------------------------------------------------- pages out
// The payload writer owns the data DMA's write side outright. Corundum's
// write engine reports its completions in issue order and never an error
// (dma_if_pcie_wr), so s_axis_data_dma_write_desc_status_error is not read:
// PAY_ERR, PRES_ERR and PRES_ERR_MISS read 0, and so does FAULT bit 6 (a
// completion for no live tag). Until rev110p a failed page was withdrawn from
// the record's present_set (docs/simplify.md, batch 2).

synsus_fragment_dma_writer #(
    .DMA_ADDR_WIDTH(DMA_ADDR_WIDTH),
    .DMA_LEN_WIDTH(DMA_LEN_WIDTH),
    .DMA_TAG_WIDTH(DMA_TAG_WIDTH),
    .RAM_SEL_WIDTH(RAM_SEL_WIDTH),
    .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
    .P_RAM_SEL(RAM_SEL_PAYLOAD),
    .P_PAGE_SHIFT($clog2(RAM_BUFF_SLOT_BYTES)),
    .P_REGION_SHIFT_MAX(P_REGION_SHIFT_MAX),
    .P_HOST_DEPTH_LOG2_MAX(P_HOST_DEPTH_LOG2_MAX),
    .TAG_COUNT(P_DMA_TAG_COUNT),
    .TAG_BASE(DMA_TAG_PAY_BASE),
    .UNIT_COUNT(P_ROUND_DEPTH)
) fragment_dma_writer_inst (
    .clk(clk),
    .rst(rst),

    .i_enable(csr_pay_enable),
    .i_ring_base(csr_payload_base),
    .i_cfg_node_count(cfg_node_count),
    .i_cfg_region_shift(cfg_region_shift),
    .i_cfg_depth_log2(cfg_pay_depth_log2),
    .i_ptp_tod(probe_tod),

    .i_head_valid(stage_head_valid),
    .i_head_addr(stage_head_addr),
    .i_head_len(stage_head_len),
    .i_head_round_id(stage_head_round_id),
    .i_head_node_id(stage_head_node_id),
    .i_head_frag_idx(stage_head_frag_idx),
    .o_head_pop(stage_head_pop),

    .o_desc_done(stage_desc_done),

    .o_unit_idle(pay_unit_idle),
    .i_q_round(verdict_q_round_id),
    .o_q_landed_ts(verdict_q_landed),

    .m_axis_dma_write_desc_dma_addr(m_axis_data_dma_write_desc_dma_addr),
    .m_axis_dma_write_desc_ram_sel(m_axis_data_dma_write_desc_ram_sel),
    .m_axis_dma_write_desc_ram_addr(m_axis_data_dma_write_desc_ram_addr),
    .m_axis_dma_write_desc_len(m_axis_data_dma_write_desc_len),
    .m_axis_dma_write_desc_tag(m_axis_data_dma_write_desc_tag),
    .m_axis_dma_write_desc_valid(m_axis_data_dma_write_desc_valid),
    .m_axis_dma_write_desc_ready(m_axis_data_dma_write_desc_ready),

    .s_axis_dma_write_desc_status_tag(s_axis_data_dma_write_desc_status_tag),
    .s_axis_dma_write_desc_status_valid(s_axis_data_dma_write_desc_status_valid),

    .o_desc_count(pay_desc_count),
    .o_cpl_count(pay_cpl_count),
    .o_starve_count(pay_starve_count),
    .o_high_water(pay_high_water)
);

// ---------------------------------------------------------------- presence
wire [63:0]  verdict_q_round_id;
wire [31:0]  verdict_q_last_frag, verdict_q_landed;
wire         verdict_q_hit;
wire [7:0]   verdict_q_present;
wire [127:0] verdict_q_frag_count;

synsus_presence_tracker #(
    .P_ROUND_DEPTH(P_ROUND_DEPTH),
    .P_NODE_MAX(P_NODE_MAX),
    .P_MAX_FRAGS(1 << (P_REGION_SHIFT_MAX - $clog2(RAM_BUFF_SLOT_BYTES)))
) presence_tracker_inst (
    .clk(clk),
    .rst(rst),

    .i_cfg_node_id(cfg_node_id),
    .i_cfg_node_count(cfg_node_count),
    .i_cfg_pipe_depth(pipe_depth),
    .i_ack_open(core_ack_open),

    // Pure timing, not the protocol-gated boundary: the round a node is
    // activated in has to be open too, and that boundary is the one on which
    // the core leaves S_WAIT_ACTIVATE.
    .i_open(round_start_pulse),
    .i_open_round_id(current_round_id),

    .i_local_sent(synsus_local_sent),
    .i_local_round_id(synsus_local_sent_round),

    .i_pl_sof(rx_pl_sof),
    .i_pl_node_id(rx_pl_node_id),
    .i_pl_round_id(rx_pl_round_id),
    .i_pl_frag_idx(rx_pl_frag_idx),
    .i_pl_commit(stage_staged),      // stored, not merely received

    .o_prev_ack(pres_prev_ack),

    .i_qb_round_id(verdict_q_round_id),
    .o_qb_hit(verdict_q_hit),
    .o_qb_present(verdict_q_present),
    .o_qb_frag_count(verdict_q_frag_count),
    .o_qb_last_frag_ts(verdict_q_last_frag),
    .i_ptp_tod(probe_tod),

    .o_late_count(pres_late_count)
);

// ---------------------------------------------------------------- verdict
// The verdict writer owns the control DMA's write side: see the port list for
// why the record goes there and not on the data DMA with the pages.

synsus_verdict_dma_writer #(
    .DMA_ADDR_WIDTH(DMA_ADDR_WIDTH),
    .DMA_LEN_WIDTH(DMA_LEN_WIDTH),
    .DMA_TAG_WIDTH(DMA_TAG_WIDTH),
    .RAM_SEL_WIDTH(RAM_SEL_WIDTH),
    .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
    .RAM_SEG_COUNT(RAM_SEG_COUNT),
    .RAM_SEG_DATA_WIDTH(RAM_SEG_DATA_WIDTH),
    .RAM_SEG_ADDR_WIDTH(RAM_SEG_ADDR_WIDTH),
    .P_RAM_SEL(RAM_SEL_VERDICT),
    .P_TAG(DMA_TAG_VERDICT),
    .UNIT_COUNT(P_ROUND_DEPTH),
    .P_HOST_DEPTH_LOG2(P_VERDICT_DEPTH_LOG2),
    .P_STAMPS(P_STAMPS)
) verdict_dma_writer_inst (
    .clk(clk),
    .rst(rst),

    .i_enable(csr_ver_enable),
    .i_ring_base(csr_verdict_base),
    .i_cfg_node_id(cfg_node_id),
    .i_cfg_node_count(cfg_node_count),
    .i_ptp_tod(probe_tod),

    .i_commit_valid(core_commit_valid),
    .i_commit_round_id(core_commit_round_id),
    .i_commit_set(core_commit_set),
    .i_commit_used_set(core_commit_used_set),
    .i_commit_last_ctrl_ts(P_STAMPS ? core_commit_last_ctrl : 32'd0),
    .i_event_valid(core_event_valid),
    .i_event_kind(core_event_kind),
    .i_event_reason(core_event_reason),
    .i_event_round_id(core_event_round_id),
    .i_event_run_id(core_event_run_id),
    .i_event_set(core_event_set),
    .i_event_witness(core_event_witness),
    .i_event_used_set(core_event_used_set),
    .i_event_row(core_event_row),
    .i_run_id(core_tx_run_id),
    .i_commit_own_first(own_commit_first),
    .i_event_own_first(own_event_first),
    .i_event_own_counts(own_event_counts),
    .o_head_kind(verdict_head_kind),
    .o_head_reason(verdict_head_reason),
    .o_head_round_id(verdict_head_round_id),
    .o_hold(verdict_hold),

    .i_unit_idle(pay_unit_idle),

    .o_q_round_id(verdict_q_round_id),
    .i_q_hit(verdict_q_hit),
    .i_q_present(verdict_q_present),
    .i_q_frag_count(verdict_q_frag_count),
    .i_q_last_frag_ts(P_STAMPS ? verdict_q_last_frag : 32'd0),
    .i_q_landed_ts(P_STAMPS ? verdict_q_landed : 32'd0),

    .m_axis_dma_write_desc_dma_addr(m_axis_ctrl_dma_write_desc_dma_addr),
    .m_axis_dma_write_desc_ram_sel(m_axis_ctrl_dma_write_desc_ram_sel),
    .m_axis_dma_write_desc_ram_addr(m_axis_ctrl_dma_write_desc_ram_addr),
    .m_axis_dma_write_desc_len(m_axis_ctrl_dma_write_desc_len),
    .m_axis_dma_write_desc_tag(m_axis_ctrl_dma_write_desc_tag),
    .m_axis_dma_write_desc_valid(m_axis_ctrl_dma_write_desc_valid),
    .m_axis_dma_write_desc_ready(m_axis_ctrl_dma_write_desc_ready),

    .s_axis_dma_write_desc_status_valid(s_axis_ctrl_dma_write_desc_status_valid),   // (tag, error: see the writer, rev111)

    // the control DMA's RAM read port: the record register answers it
    .dma_ram_rd_cmd_addr(ctrl_dma_ram_rd_cmd_addr),
    .dma_ram_rd_cmd_valid(ctrl_dma_ram_rd_cmd_valid),
    .dma_ram_rd_cmd_ready(ctrl_dma_ram_rd_cmd_ready),
    .dma_ram_rd_resp_data(ctrl_dma_ram_rd_resp_data),
    .dma_ram_rd_resp_valid(ctrl_dma_ram_rd_resp_valid),
    .dma_ram_rd_resp_ready(ctrl_dma_ram_rd_resp_ready),

    .o_seq(verdict_seq),
    .o_record_count(verdict_record_count),
    .o_overflow_count(verdict_overflow_count),
    .o_stale_count(verdict_stale_count)
);

// ---------------------------------------------------------------- immediates
// Neither writer uses the immediate field: the bytes always come from RAM.
assign m_axis_data_dma_write_desc_imm      = {DMA_IMM_WIDTH{1'b0}};
assign m_axis_data_dma_write_desc_imm_en   = 1'b0;
assign m_axis_ctrl_dma_write_desc_imm      = {DMA_IMM_WIDTH{1'b0}};
assign m_axis_ctrl_dma_write_desc_imm_en   = 1'b0;


// The receive counterpart of synsus_tx_mux: it takes Synsus's own frames out of the
// interface's receive stream and passes EVERYTHING ELSE straight to the host.
//
// This replaced consensus_rx_splitter, which recognised a second ethertype
// (0x88B6) as a second "application" and dropped everything it did not know.
// Since that second output was wired here, to m_axis_if_rx - the host path - a
// plain ping to this interface was discarded at the app boundary with no back
// pressure and no counter moving. There is one Synsus ethertype; the rest of the
// world belongs to the host.
synsus_rx_demux #(
    .AXIS_IF_DATA_WIDTH(AXIS_IF_DATA_WIDTH),
    .AXIS_IF_KEEP_WIDTH(AXIS_IF_KEEP_WIDTH),
    .AXIS_IF_RX_USER_WIDTH(AXIS_IF_RX_USER_WIDTH),
    .AXIS_IF_RX_ID_WIDTH(AXIS_IF_RX_ID_WIDTH),
    .AXIS_IF_RX_DEST_WIDTH(AXIS_IF_RX_DEST_WIDTH),
    .P_SYNSUS_ETHERTYPE(SYNSUS_ETHERTYPE_PARAM),
    .P_HOST_PATH(P_STAMPS)          // the product build: port 0 carries Synsus only
) synsus_rx_demux_inst (
    .clk(clk),
    .rst(rst),

    .s_axis_rx_tdata(lane_s_rx_tdata),
    .s_axis_rx_tkeep(lane_s_rx_tkeep),
    .s_axis_rx_tvalid(lane_s_rx_tvalid),
    .s_axis_rx_tready(lane_s_rx_tready),
    .s_axis_rx_tlast(lane_s_rx_tlast),
    .s_axis_rx_tid(lane_s_rx_tid),
    .s_axis_rx_tdest(lane_s_rx_tdest),
    .s_axis_rx_tuser(lane_s_rx_tuser),

    .m_axis_synsus_tdata(axis_cons_rx_tdata),
    .m_axis_synsus_tkeep(axis_cons_rx_tkeep),
    .m_axis_synsus_tvalid(axis_cons_rx_tvalid),
    .m_axis_synsus_tready(axis_cons_rx_tready),
    .m_axis_synsus_tlast(axis_cons_rx_tlast),
    .m_axis_synsus_tid(axis_cons_rx_tid),
    .m_axis_synsus_tdest(axis_cons_rx_tdest),
    .m_axis_synsus_tuser(axis_cons_rx_tuser),

    .m_axis_dma_tdata(lane_m_rx_tdata),
    .m_axis_dma_tkeep(lane_m_rx_tkeep),
    .m_axis_dma_tvalid(lane_m_rx_tvalid),
    .m_axis_dma_tready(lane_m_rx_tready),
    .m_axis_dma_tlast(lane_m_rx_tlast),
    .m_axis_dma_tid(lane_m_rx_tid),
    .m_axis_dma_tdest(lane_m_rx_tdest),
    .m_axis_dma_tuser(lane_m_rx_tuser),

    .o_synsus_frame_count(),              // = RX_FRAMES
    .o_dma_frame_count(rxdmx_dma_frames),
    .o_host_drop_count()               // not in the register map; the host's own counters show the loss
);

// ==============================================================
//                          Registers
// ==============================================================
// synsus_csr holds every register the host can see and decodes the bus once; its
// header is the map. Settings go down to the modules below as csr_* wires,
// their state comes back up as the i_* inputs here.
wire        csr_core_enable, csr_core_reboot, csr_activate_pending;
// the cluster and the round (0x040), to every module that used to be built with them
wire [7:0]  cfg_node_id, cfg_node_count, cfg_frags_per_round;
wire        cfg_probe_reg;
wire        cfg_probe = P_STAMPS && cfg_probe_reg;   // the product build never stamps a payload
// D, 1..3 (synsus_csr clamps a write).
wire [1:0]  cfg_pipe_depth;
wire [1:0]  pipe_depth = cfg_pipe_depth;
wire [3:0]  cfg_quorum;
wire [47:0] cfg_src_mac;
wire [31:0] cfg_round_ns, cfg_rounds_per_sec, cfg_tx_start_ns, cfg_ctrl_deadline_ns, cfg_pay_cutoff_ns;
wire [31:0] cfg_pay_pre_end_ns;
wire [63:0] cfg_round_offset;
wire [15:0] cfg_pace_period, cfg_pay_gap;
wire [4:0]  cfg_region_shift, cfg_pay_depth_log2;
wire [31:0] csr_cfg_run_id;
wire [7:0]  csr_cfg_membership;
wire [63:0] csr_cfg_effective_round;
wire        csr_prop_enable, csr_prop_flush, csr_prop_clear_error;
wire [4:0]  csr_prop_depth_log2;
wire [63:0] csr_prop_base;
wire [31:0] csr_prop_producer;
wire        csr_pay_enable, csr_ver_enable;
wire [63:0] csr_payload_base, csr_verdict_base;

// DLV_STATUS's two bytes.
wire [7:0]  csr_unit_idle  = pay_unit_idle;
wire [7:0]  csr_high_water = pay_high_water;

// Events a correct design never produces, one FAULT bit each (synsus_csr's
// header lists them). The modules keep one sticky flag each (rev111; counts
// until rev110p): the benches count the events from the modules' own pulses.
// ---------------------------------------------------------------- probes
// Where the last control frames were in time, per peer, for synsusctl to turn
// into Corundum-tx / fabric / Corundum-rx latencies.
generate if (P_STAMPS) begin : g_probe
synsus_probe #(.P_NODE_MAX(P_NODE_MAX)) probe_inst (
    .clk(clk),
    .rst(rst),
    .i_tod_ns(probe_tod[31:0]),
    .i_rel_ns(probe_rel_ns),
    .i_tx_ctrl_ns(tx_ctrl_ns),
    .i_cpl_pulse(synsus_cpl_pulse),
    .i_cpl_ns(synsus_cpl_ns),
    .i_rx_valid(probe_rx_valid),
    .i_rx_node(probe_rx_node),
    .i_rx_ns(probe_rx_ns),
    .i_rx_pipe(probe_rx_pipe),
    .o_tx_ctrl_ns(),
    .o_tx_mac_ns(tx_mac_ns),
    .o_rx_mac_ns(rx_mac_ns),
    .o_rx_ladder_ns(rx_ladder_ns)
);
end else begin : g_no_probe
assign tx_mac_ns = 0;
assign rx_mac_ns = 0;
assign rx_ladder_ns = 0;
end endgenerate

wire [7:0]  csr_fault = {1'b0,
                         1'b0,                      // (pay stray: Corundum returns only our tags, rev111)
                         stage_len_mismatch_seen,
                         stage_overlap_seen,
                         stage_oversize_seen,
                         1'b0,                      // (tx oversize: a fragment is a page, rev111)
                         1'b0,                      // (tx length mismatch: likewise)
                         rx_foreign_seen};

synsus_csr #(
    .REG_ADDR_WIDTH(REG_ADDR_WIDTH),
    .REG_DATA_WIDTH(REG_DATA_WIDTH),
    .REG_STRB_WIDTH(REG_STRB_WIDTH),
    .P_NODE_ID(P_NODE_ID),
    .P_NODE_COUNT(P_NODE_COUNT),
    .P_QUORUM(P_QUORUM),
    .P_SRC_MAC(P_SRC_MAC),
    .P_ROUND_NS(P_SLOT_DURATION_NS),
    .P_ROUNDS_PER_SEC(1_000_000_000 / P_SLOT_DURATION_NS),
    .P_TX_START_NS(P_TX_START_NS),
    .P_CTRL_DEADLINE_NS(P_CTRL_DEADLINE_NS),
    .P_PAY_CUTOFF_NS(P_PAY_CUTOFF_NS),
    .P_PACE_PERIOD_CYCLES(P_PACE_PERIOD_CYCLES),
    .P_PAY_GAP_CYCLES(P_PAY_GAP_CYCLES),
    .P_FRAGS_PER_ROUND(P_FRAGS_PER_ROUND),
    .P_SETTLE_NS(P_PRESENT_SETTLE_NS),
    .P_CLK_MHZ(SYS_CLK_MHZ),
    .P_LINE_RATE_GBPS(P_LINE_RATE_GBPS),
    .P_PAY_SLOT_COUNT(P_PAY_SLOT_COUNT),
    .P_PROP_SLOT_COUNT(RAM_BUFF_SLOT_COUNT),
    .P_PAGE_SHIFT($clog2(RAM_BUFF_SLOT_BYTES)),
    .P_REGION_SHIFT_MAX(P_REGION_SHIFT_MAX),
    .P_HOST_DEPTH_LOG2_MAX(P_HOST_DEPTH_LOG2_MAX),
    .P_REGION_SHIFT(P_REGION_SHIFT),
    .P_HOST_DEPTH_LOG2(P_HOST_DEPTH_LOG2),
    .P_VERDICT_DEPTH_LOG2(P_VERDICT_DEPTH_LOG2),
    .P_PAGE_BYTES(RAM_BUFF_SLOT_BYTES),
    .P_NODE_MAX(P_NODE_MAX)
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

    .i_fault(csr_fault),

    .o_cfg_node_id(cfg_node_id),
    .o_cfg_node_count(cfg_node_count),
    .o_cfg_quorum(cfg_quorum),
    .o_cfg_src_mac(cfg_src_mac),
    .o_cfg_round_ns(cfg_round_ns),
    .o_cfg_rounds_per_sec(cfg_rounds_per_sec),
    .o_cfg_tx_start_ns(cfg_tx_start_ns),
    .o_cfg_ctrl_deadline_ns(cfg_ctrl_deadline_ns),
    .o_cfg_pay_cutoff_ns(cfg_pay_cutoff_ns),
    .o_cfg_pay_pre_end_ns(cfg_pay_pre_end_ns),
    .o_cfg_round_offset(cfg_round_offset),
    .o_cfg_pace_period(cfg_pace_period),
    .o_cfg_region_shift(cfg_region_shift),
    .o_cfg_pay_depth_log2(cfg_pay_depth_log2),
    .o_cfg_pay_gap(cfg_pay_gap),
    .o_cfg_frags_per_round(cfg_frags_per_round),
    .o_cfg_probe(cfg_probe_reg),
    .o_cfg_pipe_depth(cfg_pipe_depth),

    .o_core_enable(csr_core_enable),
    .o_core_reboot(csr_core_reboot),
    .o_activate_pending(csr_activate_pending),
    .i_activate_taken(core_activate_taken),
    .o_cfg_run_id(csr_cfg_run_id),
    .o_cfg_membership(csr_cfg_membership),
    .o_cfg_effective_round(csr_cfg_effective_round),
    .i_halt(system_halt),
    .i_timing_armed(core_timing_armed),
    .i_ptp_time_valid(core_ptp_time_valid),
    .i_config_excludes_self(core_config_excludes_self),
    .i_round_id(current_round_id),
    .i_cur_run_id(core_rx_run_id),
    .i_cur_sound_set(core_rx_sound_set),
    .i_cur_membership(core_cur_membership),
    .i_halt_reason(core_halt_reason),
    .i_halt_round_id(core_halt_round_id),
    .i_halt_witness(core_halt_witness),
    .i_halt_membership(core_halt_membership),
    .i_halt_sound_set(core_halt_sound_set),
    .i_halt_prev_sound_set(core_halt_prev_sound_set),
    .i_halt_self_ack(core_halt_self_ack),
    .i_core_running(core_running),
    .o_cfg_watchdog_rounds(csr_watchdog_rounds),
    .o_watchdog_kick(csr_watchdog_kick),
    .i_watchdog_fired(core_watchdog_fired),
    .i_round_count(core_round_count),
    .i_commit_count(core_commit_count),
    .i_halt_count(core_halt_count),
    .i_time_fault_count(core_time_fault_count),

    .o_prop_enable(csr_prop_enable),
    .o_prop_flush(csr_prop_flush),
    .o_prop_clear_error(csr_prop_clear_error),
    .o_prop_depth_log2(csr_prop_depth_log2),
    .o_prop_base(csr_prop_base),
    .o_prop_producer(csr_prop_producer),
    .i_prop_idle(prop_idle),
    .i_prop_error(prop_error),
    .i_prop_pending(prop_pending),
    .i_prop_error_code(prop_error_code),
    .i_prop_consumer(proposal_consumer),
    .i_prop_fetch(prop_fetch),
    .i_prop_inflight(prop_inflight),
    .i_prop_next(own_next),
    .i_prop_reads(prop_reads),
    .i_prop_read_errors(prop_read_errors),

    .o_pay_enable(csr_pay_enable),
    .o_ver_enable(csr_ver_enable),
    .o_payload_base(csr_payload_base),
    .o_verdict_base(csr_verdict_base),
    .i_unit_idle(csr_unit_idle),
    .i_tag_high_water(csr_high_water),
    .i_verdict_seq(verdict_seq),

    .i_tx_ctrl_frames(tx_ctrl_frame_count),
    .i_tx_pay_frames(tx_pay_frame_count),
    .i_tx_empty(tx_empty_count),
    .i_tx_overrun(tx_overrun_count),
    .i_tx_missed(tx_overrun_count),     // the same condition (synsus_tx_engine)
    .i_tx_host_frames(mux_dma_frames),

    .i_rx_frames(rx_frame_count),
    .i_rx_accept(rx_accept_count),
    .i_rx_ctrl(rx_ctrl_count),
    .i_rx_malformed(rx_malformed_count),
    .i_rx_ctrl_late(rx_ctrl_late_count),
    .i_rx_window_drop(rx_window_drop_count),
    .i_rx_member_drop(rx_member_drop_count),
    .i_rx_sound_drop(rx_sound_drop_count),
    .i_rx_run_drop(rx_run_drop_count),
    .i_rx_round_drop(rx_round_drop_count),
    .i_rx_stall(rx_stall_count),
    .i_rx_host_frames(rxdmx_dma_frames),
    .i_rx_ack_disagree(rx_ack_disagree_count),

    .i_stage_push(stage_push_count),
    .i_stage_full(stage_full_count),
    .i_pay_desc(pay_desc_count),
    .i_pay_cpl(pay_cpl_count),
    .i_pay_err(32'd0),
    .i_pay_starve(pay_starve_count),
    .i_pres_late(pres_late_count),
    .i_pres_err(32'd0),
    .i_pres_err_miss(32'd0),
    .i_verdict_records(verdict_record_count),
    .i_verdict_err(32'd0),               // (Corundum never reports a write error, rev111)
    .i_verdict_overflow(verdict_overflow_count),
    .i_verdict_stale(verdict_stale_count),

    .i_tx_ctrl_ns(tx_ctrl_ns),
    .i_tx_mac_ns(tx_mac_ns),
    .i_rx_mac_ns(rx_mac_ns),
    .i_rx_ladder_ns(rx_ladder_ns)
);

endmodule
