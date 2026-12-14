`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_rx_demux - takes Synsus's own frames out of the interface's receive stream.
 *
 * THE COUNTERPART OF synsus_tx_mux
 *   synsus_tx_mux  merges this node's frames INTO the interface transmit stream.
 *   synsus_rx_demux splits this node's frames OUT of the interface receive stream.
 *
 *       synsus_tx_mux    {Synsus, host} ──► port
 *       synsus_rx_demux   port ──► {Synsus, host}
 *
 *   The two are the only places Synsus touches the interface's own datapath, and
 *   the naming is deliberate: anything else in this tree called a "splitter" or
 *   a "mux" should be one of these two.
 *
 * ONE ETHERTYPE, AND EVERYTHING ELSE IS SOMEONE ELSE'S
 *   A frame whose ethertype is SYNSUS_ETHERTYPE (0x88B5) is consumed here and
 *   handed to synsus_rx_engine. EVERY other frame - ARP, ICMP, TCP, a neighbour's
 *   LLDP, anything - passes through to the host untouched: the correct default
 *   for an mqnic application, and one fewer thing that has to be configured for
 *   the port to behave like a NIC.
 *
 * THE ROUTE IS A PROPERTY OF THE FRAME, NOT OF THE BEAT
 *   Byte 12 of a header is an ethertype; byte 12 of a payload row is payload.
 *   Classifying every beat independently is right exactly once per frame and
 *   wrong for every beat after it, so the route is decided on the first beat
 *   and held to tlast. A Synsus fragment is 16 beats (1 KiB); 15 of them depend
 *   on this latch.
 *
 * NO REGISTERS ON SYNSUS'S PATH
 *   Synsus's frames pass combinationally. A register here would add a cycle to
 *   the receive path for no benefit - synsus_rx_engine is the thing that has to
 *   decide quickly, and it wants the header as early as it can get it.
 *
 * NOTHING HOLDS THE STREAM UP
 *   Upstream of this module sit Corundum's interface rx_fifo (128 KiB, store and
 *   forward; it back-pressures) and, before that, the port's clock-crossing
 *   FIFO (2 KiB; once it is full every arriving frame is marked bad and
 *   dropped). If a host path slower than the wire (one receive queue, one
 *   core, PCIe) could stop this stream, Synsus's frames behind a host frame
 *   would wait in the rx_fifo (up to 10.5 us at 100 Gb/s) and, once both FIFOs
 *   were full, be dropped with everything else. So neither side may push back:
 *   synsus_rx_engine never does (it is always ready), and the host side has its
 *   own frame FIFO (P_HOST_FIFO_BYTES) that DROPS a frame that does not fit.
 *   s_axis_rx_tready is 1, the rx_fifo always drains at the bus rate (128 Gb/s,
 *   more than the wire), and a slow host loses host frames only - what a NIC
 *   port shared by Synsus and the host must do. The cost is one store-and-
 *   forward of each HOST frame. Frames larger than the FIFO are dropped too
 *   (16 KiB holds a 9000-B jumbo frame).
 */

module synsus_rx_demux #(
    parameter integer AXIS_IF_DATA_WIDTH    = 512,
    parameter integer AXIS_IF_KEEP_WIDTH    = AXIS_IF_DATA_WIDTH/8,
    parameter integer AXIS_IF_RX_USER_WIDTH = 49,
    parameter integer AXIS_IF_RX_ID_WIDTH   = 8,
    parameter integer AXIS_IF_RX_DEST_WIDTH = 9,

    // Where the ethertype sits in a frame. 12 for plain Ethernet; a VLAN tag
    // would move it, which is why it is a parameter and not a 12.
    parameter integer P_ETHERTYPE_OFFSET_BYTES = 12,

    // The host side's drop-when-full frame FIFO, bytes (see THE HOST NEVER HOLDS SYNSUS UP).
    parameter integer P_HOST_FIFO_BYTES = 16384,
    // 0: no host path. Every frame that is not Synsus's is dropped here (still
    // counted as a host frame), and the host FIFO is not built.
    parameter integer P_HOST_PATH = 1
) (
    input  wire                                     clk,
    input  wire                                     rst,

    // ---- from the interface's receive path -------------------------------
    input  wire [AXIS_IF_DATA_WIDTH-1:0]            s_axis_rx_tdata,
    input  wire [AXIS_IF_KEEP_WIDTH-1:0]            s_axis_rx_tkeep,
    input  wire                                     s_axis_rx_tvalid,
    output wire                                     s_axis_rx_tready,     // 1: see NOTHING HOLDS THE STREAM UP
    input  wire                                     s_axis_rx_tlast,
    input  wire [AXIS_IF_RX_ID_WIDTH-1:0]           s_axis_rx_tid,
    input  wire [AXIS_IF_RX_DEST_WIDTH-1:0]         s_axis_rx_tdest,
    input  wire [AXIS_IF_RX_USER_WIDTH-1:0]         s_axis_rx_tuser,

    // ---- Synsus's own frames, to synsus_rx_engine ----------------------------------
    output reg  [AXIS_IF_DATA_WIDTH-1:0]            m_axis_synsus_tdata,
    output reg  [AXIS_IF_KEEP_WIDTH-1:0]            m_axis_synsus_tkeep,
    output reg                                      m_axis_synsus_tvalid,     // no ready: synsus_rx_engine takes every beat
    output reg                                      m_axis_synsus_tlast,
    output reg  [AXIS_IF_RX_USER_WIDTH-1:0]         m_axis_synsus_tuser,

    // ---- everything else, to the host (through the drop-when-full FIFO) ----
    output wire [AXIS_IF_DATA_WIDTH-1:0]            m_axis_dma_tdata,
    output wire [AXIS_IF_KEEP_WIDTH-1:0]            m_axis_dma_tkeep,
    output wire                                     m_axis_dma_tvalid,
    input  wire                                     m_axis_dma_tready,
    output wire                                     m_axis_dma_tlast,
    output wire [AXIS_IF_RX_ID_WIDTH-1:0]           m_axis_dma_tid,
    output wire [AXIS_IF_RX_DEST_WIDTH-1:0]         m_axis_dma_tdest,
    output wire [AXIS_IF_RX_USER_WIDTH-1:0]         m_axis_dma_tuser,

    // ---- counters ---------------------------------------------------------
    output wire [31:0]                              o_dma_frame_count     // host frames taken (dropped ones included)
);

`include "synsus_packet.vh"

