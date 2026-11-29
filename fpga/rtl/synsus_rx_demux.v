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
 *   A frame whose ethertype is P_SYNSUS_ETHERTYPE (0x88B5) is consumed here and
 *   handed to synsus_rx_engine. EVERY other frame - ARP, ICMP, TCP, a neighbour's
 *   LLDP, anything - passes through to the host untouched.
 *
 *   This replaces consensus_rx_splitter, which recognised a second ethertype
 *   (0x88B6) for a second application and DROPPED everything it did not
 *   recognise. Since the "second application" output was in fact wired straight
 *   to m_axis_if_rx - the host path - the effect was that a plain ping to this
 *   interface was silently discarded at the app boundary, with tready held high
 *   so nothing back-pressured and no counter moved anywhere. Passing unknown
 *   traffic through is both the correct default for an mqnic application and one
 *   fewer thing that has to be configured for the port to behave like a NIC.
 *
 * THE ROUTE IS A PROPERTY OF THE FRAME, NOT OF THE BEAT
 *   Byte 12 of a header is an ethertype; byte 12 of a payload row is payload.
 *   Classifying every beat independently is right exactly once per frame and
 *   wrong for every beat after it: a multi-beat Synsus frame had its header
 *   delivered to the consensus app and its payload routed elsewhere. The route
 *   is decided on the first beat and held to tlast.
 *
 *   That bug went unnoticed for a long time because the old consensus_rx parsed
 *   a single-beat frame, so there was never a second beat to misroute. With
 *   fragmentation a frame is 16 beats (1 KiB), so 15 of them depend on this latch.
 *
 * NO REGISTERS ON Synsus'S PATH
 *   Synsus's frames pass combinationally, tready included. A register here would add
 *   a cycle to the receive path for no benefit - synsus_rx_engine is the thing that
 *   has to decide quickly, and it wants the header as early as it can get it.
 *
 * THE HOST NEVER HOLDS SYNSUS UP (2026-10-16)
 *   Upstream of this module sit Corundum's interface rx_fifo (128 KiB, store and
 *   forward, DROP_WHEN_FULL=0: it back-pressures) and, before that, the port's
 *   clock-crossing FIFO (2 KiB, MARK_WHEN_FULL: once it is full every arriving
 *   frame is marked bad and dropped). Until this date the host side's tready came
 *   straight back here, so a host path slower than the wire (line-rate cross
 *   traffic to this port: one RX queue, one core, PCIe) stopped the stream at a
 *   host frame: Synsus's frames behind it waited in the rx_fifo (up to 128 KiB = 10.5
 *   us at 100 Gb/s) and, once both FIFOs were full, were dropped with everything
 *   else. Node 0 halted with Synsus idle while the switch's Synsus queue lost nothing
 *   (docs/xtraffic.md 4.1). Now the host side has its own frame FIFO
 *   (P_HOST_FIFO_BYTES) that DROPS a frame that does not fit instead of pushing
 *   back: s_axis_rx_tready no longer depends on the host at all, the rx_fifo
 *   always drains at the bus rate (128 Gb/s, more than the wire), and a slow host
 *   loses host frames only - what a NIC port shared by Synsus and the host must do.
 *   The cost is one store-and-forward of each HOST frame. Frames larger than the
 *   FIFO are dropped too (16 KiB holds a 9000-B jumbo frame).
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

    // Keep equal to synsus_rx_engine's P_ETHERTYPE and synsus_packet.vh's SYNSUS_ETHERTYPE.
    parameter [15:0]  P_SYNSUS_ETHERTYPE = 16'h88B5,

    // The host side's drop-when-full frame FIFO, bytes (see THE HOST NEVER HOLDS SYNSUS UP).
    parameter integer P_HOST_FIFO_BYTES = 16384,
    // 0 in the product build (synsus_dataplane SYNSUS_PRODUCT): the two-port rule puts
    // only Synsus on this port, so every other frame is dropped here, counted as a
    // host frame and a host drop, and the FIFO (9 RAMB36: its beat is 643 bits)
    // is not built. tready still never depends on the host.
    parameter integer P_HOST_PATH = 1
) (
    input  wire                                     clk,
    input  wire                                     rst,

    // ---- from the interface's receive path -------------------------------
    input  wire [AXIS_IF_DATA_WIDTH-1:0]            s_axis_rx_tdata,
    input  wire [AXIS_IF_KEEP_WIDTH-1:0]            s_axis_rx_tkeep,
    input  wire                                     s_axis_rx_tvalid,
    output reg                                      s_axis_rx_tready,
    input  wire                                     s_axis_rx_tlast,
    input  wire [AXIS_IF_RX_ID_WIDTH-1:0]           s_axis_rx_tid,
    input  wire [AXIS_IF_RX_DEST_WIDTH-1:0]         s_axis_rx_tdest,
    input  wire [AXIS_IF_RX_USER_WIDTH-1:0]         s_axis_rx_tuser,

    // ---- Synsus's own frames, to synsus_rx_engine ----------------------------------
    output reg  [AXIS_IF_DATA_WIDTH-1:0]            m_axis_synsus_tdata,
    output reg  [AXIS_IF_KEEP_WIDTH-1:0]            m_axis_synsus_tkeep,
    output reg                                      m_axis_synsus_tvalid,
    input  wire                                     m_axis_synsus_tready,
    output reg                                      m_axis_synsus_tlast,
    output reg  [AXIS_IF_RX_ID_WIDTH-1:0]           m_axis_synsus_tid,
    output reg  [AXIS_IF_RX_DEST_WIDTH-1:0]         m_axis_synsus_tdest,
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
    output wire [31:0]                              o_synsus_frame_count,
    output wire [31:0]                              o_dma_frame_count,    // host frames taken (dropped ones included)
    output wire [31:0]                              o_host_drop_count     // host frames the FIFO dropped
);

