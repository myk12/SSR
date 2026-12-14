`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_tx_mux - merges the Synsus transmit stream into the interface's transmit
 * stream, and keeps the Synsus frames' completions out of the NIC's books.
 *
 * THREE THINGS IT MUST GET RIGHT
 *
 *   1. A source keeps the output from its first beat to its tlast. Selecting
 *      per beat would interleave two frames on the wire.
 *   2. Only the granted source sees ready. A ready shared by both would accept
 *      a beat from the source that was not selected, and that beat would vanish.
 *   3. A Synsus frame's completion does not reach the interface. Corundum's
 *      transmit path returns one completion per frame, carrying the tag the
 *      sender put in tuser[TX_TAG_WIDTH:1]; the interface matches it against
 *      its transmit descriptor table to time-stamp and retire a descriptor. A
 *      Synsus frame has no descriptor - the application injected it, the host
 *      did not post it - so its completion would retire one that was never
 *      posted and corrupt the transmit completion queue the driver reads. The
 *      completion comes back an unpredictable number of cycles later and
 *      nothing else about it names the sender, so frames are told apart by
 *      their tag.
 *
 * WHICH TAG IS OURS
 *   Corundum's tx_engine puts {1, descriptor index} in the tag: the TOP bit is
 *   set on every host frame, and a completion is only acted on if its top bit
 *   is set (tx_engine.v, "tx_cpl_tag[TX_TAG_WIDTH-1]"). So the top bit is the
 *   one bit Synsus must NOT use: a host completion would otherwise be taken
 *   for Synsus's, swallowed, and the descriptor table would stop draining.
 *   Synsus frames carry P_SYNSUS_TAG = 0x4000 with bit 0 telling the kind (1:
 *   the control frame): top bit clear (Corundum would ignore the completion
 *   even if it leaked through), the bit below it set (a host tag never has
 *   it: the index is 5 bits). A completion is Synsus's if its tag matches
 *   P_SYNSUS_TAG in every bit but bit 0.
 *
 * THE CONTROL FRAME'S TIMESTAMP IS KEPT
 *   The completion also carries the PTP transmit timestamp of the frame: the
 *   hardware's own measurement of when this node actually transmitted. For our
 *   control frame its ns go to synsus_probe (TX_MAC_TOD), which splits a
 *   control frame's hop into the sender's NIC, the fabric and the receiver's
 *   NIC; a fragment's would not belong to that hop.
 */

module synsus_tx_mux #(
    parameter integer AXIS_DATA_WIDTH = 512,
    parameter integer AXIS_KEEP_WIDTH = AXIS_DATA_WIDTH/8,
    parameter integer AXIS_ID_WIDTH   = 13,
    parameter integer AXIS_DEST_WIDTH = 4,
    parameter integer TX_TAG_WIDTH    = 16,
    parameter integer AXIS_USER_WIDTH = TX_TAG_WIDTH + 1,
    parameter integer PTP_TS_WIDTH    = 48,

    // The tag Synsus's own frames carry; a completion with exactly this tag is
    // Synsus's. See WHICH TAG IS OURS above: top bit clear, the bit below it
    // set, bit 0 clear (it carries the kind).
    parameter [15:0]  P_SYNSUS_TAG       = 16'h4000
) (
    input  wire                            clk,
    input  wire                            rst,

    // ---- Synsus frames, from synsus_tx_engine -------------------------------------
    input  wire [AXIS_DATA_WIDTH-1:0]      s_axis_synsus_tdata,
    input  wire [AXIS_KEEP_WIDTH-1:0]      s_axis_synsus_tkeep,
    input  wire                            s_axis_synsus_tvalid,
    output wire                            s_axis_synsus_tready,
    input  wire                            s_axis_synsus_tlast,
    input  wire [AXIS_USER_WIDTH-1:0]      s_axis_synsus_tuser,
    input  wire [AXIS_ID_WIDTH-1:0]        s_axis_synsus_tid,
    input  wire [AXIS_DEST_WIDTH-1:0]      s_axis_synsus_tdest,

    // ---- host frames, from the interface's DMA path ----------------------
    input  wire [AXIS_DATA_WIDTH-1:0]      s_axis_dma_tdata,
    input  wire [AXIS_KEEP_WIDTH-1:0]      s_axis_dma_tkeep,
    input  wire                            s_axis_dma_tvalid,
    output wire                            s_axis_dma_tready,
    input  wire                            s_axis_dma_tlast,
    input  wire [AXIS_USER_WIDTH-1:0]      s_axis_dma_tuser,
    input  wire [AXIS_ID_WIDTH-1:0]        s_axis_dma_tid,
    input  wire [AXIS_DEST_WIDTH-1:0]      s_axis_dma_tdest,

    // ---- merged, towards the port ----------------------------------------
    output wire [AXIS_DATA_WIDTH-1:0]      m_axis_tx_tdata,
    output wire [AXIS_KEEP_WIDTH-1:0]      m_axis_tx_tkeep,
    output wire                            m_axis_tx_tvalid,
    input  wire                            m_axis_tx_tready,
    output wire                            m_axis_tx_tlast,
    output wire [AXIS_USER_WIDTH-1:0]      m_axis_tx_tuser,
    output wire [AXIS_ID_WIDTH-1:0]        m_axis_tx_tid,
    output wire [AXIS_DEST_WIDTH-1:0]      m_axis_tx_tdest,

    // ---- completions, from the port --------------------------------------
    input  wire [PTP_TS_WIDTH-1:0]         s_axis_tx_cpl_ts,
    input  wire [TX_TAG_WIDTH-1:0]         s_axis_tx_cpl_tag,
    input  wire                            s_axis_tx_cpl_valid,
    output wire                            s_axis_tx_cpl_ready,

    // ---- completions, towards the interface (Synsus's removed) --------------
    output wire [PTP_TS_WIDTH-1:0]         m_axis_tx_cpl_ts,
    output wire [TX_TAG_WIDTH-1:0]         m_axis_tx_cpl_tag,
    output wire                            m_axis_tx_cpl_valid,
    input  wire                            m_axis_tx_cpl_ready,

    // ---- our control frame's transmit timestamp ----------------------------
    output reg  [31:0]                     o_ctrl_cpl_ns = 32'd0,       // its ns (stamp bits 47:16)
    output reg                             o_ctrl_cpl_pulse = 1'b0,     // one cycle per control frame completion

    output wire [31:0]                     o_dma_frame_count
);

// ---------------------------------------------------------------- arbitration
localparam [1:0] SEL_NONE = 2'd0,
                 SEL_SYNSUS  = 2'd1,
                 SEL_DMA  = 2'd2;

reg [1:0]  sel_reg = SEL_NONE;
reg [31:0] dma_frame_count_reg = 32'd0;

wire out_fire = m_axis_tx_tvalid && m_axis_tx_tready;
wire out_done = out_fire && m_axis_tx_tlast;

// Synsus wins an idle mux. It is the time-critical stream: its control frame has a
// deadline at every peer and its fragments a cutoff, while a host frame has no
// deadline. This is only a tie-break at the START of a frame - a host frame
// already in flight is never interrupted, so a busy mux can still delay a
// Synsus frame by up to a host frame (synsus_tx_engine, THE CONTROL FRAME GOES
// FIRST).
always @(posedge clk) begin
    if (sel_reg == SEL_NONE) begin
        if (s_axis_synsus_tvalid)      sel_reg <= SEL_SYNSUS;
        else if (s_axis_dma_tvalid) sel_reg <= SEL_DMA;
    end else if (out_done) begin
        sel_reg <= SEL_NONE;
        if (sel_reg == SEL_DMA) dma_frame_count_reg <= dma_frame_count_reg + 32'd1;
    end

    if (rst) begin
        sel_reg             <= SEL_NONE;
        dma_frame_count_reg <= 32'd0;
    end
end

assign m_axis_tx_tdata  = (sel_reg == SEL_SYNSUS) ? s_axis_synsus_tdata  : s_axis_dma_tdata;
assign m_axis_tx_tkeep  = (sel_reg == SEL_SYNSUS) ? s_axis_synsus_tkeep  : s_axis_dma_tkeep;
assign m_axis_tx_tlast  = (sel_reg == SEL_SYNSUS) ? s_axis_synsus_tlast  : s_axis_dma_tlast;
assign m_axis_tx_tuser  = (sel_reg == SEL_SYNSUS) ? s_axis_synsus_tuser  : s_axis_dma_tuser;
assign m_axis_tx_tid    = (sel_reg == SEL_SYNSUS) ? s_axis_synsus_tid    : s_axis_dma_tid;
assign m_axis_tx_tdest  = (sel_reg == SEL_SYNSUS) ? s_axis_synsus_tdest  : s_axis_dma_tdest;

assign m_axis_tx_tvalid = (sel_reg == SEL_SYNSUS) ? s_axis_synsus_tvalid
                        : (sel_reg == SEL_DMA) ? s_axis_dma_tvalid : 1'b0;

// Only the granted source sees ready: a ready shared by both would accept a
// beat from the source that was not selected, and that beat would vanish.
assign s_axis_synsus_tready = (sel_reg == SEL_SYNSUS) && m_axis_tx_tready;
assign s_axis_dma_tready = (sel_reg == SEL_DMA) && m_axis_tx_tready;

assign o_dma_frame_count = dma_frame_count_reg;

// ---------------------------------------------------------------- completions
wire cpl_is_synsus = (s_axis_tx_cpl_tag[TX_TAG_WIDTH-1:1] == P_SYNSUS_TAG[TX_TAG_WIDTH-1:1]);
wire cpl_is_ctrl   = cpl_is_synsus && s_axis_tx_cpl_tag[0];

assign m_axis_tx_cpl_ts    = s_axis_tx_cpl_ts;
assign m_axis_tx_cpl_tag   = s_axis_tx_cpl_tag;
assign m_axis_tx_cpl_valid = s_axis_tx_cpl_valid && !cpl_is_synsus;

// A Synsus completion is always accepted immediately - there is nothing to back it
// up against, and stalling it would stall every host completion queued behind
// it. A host completion follows the interface's own ready.
assign s_axis_tx_cpl_ready = cpl_is_synsus ? 1'b1 : m_axis_tx_cpl_ready;

always @(posedge clk) begin
    o_ctrl_cpl_pulse <= s_axis_tx_cpl_valid && cpl_is_ctrl;
    if (s_axis_tx_cpl_valid && cpl_is_ctrl)
        o_ctrl_cpl_ns <= s_axis_tx_cpl_ts[16 +: 32];

    if (rst) begin
        o_ctrl_cpl_ns    <= 32'd0;
        o_ctrl_cpl_pulse <= 1'b0;
    end
end

initial begin
    if (P_SYNSUS_TAG[0] || P_SYNSUS_TAG[TX_TAG_WIDTH-1]) begin
        $error("synsus_tx_mux: P_SYNSUS_TAG (%h) must have bit 0 (the kind) and the top bit (Corundum's) clear (instance %m)", P_SYNSUS_TAG);
        $finish;
    end
end

endmodule

`resetall