// ---------------------------------------------------------------- classify
// The ethertype is big-endian on the wire and byte 0 sits in tdata[7:0], so the
// two bytes come out swapped relative to the parameter.
wire [15:0] beat_ethertype = s_axis_rx_tdata[P_ETHERTYPE_OFFSET_BYTES*8 +: 16];
wire        is_synsus_first   = (beat_ethertype == {SYNSUS_ETHERTYPE[7:0], SYNSUS_ETHERTYPE[15:8]});

// Which way this beat would go IF it were a first beat.
wire route_synsus_first = s_axis_rx_tvalid && is_synsus_first;

// ---------------------------------------------------------------- hold to tlast
reg frame_active_reg = 1'b0;
reg frame_is_synsus_reg = 1'b0;

wire route_synsus = frame_active_reg ? frame_is_synsus_reg : route_synsus_first;

wire beat_fire  = s_axis_rx_tvalid && s_axis_rx_tready;
wire frame_done = beat_fire && s_axis_rx_tlast;

reg [31:0] dma_frame_count_reg = 32'd0;

assign o_dma_frame_count = dma_frame_count_reg;

always @(posedge clk) begin
    if (rst) begin
        frame_active_reg    <= 1'b0;
        frame_is_synsus_reg    <= 1'b0;
        dma_frame_count_reg <= 32'd0;
    end else begin
        if (beat_fire) begin
            if (s_axis_rx_tlast) begin
                frame_active_reg <= 1'b0;
            end else begin
                // Latched on the first beat only. A mid-frame beat must never
                // be allowed to re-decide where the rest of the frame goes.
                if (!frame_active_reg) frame_is_synsus_reg <= route_synsus_first;
                frame_active_reg <= 1'b1;
            end
        end

        // Counted at tlast, so a frame is counted once and only when it has
        // actually been taken.
        if (frame_done && !route_synsus) dma_frame_count_reg <= dma_frame_count_reg + 32'd1;
    end
