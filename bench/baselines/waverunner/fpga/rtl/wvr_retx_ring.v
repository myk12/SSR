`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * wvr_retx_ring - Waverunner's retransmission buffer (paper, 4.4, Figure 3
 * step 5), between the packet generator and the TX mux.
 *
 * "The buffer, placed between our packet generator and the TX Mux, holds all
 * recently sent packets. ... When a retransmission request arrives at the
 * retransmission buffer, instead of writing it into the buffer, the control
 * logic triggers a retransmission of all packets currently in the buffer.
 * The retransmission is finished when all the packets in the buffer have
 * been transmitted. During the retransmission, incoming packets continue to
 * be written to the tail of the buffer. The buffer is 256 KB."
 *
 * So every APPEND the generator builds is written whole into the buffer
 * (store and forward) and sent from it; a send pointer follows the tail.
 * i_retx moves the send pointer back to the oldest packet held, at the next
 * packet boundary, and sending simply continues from there to the tail. A
 * request that arrives while a retransmission is still running is not
 * queued (the one running sends everything anyway).
 *
 * The buffer is circular: the oldest packet is overwritten when it is full.
 * It never overwrites a packet that has not been sent yet (the generator
 * waits). All packets of a run are APPENDs of the same length,
 * i_frame_beats; i_slots = floor(4096 / i_frame_beats) of them fit (the host
 * computes it). Each slot remembers its packet's log index, so the core can
 * tell a request for an entry no longer held (o_oldest_index) - the case the
 * paper hands to software recovery.
 *
 * SIZE (2026-11-07, E14's buffer study): BEATS is a build option
 * (fpga/Makefile RETX_KB, the paper's 256 by default; WVR_REG_RETX_BEATS tells
 * the host). 256 KiB is 8 URAMs side by side; 4 MiB is 128, a cascade 16 deep,
 * whose read path needs pipeline registers to close timing at 250 MHz. So the
 * sender reads through a fixed pipeline (two address registers, the array's
 * own register, RD_PIPE more that Vivado absorbs into the cascade) into a 16-beat
 * FIFO, and issues a read only with a credit for a FIFO place: the output
 * then never stalls the pipeline, and a packet goes out at full rate once its
 * first beat is through (RD_PIPE + 3 cycles, 28 ns, against rev 4's one).
 * The same code builds every size. The write side gets two register stages for
 * the same reason (address and data fan out to every URAM of the cascade).
 */

module wvr_retx_ring #
(
    parameter integer BEATS   = 4096,                    // 64-byte beats: 4096 = 256 KiB
    parameter integer ADDR_W  = $clog2(BEATS),
    parameter integer SLOT_W  = $clog2(BEATS / 3 + 1),   // the smallest APPEND is 3 beats (4096: 1365, 11 bits)
    parameter integer RD_PIPE = 4                        // read pipeline registers after the array's own
)
(
    input  wire                 clk,
    input  wire                 rst,
    input  wire                 i_clear,           // empty it (disabled, nothing in flight)
    input  wire [5:0]           i_frame_beats,
    input  wire [SLOT_W-1:0]    i_slots,

    // ---- the packet generator: one APPEND, beat by beat
    input  wire                 i_wr_valid,
    output wire                 o_wr_ready,
    input  wire [511:0]         i_wr_data,
    input  wire                 i_wr_last,
    input  wire [47:0]          i_wr_index,        // the entry's index, with the last beat

    // ---- to the TX engine
    output reg                  o_tx_valid = 1'b0,
    input  wire                 i_tx_ready,
    output reg  [511:0]         o_tx_data = 512'd0,
    output reg                  o_tx_last = 1'b0,

    // ---- retransmission
    input  wire                 i_retx,
    output wire                 o_wrapped,         // the oldest packet has been overwritten at least once
    output wire [47:0]          o_oldest_index,
    output reg  [31:0]          o_retx_count = 32'd0,     // retransmissions started
    output reg  [31:0]          o_sent_count = 32'd0      // packets sent, retransmissions included
);

(* ram_style = "ultra" *) reg [511:0] mem [0:BEATS-1];
reg [47:0]  idx_mem [0:(1<<SLOT_W)-1];

reg [31:0]       tail_reg = 32'd0, snd_reg = 32'd0;     // packets written / read out of the array
reg [SLOT_W:0]   held_reg = {(SLOT_W+1){1'b0}};          // packets held, at most i_slots
reg [SLOT_W-1:0] tail_slot_reg = {SLOT_W{1'b0}}, snd_slot_reg = {SLOT_W{1'b0}};
reg [5:0]        wbeat_reg = 6'd0;
reg              wrapped_reg = 1'b0;

wire [SLOT_W-1:0] next_tail_slot = (tail_slot_reg + 1'b1 == i_slots) ? {SLOT_W{1'b0}} : tail_slot_reg + 1'b1;
wire [SLOT_W-1:0] next_snd_slot  = (snd_slot_reg + 1'b1 == i_slots) ? {SLOT_W{1'b0}} : snd_slot_reg + 1'b1;
wire [SLOT_W:0]   tail_slot_x    = {1'b0, tail_slot_reg};
wire [SLOT_W-1:0] oldest_slot    = (tail_slot_x >= held_reg) ? (tail_slot_x - held_reg)
                                                             : (tail_slot_x + {1'b0, i_slots} - held_reg);

// Registered (rev 4, timing: the compare fed the generator's read enables
// through the request-source mux), with one slot of margin: a ready a cycle
// old is then still true of the ring (tail grows by at most one a cycle,
// snd never shrinks), so the generator never writes over an unsent packet.
// (snd counts a packet once its last beat's address is issued; the array is
// read three cycles later, and a write reaches it three cycles after wr_fire,
// which comes a cycle after wr_ready saw the new snd: the read is first.)
reg wr_ready_reg = 1'b0;
assign o_wr_ready = wr_ready_reg;
wire wr_fire = i_wr_valid && o_wr_ready;
wire [ADDR_W-1:0] wr_addr = tail_slot_reg * i_frame_beats + wbeat_reg;

// Two register stages: the first holds the computed address (out of a DSP if
// Vivado puts the multiply-add there), the second fans out to every URAM and
// is replicated, a copy for every 4 of the 16 cascade heads (an OOC run of
// 4 MiB with one stage: 3.2 ns of the 4 ns were the route from one address
// register to the cascades, spread over several clock regions).
reg              mw_en = 1'b0;
(* max_fanout = 4 *) reg mw_en2 = 1'b0;
reg [ADDR_W-1:0] mw_addr = {ADDR_W{1'b0}};
(* max_fanout = 4 *) reg [ADDR_W-1:0] mw_addr2 = {ADDR_W{1'b0}};
reg [511:0]      mw_data = 512'd0, mw_data2 = 512'd0;
always @(posedge clk) begin
    mw_en    <= wr_fire;
    mw_addr  <= wr_addr;
    mw_data  <= i_wr_data;
    mw_en2   <= mw_en;
    mw_addr2 <= mw_addr;
    mw_data2 <= mw_data;
    if (mw_en2) mem[mw_addr2] <= mw_data2;
end

// the oldest packet's index, three cycles behind (only compared, never raced;
// a slot address register and an output register for a deep idx_mem)
reg [SLOT_W-1:0] oldest_slot_q = {SLOT_W{1'b0}};
reg [47:0] oldest_index_m = 48'd0, oldest_index_reg = 48'd0;
always @(posedge clk) begin
    oldest_slot_q    <= oldest_slot;
    oldest_index_m   <= idx_mem[oldest_slot_q];
    oldest_index_reg <= oldest_index_m;
end
assign o_oldest_index = oldest_index_reg;
assign o_wrapped      = wrapped_reg;

// ---- reading: one packet at a time, from the send pointer, into the pipeline
localparam integer FIFO_LOG2 = 4;                      // 16 beats > the pipeline's RD_PIPE + 3
localparam [FIFO_LOG2:0] FIFO_N = 1 << FIFO_LOG2;

reg              rd_active_reg = 1'b0;
reg [5:0]        rbeat_reg = 6'd0;
reg [ADDR_W-1:0] rbase_reg = {ADDR_W{1'b0}};
reg              retx_pend_reg = 1'b0;
reg              retx_run_reg  = 1'b0;     // a retransmission has not reached the tail yet
reg [FIFO_LOG2:0] owed_reg = {(FIFO_LOG2+1){1'b0}};    // beats issued and not yet out of the FIFO

wire issue = rd_active_reg && owed_reg != FIFO_N;
wire rlast = (rbeat_reg == i_frame_beats - 6'd1);

// the pipeline: address -> its fan-out copy -> the array's register -> RD_PIPE registers -> FIFO.
// Data registers without reset or enable (absorbed into the URAMs); the
// valid / last bits beside them are cleared with the ring.
reg [ADDR_W-1:0] ra_q = {ADDR_W{1'b0}};
(* max_fanout = 4 *) reg [ADDR_W-1:0] ra_q2 = {ADDR_W{1'b0}};
reg [511:0]      rd_m = 512'd0;
reg [511:0]      rd_p [0:RD_PIPE-1];
reg [RD_PIPE+2:0] v_sh = {(RD_PIPE+3){1'b0}}, l_sh = {(RD_PIPE+3){1'b0}};
integer i;
always @(posedge clk) begin
    ra_q    <= rbase_reg + rbeat_reg;
    ra_q2   <= ra_q;                       // the address's own fan-out stage (see the write side)
    rd_m    <= mem[ra_q2];
    rd_p[0] <= rd_m;
    for (i = 1; i < RD_PIPE; i = i + 1) rd_p[i] <= rd_p[i-1];
end
wire [511:0] pipe_data  = rd_p[RD_PIPE-1];
wire         pipe_valid = v_sh[RD_PIPE+2];
wire         pipe_last  = l_sh[RD_PIPE+2];

// the FIFO (distributed RAM) and the output register
reg [512:0]        fifo [0:(1<<FIFO_LOG2)-1];
reg [FIFO_LOG2:0]  fw_reg = {(FIFO_LOG2+1){1'b0}}, fr_reg = {(FIFO_LOG2+1){1'b0}};
wire               fifo_any = fw_reg != fr_reg;
wire               pop = fifo_any && (!o_tx_valid || i_tx_ready);
always @(posedge clk) if (pipe_valid) fifo[fw_reg[FIFO_LOG2-1:0]] <= {pipe_last, pipe_data};

always @(posedge clk) begin
    wr_ready_reg <= (tail_reg - snd_reg) < {{(32-SLOT_W){1'b0}}, i_slots} - 32'd1;
    // ---- the writer
    if (wr_fire) begin
        if (i_wr_last) begin
            idx_mem[tail_slot_reg] <= i_wr_index;
            tail_reg      <= tail_reg + 32'd1;
            tail_slot_reg <= next_tail_slot;
            wbeat_reg     <= 6'd0;
            if (held_reg == {1'b0, i_slots}) wrapped_reg <= 1'b1;
            else                             held_reg <= held_reg + 1'b1;
        end else
            wbeat_reg <= wbeat_reg + 6'd1;
    end

    // ---- the reader: issue one beat's address a cycle while there is a credit
    v_sh <= {v_sh[RD_PIPE+1:0], issue};
    l_sh <= {l_sh[RD_PIPE+1:0], issue && rlast};
    if (issue) begin
        if (rlast) begin
            rd_active_reg <= 1'b0;
            snd_reg       <= snd_reg + 32'd1;
            snd_slot_reg  <= next_snd_slot;
        end else
            rbeat_reg <= rbeat_reg + 6'd1;
    end
    owed_reg <= owed_reg + issue - pop;
    if (pipe_valid) fw_reg <= fw_reg + 1'b1;

    // ---- the output
    if (!o_tx_valid || i_tx_ready) begin
        o_tx_valid <= fifo_any;
        if (fifo_any) begin
            {o_tx_last, o_tx_data} <= fifo[fr_reg[FIFO_LOG2-1:0]];
            fr_reg <= fr_reg + 1'b1;
            if (fifo[fr_reg[FIFO_LOG2-1:0]][512]) o_sent_count <= o_sent_count + 32'd1;
        end
    end

    if (i_retx && !retx_pend_reg && !retx_run_reg)
        retx_pend_reg <= 1'b1;
    if (retx_run_reg && !rd_active_reg && snd_reg == tail_reg)
        retx_run_reg <= 1'b0;
    if (!rd_active_reg) begin
        if (retx_pend_reg) begin
            // back to the oldest packet held; reading goes on from there
            // (the packets already in the pipeline and the FIFO go out first, whole)
            snd_slot_reg  <= oldest_slot;
            snd_reg       <= tail_reg - {{(31-SLOT_W){1'b0}}, held_reg};
            retx_pend_reg <= 1'b0;
            retx_run_reg  <= 1'b1;
            o_retx_count  <= o_retx_count + 32'd1;
        end else if (snd_reg != tail_reg) begin
            rd_active_reg <= 1'b1;
            rbeat_reg     <= 6'd0;
            rbase_reg     <= snd_slot_reg * i_frame_beats;
        end
    end

    if (i_clear || rst) begin
        tail_reg      <= 32'd0;
        snd_reg       <= 32'd0;
        held_reg      <= {(SLOT_W+1){1'b0}};
        tail_slot_reg <= {SLOT_W{1'b0}};
        snd_slot_reg  <= {SLOT_W{1'b0}};
        wbeat_reg     <= 6'd0;
        wrapped_reg   <= 1'b0;
        rd_active_reg <= 1'b0;
        retx_pend_reg <= 1'b0;
        retx_run_reg  <= 1'b0;
        o_tx_valid    <= 1'b0;
        wr_ready_reg  <= 1'b0;
        v_sh          <= {(RD_PIPE+3){1'b0}};
        l_sh          <= {(RD_PIPE+3){1'b0}};
        owed_reg      <= {(FIFO_LOG2+1){1'b0}};
        fw_reg        <= {(FIFO_LOG2+1){1'b0}};
        fr_reg        <= {(FIFO_LOG2+1){1'b0}};
    end
    if (rst) begin
        o_retx_count <= 32'd0;
        o_sent_count <= 32'd0;
    end
end

endmodule

`resetall