// ---------------------------------------------------------------- classify
// The ethertype is big-endian on the wire and byte 0 sits in tdata[7:0], so the
// two bytes come out swapped relative to the parameter.
wire [15:0] beat_ethertype = s_axis_rx_tdata[P_ETHERTYPE_OFFSET_BYTES*8 +: 16];
wire        is_synsus_first   = (beat_ethertype == {P_SYNSUS_ETHERTYPE[7:0], P_SYNSUS_ETHERTYPE[15:8]});

// Which way this beat would go IF it were a first beat.
wire route_synsus_first = s_axis_rx_tvalid && is_synsus_first;

// ---------------------------------------------------------------- hold to tlast
reg frame_active_reg = 1'b0;
reg frame_is_synsus_reg = 1'b0;

wire route_synsus = frame_active_reg ? frame_is_synsus_reg : route_synsus_first;

wire beat_fire  = s_axis_rx_tvalid && s_axis_rx_tready;
wire frame_done = beat_fire && s_axis_rx_tlast;

reg [31:0] synsus_frame_count_reg = 32'd0;
reg [31:0] dma_frame_count_reg = 32'd0;

assign o_synsus_frame_count = synsus_frame_count_reg;
assign o_dma_frame_count = dma_frame_count_reg;

always @(posedge clk) begin
    if (rst) begin
        frame_active_reg    <= 1'b0;
        frame_is_synsus_reg    <= 1'b0;
        synsus_frame_count_reg <= 32'd0;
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
        if (frame_done) begin
            if (route_synsus) synsus_frame_count_reg <= synsus_frame_count_reg + 32'd1;
            else           dma_frame_count_reg <= dma_frame_count_reg + 32'd1;
        end
    end
end

// ---------------------------------------------------------------- steer
reg host_tvalid;
wire host_tready;

always @(*) begin
    m_axis_synsus_tdata  = s_axis_rx_tdata;
    m_axis_synsus_tkeep  = s_axis_rx_tkeep;
    m_axis_synsus_tlast  = s_axis_rx_tlast;
    m_axis_synsus_tid    = s_axis_rx_tid;
    m_axis_synsus_tdest  = s_axis_rx_tdest;
    m_axis_synsus_tuser  = s_axis_rx_tuser;

    // Only the chosen side sees tvalid, and tready comes back from that same
    // side. Driving both valids and OR-ing the readys would hand every frame to
    // both consumers, which is how the old module lost payload beats.
    // host_tready is 1 always (DROP_WHEN_FULL): only Synsus's own side can stall the stream.
    m_axis_synsus_tvalid = s_axis_rx_tvalid &&  route_synsus;
    host_tvalid       = s_axis_rx_tvalid && !route_synsus;
    s_axis_rx_tready  = route_synsus ? m_axis_synsus_tready : host_tready;
end

// ---------------------------------------------------------------- the host's FIFO
wire host_overflow;
reg [31:0] host_drop_count_reg = 32'd0;
assign o_host_drop_count = host_drop_count_reg;
always @(posedge clk) begin
    if (rst) host_drop_count_reg <= 32'd0;
    else if (host_overflow) host_drop_count_reg <= host_drop_count_reg + 32'd1;
end

generate if (!P_HOST_PATH) begin : g_no_host
assign host_tready       = 1'b1;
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
    .s_axis_tready(host_tready),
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