end

// ---------------------------------------------------------------- steer
reg host_tvalid;

assign s_axis_rx_tready = 1'b1;

always @(*) begin
    m_axis_synsus_tdata  = s_axis_rx_tdata;
    m_axis_synsus_tkeep  = s_axis_rx_tkeep;
    m_axis_synsus_tlast  = s_axis_rx_tlast;
    m_axis_synsus_tuser  = s_axis_rx_tuser;

    // Only the chosen side sees tvalid; driving both would hand every frame to
    // both consumers.
    m_axis_synsus_tvalid = s_axis_rx_tvalid &&  route_synsus;
    host_tvalid          = s_axis_rx_tvalid && !route_synsus;
end

// ---------------------------------------------------------------- the host's FIFO
wire host_overflow;   // one cycle per host frame dropped whole (tb_synsus_rx_demux counts it)

generate if (!P_HOST_PATH) begin : g_no_host
assign host_overflow     = host_tvalid && s_axis_rx_tlast;   // a host frame, dropped whole
assign m_axis_dma_tdata  = {AXIS_IF_DATA_WIDTH{1'b0}};
assign m_axis_dma_tkeep  = {AXIS_IF_KEEP_WIDTH{1'b0}};
assign m_axis_dma_tvalid = 1'b0;
assign m_axis_dma_tlast  = 1'b0;
assign m_axis_dma_tid    = {AXIS_IF_RX_ID_WIDTH{1'b0}};
assign m_axis_dma_tdest  = {AXIS_IF_RX_DEST_WIDTH{1'b0}};
assign m_axis_dma_tuser  = {AXIS_IF_RX_USER_WIDTH{1'b0}};
end else begin : g_host
axis_fifo #(
    .DEPTH(P_HOST_FIFO_BYTES),
    .DATA_WIDTH(AXIS_IF_DATA_WIDTH),
    .KEEP_ENABLE(1),
    .KEEP_WIDTH(AXIS_IF_KEEP_WIDTH),
    .LAST_ENABLE(1),
    .ID_ENABLE(1),
    .ID_WIDTH(AXIS_IF_RX_ID_WIDTH),
    .DEST_ENABLE(1),
    .DEST_WIDTH(AXIS_IF_RX_DEST_WIDTH),
    .USER_ENABLE(1),
    .USER_WIDTH(AXIS_IF_RX_USER_WIDTH),
    .RAM_PIPELINE(1),
    .FRAME_FIFO(1),
    .DROP_OVERSIZE_FRAME(1),
    .DROP_BAD_FRAME(0),            // Corundum's rx_fifo upstream has dropped bad frames already
    .DROP_WHEN_FULL(1)
) host_fifo_inst (
    .clk(clk),
    .rst(rst),
    .s_axis_tdata(s_axis_rx_tdata),
    .s_axis_tkeep(s_axis_rx_tkeep),
    .s_axis_tvalid(host_tvalid),
    .s_axis_tready(),              // 1: DROP_WHEN_FULL
    .s_axis_tlast(s_axis_rx_tlast),
    .s_axis_tid(s_axis_rx_tid),
    .s_axis_tdest(s_axis_rx_tdest),
    .s_axis_tuser(s_axis_rx_tuser),
    .m_axis_tdata(m_axis_dma_tdata),
    .m_axis_tkeep(m_axis_dma_tkeep),
    .m_axis_tvalid(m_axis_dma_tvalid),
    .m_axis_tready(m_axis_dma_tready),
    .m_axis_tlast(m_axis_dma_tlast),
    .m_axis_tid(m_axis_dma_tid),
    .m_axis_tdest(m_axis_dma_tdest),
    .m_axis_tuser(m_axis_dma_tuser),
    .pause_req(1'b0),
    .pause_ack(),
    .status_depth(),
    .status_depth_commit(),
    .status_overflow(host_overflow),
    .status_bad_frame(),
    .status_good_frame()
);
end endgenerate


endmodule

`resetall
