`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * scar_engine - scarHW's consensus engine (paper, Fig. 2a), round timer and
 * bootstrapper: POPUC (Algorithm 2) run back to back as POPTOB (Algorithm 4),
 * started by sync-start (Algorithm 3).
 *
 * State, as Algorithm 2 names it: the instance c (POPUCmi, B.1), the round r,
 * V (a bit per proposer, its value in the value store; a heartbeat is a bit
 * in hb and has no bytes), locked, suspect, roundLiveset (live).
 *
 *   propose (an instance starts): V = {own value, or the heartbeat when no
 *     request is pending} (Alg. 4, lines 14-17), r = 1, locked = suspect = {},
 *     live = {self}, the timer restarts, (1, V, {}) goes to every other
 *     process. This is Alg. 1's "upon start of round: send"; Alg. 2's round 0
 *     closes at once since nobody can be suspected in it (its live set is Pi).
 *   timeout (the timer reaches the round's duration): the round change,
 *     Alg. 2 lines 8-18:
 *       suspect = Pi \ live; |suspect| > t: crash (this engine stops)
 *       if self not in locked: if r > |suspect| or locked != {}: lock self
 *       elif |locked| > t: decide
 *       if r > t: decide
 *       else r = r + 1, live = {self} + locked, restart the timer,
 *            send (r, V, locked) to every process not suspected
 *     decide: the decision record to the host (S2MM), the own value leaves
 *     the pending requests if it is in V, and the next instance is proposed
 *     at once (Alg. 4, "upon decide": back to back).
 *   receive (r_j, V_j, locked_j) of instance c_j from p_j:
 *     c_j = c, r_j = r, p_j not suspected: V += V_j, locked += locked_j,
 *       live += {p_j} + locked (lines 21-24)
 *     c_j = c, r_j = r + 1: the round change now (line 20), then as above
 *     c_j = c + 1, r_j = 1: p_j has started the next instance, i.e. the
 *       round after ours: the round change now; if it decided we are in
 *       (c + 1, 1) and merge, if it did not we are an instance behind and
 *       crash (POPUCmi: "declare themselves faulty through crash when they
 *       notice they are a number of instances behind")
 *     c_j < c, or an older round, or more than one round ahead in c:
 *       discarded (line 21; "ignore messages from prior instances")
 *     anything later still: behind, crash
 *   A round change started by a message ("a round mismatch") also shortens
 *   the round it opens by ADJ_NS: "the consensus engine adjusts the round
 *   timer by not only anticipating the next round but also slightly reducing
 *   the round duration" (6.2).
 *
 * The timer measures the round in PHC nanoseconds (the NIC's clock): Alg. 2's
 * timer abstraction, restarted at every round change (no global round clock).
 * A round the timer closes starts where it expired (t0 += dur), and the next
 * instance after a decision by timeout starts at that expiry, not when the
 * record copy and the propose are done (2026-11-05): the paper's round timer is
 * a module of its own (Fig. 2a), whose restart nothing in the engine delays. A
 * round opened by a message starts when the message is looked at.
 *
 * JOIN (ours, 2026-11-05; the paper, 4.3: a process that self-quits "is not
 * (immediately) excluded from future instances, allowing it asynchronously to
 * ask for missing values (i.e., state transfer) and start reproposing once it
 * has caught up", and says no more). The others never exclude anybody: suspect
 * starts empty in every instance, so a process that comes back is expected
 * again from the next instance on. What it must do is start that instance
 * together with them. Enabled with CONTROL.join, the engine does not call
 * sync-start: it waits for a POPUC header (c_j, r_j) from a peer, takes it as
 * the peer's round r_j having begun one hop (~ADJ_NS) before it arrived, and
 * starts instance c_j + 1 when the others will: L - r_j rounds after the end of
 * that one, L the rounds of an instance with exactly one process missing (it
 * is us: 2 when t = 1, Alg. 2 line 14; 3 when t >= 2, the lock rule then needs
 * a third round, Fig. 4c). A round-1 header of c_j + 1 arriving first means
 * the estimate was late: the engine starts by it at once (the catch-up path).
 * Anything else is dropped meanwhile. The decisions it missed are the host's to
 * fetch (state transfer, scar-bench). One unit (G = 1): the pipelined
 * aggregator interleaves its units' records by count and has no rule for a
 * unit that skipped instances.
 *
 * sync-start (Alg. 3): the leader is process 0. The first request on a
 * process that has not started calls sync-start (Alg. 4, line 7): process 0
 * sends START to every process and starts; any other sends START_REQUEST to
 * process 0, which answers it with START to every process; START starts a
 * process. Process 0's START to itself is delivered locally BOOT_NS after it
 * sent the others theirs (BOOT_NS ~ the one-way latency puts the starts
 * together; 0 starts it at once). A process that has not started and gets an
 * instance 1, round 1 message starts by it (Alg. 2: a message before
 * starting is r_j = r_i + 1 = 1).
 *
 * Timing of the hardware itself: a round change waits for the previous
 * round's frames to have left (the send is part of the routine); a frame
 * being merged is never split by one (the timer is looked at between
 * frames). RX merges overlap the sending: they only write value slots not yet
 * in V, the sender only reads slots in its snapshot of V.
 */

module scar_engine #
(
    parameter integer SLOT_PTR_W = 5,
    // which replication group this engine is (scarHW pipelined, Fig. 2b: the
    // engines with one id on every NIC form one group); 0 in the vanilla build
    parameter [7:0]   GROUP = 8'd0
)
(
    input  wire                     clk,
    input  wire                     rst,
    input  wire                     i_clear,         // the enable edge: every state to its start
    input  wire                     i_enable,
    input  wire                     i_join,          // CONTROL.join: rejoin a running cluster (S_JOIN)

    input  wire [7:0]               i_node,
    input  wire [7:0]               i_count,         // N = 2t + 1, <= 8
    input  wire [31:0]              i_round_ns,
    input  wire [31:0]              i_adj_ns,
    input  wire [31:0]              i_boot_ns,
    input  wire [4:0]               i_vbeats,        // 1 .. 16
    input  wire [47:0]              i_rel,           // PHC ns (relative time)
    input  wire [47:0]              i_tod,           // PHC {sec[15:0], ns}

    // ---- the pending requests (scar_req_buffer): the oldest is proposed
    input  wire                     i_req_avail,
    input  wire [SLOT_PTR_W-1:0]    i_req_head,
    output reg                      o_req_rd_start = 1'b0,
    output wire [SLOT_PTR_W-1:0]    o_req_rd_slot,
    input  wire [511:0]             i_req_data,
    input  wire                     i_req_valid,
    output wire                     o_req_ready,
    input  wire                     i_req_last,
    output reg                      o_req_release = 1'b0,
    input  wire                     i_prop_error,
    input  wire                     i_boot,          // the application has broadcast: sync-start even without a request of ours

    // ---- frames from the parser (scar_rx_demux)
    input  wire [511:0]             s_rx_tdata,
    input  wire                     s_rx_tvalid,
    output wire                     s_rx_tready,
    input  wire                     s_rx_tlast,
    input  wire                     s_rx_tbad,

    // ---- the packet broadcaster (scar_tx): one job at a time
    output reg                      o_tx_start = 1'b0,
    output reg  [1:0]               o_tx_kind = 2'd0,
    output reg  [63:0]              o_tx_inst = 64'd0,
    output reg  [7:0]               o_tx_round = 8'd0,
    output reg  [7:0]               o_tx_values = 8'd0,
    output reg  [7:0]               o_tx_hb = 8'd0,
    output reg  [7:0]               o_tx_locked = 8'd0,
    output reg  [7:0]               o_tx_dest = 8'd0,
    input  wire                     i_tx_busy,
    input  wire                     i_tx_rd_en,      // its reads of the value store
    input  wire [6:0]               i_tx_rd_addr,
    output reg  [511:0]             o_rd_data = 512'd0,

    // ---- decision records (scar_s2mm)
    input  wire                     i_rec_room,
    output reg                      o_rec_wvalid = 1'b0,
    output reg  [511:0]             o_rec_wdata = 512'd0,
    output reg                      o_rec_wcommit = 1'b0,

    // ---- status
    output wire                     o_started,
    output wire                     o_running,
    output wire                     o_halted,
    output wire [7:0]               o_reason,
    output wire [63:0]              o_inst,
    output wire [7:0]               o_round,
    output wire [7:0]               o_values,
    output wire [7:0]               o_locked,
    output wire [7:0]               o_suspect,
    output reg  [31:0]              o_cnt_decided = 32'd0,
    output reg  [31:0]              o_cnt_late_decided = 32'd0,   // decided after round 2
    output reg  [31:0]              o_cnt_rounds = 32'd0,         // round changes
    output reg  [31:0]              o_cnt_catchups = 32'd0,       // of them by a message
    output reg  [31:0]              o_cnt_merged = 32'd0,
    output reg  [31:0]              o_cnt_discarded = 32'd0,
    output reg  [31:0]              o_cnt_proposed = 32'd0,       // instances with an own request
    output reg  [31:0]              o_cnt_heartbeats = 32'd0,     // instances with the heartbeat
    output reg  [31:0]              o_cnt_starts = 32'd0          // START frames sent
);

`include "scar_packet.vh"

function [3:0] pop8(input [7:0] x);
    pop8 = {3'd0, x[0]} + {3'd0, x[1]} + {3'd0, x[2]} + {3'd0, x[3]}
         + {3'd0, x[4]} + {3'd0, x[5]} + {3'd0, x[6]} + {3'd0, x[7]};
endfunction

function [2:0] low8(input [7:0] x);        // the lowest set bit
    low8 = x[0] ? 3'd0 : x[1] ? 3'd1 : x[2] ? 3'd2 : x[3] ? 3'd3 :
           x[4] ? 3'd4 : x[5] ? 3'd5 : x[6] ? 3'd6 : 3'd7;
endfunction

// ---------------------------------------------------------------- the value store
// Slot k (process k's value) at beats k*16 .. k*16 + 15. One write port (the
// receive merge, or the own value copied in at propose), one read port (the
// broadcaster, or the decision copy while the broadcaster is idle).
reg [511:0] store [0:127];
integer si;
initial for (si = 0; si < 128; si = si + 1) store[si] = 512'd0;
reg         st_we = 1'b0;
reg [6:0]   st_wa = 7'd0;
reg [511:0] st_wd = 512'd0;
reg         eng_rd_en = 1'b0;
reg [6:0]   eng_rd_addr = 7'd0;

always @(posedge clk) begin
    if (st_we) store[st_wa] <= st_wd;
    if (i_tx_rd_en)     o_rd_data <= store[i_tx_rd_addr];
    else if (eng_rd_en) o_rd_data <= store[eng_rd_addr];
end

// ---------------------------------------------------------------- state
localparam [3:0] S_IDLE = 4'd0, S_RUN = 4'd1, S_BODY = 4'd2, S_DRAIN = 4'd3,
                 S_DEC = 4'd4, S_PROP = 4'd5, S_PROP_COPY = 4'd6, S_HALT = 4'd7, S_STOP = 4'd8,
                 S_JOIN = 4'd9;
reg [3:0]  state = S_IDLE;

reg        started = 1'b0, halted = 1'b0, req_sent = 1'b0, boot_wait = 1'b0;
reg [47:0] boot_t0 = 48'd0;
reg [7:0]  reason = 8'd0;
reg [63:0] c = 64'd0;
// c + 1, kept in a register: the receive side compares headers with it and the result drives
// s_rx_tready, so the 64-bit increment must not sit on that path (rev 3's first build: -0.427 ns,
// c_reg -> c + 1 -> compare -> take_hdr_c -> the unit's receive FIFO)
reg [63:0] c1 = 64'd1;
reg [7:0]  r = 8'd0;
reg [7:0]  values = 8'd0, hb = 8'd0, locked = 8'd0, suspect = 8'd0, live = 8'd0;
reg [47:0] t0 = 48'd0;
reg [31:0] dur = 32'd0;
reg [47:0] t_next = 48'd0;         // where the next instance's first round starts (S_PROP)
reg        joining = 1'b0;
reg [47:0] join_at = 48'd0;
reg        by_msg = 1'b0;          // the instance being proposed was started by a message
reg [7:0]  dec_round = 8'd0;
reg [47:0] prop_ts = 48'd0, dec_ts = 48'd0;

assign o_started = started;
assign o_running = started && !halted && i_enable;
assign o_halted  = halted;
assign o_reason  = reason;
assign o_inst    = c;
assign o_round   = r;
assign o_values  = values;
assign o_locked  = locked;
assign o_suspect = suspect;

wire [7:0] members = (i_count >= 8'd8) ? 8'hFF : ((8'd1 << i_count[2:0]) - 8'd1);
wire [7:0] self    = 8'd1 << i_node[2:0];
wire [3:0] t       = i_count[4:1];
wire       leader  = (i_node == 8'd0);

// ---------------------------------------------------------------- the frame at the head of the receive stream
wire [1:0]  h_type  = s_rx_tdata[8*SCAR_OFF_TYPE +: 2];
wire [7:0]  h_src   = s_rx_tdata[8*SCAR_OFF_SRC +: 8];
wire [7:0]  h_round = s_rx_tdata[8*SCAR_OFF_ROUND +: 8];
wire [7:0]  h_vals  = s_rx_tdata[8*SCAR_OFF_VALUES +: 8];
wire [7:0]  h_hb    = s_rx_tdata[8*SCAR_OFF_HB +: 8];
wire [7:0]  h_lock  = s_rx_tdata[8*SCAR_OFF_LOCKED +: 8];
wire [63:0] h_inst  = s_rx_tdata[8*SCAR_OFF_INST +: 64];
wire        h_ok    = s_rx_tdata[8*SCAR_OFF_MAGIC +: 8] == SCAR_MAGIC && h_src < i_count && h_src != i_node;
wire [7:0]  h_bit   = 8'd1 << h_src[2:0];

wire h_popuc  = h_ok && h_type == SCAR_T_POPUC;
wire h_same   = h_inst == c;
wire h_next   = h_inst == c1;
wire h_merge  = h_popuc && h_same && h_round == r && !(suspect & h_bit);
wire h_catch  = h_popuc && ((h_same && h_round == r + 8'd1) || (h_next && h_round == 8'd1));
wire h_behind = h_popuc && !h_catch && (h_inst > c);

// ---------------------------------------------------------------- the round change (Alg. 2, lines 8-18), evaluated now
wire [7:0] susp_n    = members & ~live;
wire [3:0] nsusp     = pop8(susp_n);
wire       crash     = nsusp > t;
wire       self_lk   = (locked & self) != 8'd0;
wire       lock_now  = !self_lk && ((r > {4'd0, nsusp}) || (locked != 8'd0));
wire [7:0] locked_n  = locked | (lock_now ? self : 8'd0);
wire       dec       = (self_lk && pop8(locked) > t) || (r > {4'd0, t});

wire [47:0] elapsed  = i_rel - t0;
wire        timeout  = elapsed >= {16'd0, dur};
wire [31:0] dur_msg  = (i_adj_ns < i_round_ns) ? i_round_ns - i_adj_ns : 32'd0;
wire [47:0] t_exp    = t0 + {16'd0, dur};       // the expiry of the round in progress

// JOIN: the start of instance h_inst + 1, from a header of round h_round of h_inst
wire [7:0]  join_len   = (t <= 4'd1) ? 8'd2 : 8'd3;
wire [7:0]  join_left  = (h_round < join_len) ? join_len - h_round : 8'd0;
// dur_msg + k round_ns for the k = join_left in 0..3, from registers: both are CSR settings, constant
// while enabled, and the multiply on the header's path did not fit a cycle (rev 3's second build:
// -0.119 ns, header round -> join_left -> DSP multiply -> add -> join_at)
reg  [33:0] join_off [0:3];
always @(posedge clk) begin
    join_off[0] <= {2'd0, dur_msg};
    join_off[1] <= {2'd0, dur_msg} + {2'd0, i_round_ns};
    join_off[2] <= {2'd0, dur_msg} + {1'd0, i_round_ns, 1'b0};
    join_off[3] <= {2'd0, dur_msg} + {1'd0, i_round_ns, 1'b0} + {2'd0, i_round_ns};
end
wire [47:0] join_start = i_rel + {14'd0, join_off[join_left[1:0]]};
wire        h_join_go  = h_popuc && h_inst == c1 && h_round == 8'd1;

// ---------------------------------------------------------------- receive
reg [7:0]  rx_rem = 8'd0;          // values still to come in this frame
reg [3:0]  rx_b = 4'd0;            // beat within the current value
reg [7:0]  rx_j = 8'd0, rx_v = 8'd0, rx_h = 8'd0, rx_l = 8'd0;

wire rx_take_hdr;                  // the head beat is accepted this cycle
wire in_body = (state == S_BODY) || (state == S_DRAIN);
assign s_rx_tready = in_body || rx_take_hdr || (state == S_STOP);
// (S_JOIN takes every header but h_join_go's, which stays for S_RUN's merge)

// decision copy / own-value copy
reg [7:0]  cp_k = 8'd0;            // slot being read
reg [3:0]  cp_b = 4'd0;
reg        cp_issue = 1'b0, cp_q1 = 1'b0, cp_last_q1 = 1'b0, cp_q = 1'b0, cp_last_q = 1'b0, cp_done = 1'b0;
reg        hdr_written = 1'b0;

assign o_req_rd_slot = i_req_head;
assign o_req_ready   = (state == S_PROP_COPY);

// which head frame is taken at once (header-only beats, discards, merges)
reg take_hdr_c;
assign rx_take_hdr = take_hdr_c;

reg [3:0] next_after_chg;

always @* begin
    take_hdr_c = 1'b0;
    if (s_rx_tvalid) begin
        case (state)
            S_IDLE: take_hdr_c = i_join ? 1'b1
                              : !(h_popuc && h_inst == 64'd1 && h_round == 8'd1)
                              && !(h_ok && h_type == SCAR_T_START_REQ && leader && i_tx_busy);
            S_JOIN: take_hdr_c = !h_join_go;
            S_RUN:  take_hdr_c = h_merge || (!h_catch && !h_behind
                              && !(h_ok && h_type == SCAR_T_START_REQ && leader && i_tx_busy));
            default: take_hdr_c = 1'b0;
        endcase
    end
end

// ---------------------------------------------------------------- the engine
always @(posedge clk) begin
    o_tx_start     <= 1'b0;
    o_req_rd_start <= 1'b0;
    o_req_release  <= 1'b0;
    o_rec_wvalid   <= 1'b0;
    o_rec_wcommit  <= 1'b0;
    st_we          <= 1'b0;
    eng_rd_en      <= 1'b0;

    case (state)
    // ------------------------------------------------ not started (sync-start)
    S_IDLE: if (i_enable && i_join) begin
        // a restarted process: learn the cluster's instance and phase from the first POPUC header
        if (s_rx_tvalid) begin
            if (h_popuc) begin
                c       <= h_inst;
                c1      <= h_inst + 64'd1;
                join_at <= join_start;
                joining <= 1'b1;
                state   <= s_rx_tlast ? S_JOIN : S_DRAIN;
            end else begin
                o_cnt_discarded <= o_cnt_discarded + 32'd1;
                if (!s_rx_tlast) state <= S_DRAIN;
            end
        end
    end else if (i_enable) begin
        if (s_rx_tvalid) begin
            if (h_ok && h_type == SCAR_T_START) begin
                by_msg <= 1'b0;                    // taken (one beat); a START starts us
                t_next <= i_rel;
                state  <= S_PROP;
            end else if (h_ok && h_type == SCAR_T_START_REQ && leader) begin
                if (!i_tx_busy) begin
                    o_tx_start <= 1'b1; o_tx_kind <= SCAR_T_START; o_tx_dest <= members & ~self;
                    o_tx_inst <= 64'd0; o_tx_round <= 8'd0; o_tx_values <= 8'd0; o_tx_hb <= 8'd0; o_tx_locked <= 8'd0;
                    o_cnt_starts <= o_cnt_starts + 32'd1;
                    if (!boot_wait) begin boot_wait <= 1'b1; boot_t0 <= i_rel; end
                    if (!s_rx_tlast) state <= S_DRAIN;
                end
            end else if (h_popuc && h_inst == 64'd1 && h_round == 8'd1) begin
                by_msg <= 1'b1;                    // not taken: merged once we are in (1, 1)
                t_next <= i_rel;
                state  <= S_PROP;
            end else begin
                o_cnt_discarded <= o_cnt_discarded + 32'd1;
                if (!s_rx_tlast) state <= S_DRAIN;
            end
        end else if (boot_wait) begin
            if (i_rel - boot_t0 >= {16'd0, i_boot_ns}) begin
                by_msg <= 1'b0;
                t_next <= boot_t0 + {16'd0, i_boot_ns};
                state  <= S_PROP;
            end
        end else if ((i_req_avail || i_boot) && !req_sent && !i_tx_busy) begin
            // the first broadcast calls sync-start
            req_sent    <= 1'b1;
            o_tx_start  <= 1'b1;
            o_tx_inst <= 64'd0; o_tx_round <= 8'd0; o_tx_values <= 8'd0; o_tx_hb <= 8'd0; o_tx_locked <= 8'd0;
            if (leader) begin
                o_tx_kind    <= SCAR_T_START;
                o_tx_dest    <= members & ~self;
                o_cnt_starts <= o_cnt_starts + 32'd1;
                boot_wait    <= 1'b1;
                boot_t0      <= i_rel;
            end else begin
                o_tx_kind <= SCAR_T_START_REQ;
                o_tx_dest <= 8'd1;
            end
        end
    end

    // ------------------------------------------------ in round r of instance c
    S_RUN: begin
        if (s_rx_tvalid) begin
            if (h_merge) begin
                o_cnt_merged <= o_cnt_merged + 32'd1;
                rx_j <= h_bit; rx_v <= h_vals; rx_h <= h_hb; rx_l <= h_lock;
                rx_rem <= h_vals & ~h_hb;
                rx_b <= 4'd0;
                if (s_rx_tlast) begin
                    if (!s_rx_tbad) begin
                        values <= values | h_vals;
                        hb     <= hb | h_hb;
                        locked <= locked | h_lock;
                        live   <= live | h_bit | locked | h_lock;
                    end
                end else
                    state <= S_BODY;
            end else if (h_catch || h_behind) begin
                if (h_behind) begin
                    reason <= SCAR_H_BEHIND;
                    state  <= S_HALT;
                end else if (!i_tx_busy) begin
                    o_cnt_catchups <= o_cnt_catchups + 32'd1;
                    // the round change now; the frame stays at the head and is looked at again after it
                    o_cnt_rounds <= o_cnt_rounds + 32'd1;
                    if (crash) begin
                        reason <= SCAR_H_SUSPECT;
                        state  <= S_HALT;
                    end else if (h_next && !dec) begin
                        reason <= SCAR_H_BEHIND;
                        state  <= S_HALT;
                    end else if (dec) begin
                        suspect   <= susp_n;
                        locked    <= locked_n;
                        dec_round <= r;
                        dec_ts    <= i_tod;
                        by_msg    <= 1'b1;
                        t_next    <= i_rel;
                        state     <= S_DEC;
                    end else begin
                        r       <= r + 8'd1;
                        suspect <= susp_n;
                        locked  <= locked_n;
                        live    <= self | locked_n;
                        t0      <= i_rel;
                        dur     <= dur_msg;
                        o_tx_start <= 1'b1; o_tx_kind <= SCAR_T_POPUC; o_tx_inst <= c; o_tx_round <= r + 8'd1;
                        o_tx_values <= values; o_tx_hb <= hb; o_tx_locked <= locked_n;
                        o_tx_dest <= members & ~susp_n & ~self;
                    end
                end
            end else if (h_ok && h_type == SCAR_T_START_REQ && leader) begin
                if (!i_tx_busy) begin              // Alg. 3, line 9: START to every process, again
                    o_tx_start <= 1'b1; o_tx_kind <= SCAR_T_START; o_tx_dest <= members & ~self;
                    o_tx_inst <= 64'd0; o_tx_round <= 8'd0; o_tx_values <= 8'd0; o_tx_hb <= 8'd0; o_tx_locked <= 8'd0;
                    o_cnt_starts <= o_cnt_starts + 32'd1;
                    if (!s_rx_tlast) state <= S_DRAIN;
                end
            end else begin
                o_cnt_discarded <= o_cnt_discarded + 32'd1;
                if (!s_rx_tlast) state <= S_DRAIN;
            end
        end else if (timeout && !i_tx_busy) begin
            o_cnt_rounds <= o_cnt_rounds + 32'd1;
            if (crash) begin
                reason <= SCAR_H_SUSPECT;
                state  <= S_HALT;
            end else if (dec) begin
                suspect   <= susp_n;
                locked    <= locked_n;
                dec_round <= r;
                dec_ts    <= i_tod;
                by_msg    <= 1'b0;
                t_next    <= t_exp;
                state     <= S_DEC;
            end else begin
                r       <= r + 8'd1;
                suspect <= susp_n;
                locked  <= locked_n;
                live    <= self | locked_n;
                t0      <= t_exp;
                dur     <= i_round_ns;
                o_tx_start <= 1'b1; o_tx_kind <= SCAR_T_POPUC; o_tx_inst <= c; o_tx_round <= r + 8'd1;
                o_tx_values <= values; o_tx_hb <= hb; o_tx_locked <= locked_n;
                o_tx_dest <= members & ~susp_n & ~self;
            end
        end
        if (i_prop_error) begin
            reason <= SCAR_H_PROP_ERROR;
            state  <= S_HALT;
        end
    end

    // ------------------------------------------------ a merged frame's values
    S_BODY: if (s_rx_tvalid) begin
        if (rx_rem != 8'd0) begin
            if (!(values & (8'd1 << low8(rx_rem)))) begin
                st_we <= 1'b1;
                st_wa <= {low8(rx_rem), rx_b};
                st_wd <= s_rx_tdata;
            end
            if (rx_b == i_vbeats - 5'd1) begin
                rx_b   <= 4'd0;
                rx_rem <= rx_rem & ~(8'd1 << low8(rx_rem));
            end else
                rx_b <= rx_b + 4'd1;
        end
        if (s_rx_tlast) begin
            if (!s_rx_tbad) begin
                values <= values | rx_v;
                hb     <= hb | rx_h;
                locked <= locked | rx_l;
                live   <= live | rx_j | locked | rx_l;
            end
            state <= S_RUN;
        end
    end

    S_DRAIN: if (s_rx_tvalid && s_rx_tlast) state <= started ? S_RUN : joining ? S_JOIN : S_IDLE;

    // ------------------------------------------------ JOIN: wait for the instance the others start next
    S_JOIN: begin
        if (s_rx_tvalid) begin
            if (h_join_go) begin                   // they started it before our estimate: start by it
                by_msg <= 1'b1;
                t_next <= i_rel;
                state  <= S_PROP;
            end else begin
                // a later instance or round than we thought: estimate again from this header
                if (h_popuc && (h_inst > c1 || (h_inst == c1 && h_round != 8'd1))) begin
                    c       <= h_inst;
                    c1      <= h_inst + 64'd1;
                    join_at <= join_start;
                end
                o_cnt_discarded <= o_cnt_discarded + 32'd1;
                if (!s_rx_tlast) state <= S_DRAIN;
            end
        end else if ($signed(i_rel - join_at) >= 0) begin
            by_msg <= 1'b0;
            t_next <= join_at;
            state  <= S_PROP;
        end
    end

    // ------------------------------------------------ decide: the record, then the next instance
    S_DEC: begin
        if (!hdr_written) begin
            if (!i_rec_room) begin
                reason <= SCAR_H_RING_FULL;
                state  <= S_HALT;
            end else begin
                hdr_written <= 1'b1;
                o_cnt_decided <= o_cnt_decided + 32'd1;
                if (dec_round > 8'd2) o_cnt_late_decided <= o_cnt_late_decided + 32'd1;
                o_rec_wvalid <= 1'b1;
                o_rec_wdata  <= 512'd0;
                o_rec_wdata[0   +: 32] <= SCAR_REC_MAGIC;
                o_rec_wdata[32  +: 8]  <= SCAR_R_DECIDE;
                o_rec_wdata[40  +: 8]  <= i_node;
                o_rec_wdata[48  +: 8]  <= i_count;
                o_rec_wdata[56  +: 8]  <= dec_round;
                o_rec_wdata[64  +: 64] <= c;
                o_rec_wdata[128 +: 8]  <= values;
                o_rec_wdata[136 +: 8]  <= hb;
                o_rec_wdata[144 +: 8]  <= locked;
                o_rec_wdata[152 +: 8]  <= suspect;
                o_rec_wdata[168 +: 8]  <= {3'd0, i_vbeats};
                o_rec_wdata[176 +: 8]  <= GROUP;
                o_rec_wdata[192 +: 32] <= dec_ts[31:0];
                o_rec_wdata[224 +: 16] <= dec_ts[47:32];
                o_rec_wdata[256 +: 32] <= prop_ts[31:0];
                o_rec_wdata[288 +: 16] <= prop_ts[47:32];
                cp_k <= 8'd0; cp_b <= 4'd0; cp_issue <= 1'b1; cp_done <= 1'b0;
                // Alg. 4, lines 9-12: the own value is delivered, it leaves pending
                if ((values & self) && !(hb & self)) o_req_release <= 1'b1;
            end
        end else begin
            // the N slots, read one beat a cycle; each lands a cycle later
            if (cp_issue) begin
                eng_rd_en   <= 1'b1;
                eng_rd_addr <= {cp_k[2:0], cp_b};
                if (cp_b == i_vbeats - 5'd1) begin
                    cp_b <= 4'd0;
                    if (cp_k == i_count - 8'd1) cp_issue <= 1'b0;
                    cp_k <= cp_k + 8'd1;
                end else
                    cp_b <= cp_b + 4'd1;
            end
            // eng_rd_en is registered: the store reads a cycle after the issue, its data a cycle later
            cp_q1      <= cp_issue;
            cp_last_q1 <= cp_issue && (cp_b == i_vbeats - 5'd1) && (cp_k == i_count - 8'd1);
            cp_q       <= cp_q1;
            cp_last_q  <= cp_last_q1;
            if (cp_q) begin
                o_rec_wvalid <= 1'b1;
                o_rec_wdata  <= o_rd_data;
                if (cp_last_q) cp_done <= 1'b1;
            end
            if (cp_done) begin
                o_rec_wcommit <= 1'b1;
                hdr_written   <= 1'b0;
                cp_done       <= 1'b0;
                cp_q          <= 1'b0;
                cp_q1         <= 1'b0;
                state         <= S_PROP;
            end
        end
    end

    // ------------------------------------------------ propose: the next instance (Alg. 4, lines 14-17)
    S_PROP: if (!i_tx_busy) begin              // (a START job may still be leaving)
        started <= 1'b1;
        boot_wait <= 1'b0;
        joining <= 1'b0;
        c       <= c1;
        c1      <= c1 + 64'd1;
        r       <= 8'd1;
        locked  <= 8'd0;
        suspect <= 8'd0;
        live    <= self;
        values  <= self;
        t0      <= t_next;
        dur     <= by_msg ? dur_msg : i_round_ns;
        prop_ts <= i_tod;
        if (i_req_avail) begin
            hb   <= 8'd0;
            o_req_rd_start <= 1'b1;
            cp_b  <= 4'd0;
            o_cnt_proposed <= o_cnt_proposed + 32'd1;
            state <= S_PROP_COPY;
        end else begin
            hb    <= self;
            o_cnt_heartbeats <= o_cnt_heartbeats + 32'd1;
            o_tx_start <= 1'b1; o_tx_kind <= SCAR_T_POPUC; o_tx_inst <= c1; o_tx_round <= 8'd1;
            o_tx_values <= self; o_tx_hb <= self; o_tx_locked <= 8'd0; o_tx_dest <= members & ~self;
            state <= S_RUN;
        end
    end

    S_PROP_COPY: if (i_req_valid) begin
        st_we <= 1'b1;
        st_wa <= {i_node[2:0], cp_b};
        st_wd <= i_req_data;
        cp_b  <= cp_b + 4'd1;
        if (i_req_last) begin
            o_tx_start <= 1'b1; o_tx_kind <= SCAR_T_POPUC; o_tx_inst <= c; o_tx_round <= 8'd1;
            o_tx_values <= self; o_tx_hb <= 8'd0; o_tx_locked <= 8'd0; o_tx_dest <= members & ~self;
            state <= S_RUN;
        end
    end

    // ------------------------------------------------ crash: a HALT record, then stop
    S_HALT: begin
        halted <= 1'b1;
        if (i_rec_room) begin
            o_rec_wvalid <= 1'b1;
            o_rec_wdata  <= 512'd0;
            o_rec_wdata[0   +: 32] <= SCAR_REC_MAGIC;
            o_rec_wdata[32  +: 8]  <= SCAR_R_HALT;
            o_rec_wdata[40  +: 8]  <= i_node;
            o_rec_wdata[48  +: 8]  <= i_count;
            o_rec_wdata[56  +: 8]  <= r;
            o_rec_wdata[64  +: 64] <= c;
            o_rec_wdata[128 +: 8]  <= values;
            o_rec_wdata[136 +: 8]  <= hb;
            o_rec_wdata[144 +: 8]  <= locked;
            o_rec_wdata[152 +: 8]  <= (reason == SCAR_H_SUSPECT) ? susp_n : suspect;
            o_rec_wdata[160 +: 8]  <= reason;
            o_rec_wdata[168 +: 8]  <= {3'd0, i_vbeats};
            o_rec_wdata[176 +: 8]  <= GROUP;
            o_rec_wdata[192 +: 32] <= i_tod[31:0];
            o_rec_wdata[224 +: 16] <= i_tod[47:32];
            o_rec_wcommit <= 1'b0;
        end
        state <= S_STOP;
    end

    // stopped: every frame is taken and dropped, so the port never stalls
    S_STOP: if (o_rec_wvalid) o_rec_wcommit <= 1'b1;

    default: state <= S_IDLE;
    endcase

    if (i_clear || rst) begin
        state <= S_IDLE;
        started <= 1'b0; halted <= 1'b0; req_sent <= 1'b0; boot_wait <= 1'b0; reason <= 8'd0; joining <= 1'b0;
        c <= 64'd0; c1 <= 64'd1; r <= 8'd0; values <= 8'd0; hb <= 8'd0; locked <= 8'd0; suspect <= 8'd0; live <= 8'd0;
        hdr_written <= 1'b0; cp_issue <= 1'b0; cp_q1 <= 1'b0; cp_q <= 1'b0; cp_done <= 1'b0;
        o_tx_start <= 1'b0; o_rec_wvalid <= 1'b0; o_rec_wcommit <= 1'b0; st_we <= 1'b0;
    end
    if (rst || i_clear) begin
        o_cnt_decided <= 32'd0; o_cnt_late_decided <= 32'd0; o_cnt_rounds <= 32'd0; o_cnt_catchups <= 32'd0;
        o_cnt_merged <= 32'd0; o_cnt_discarded <= 32'd0; o_cnt_proposed <= 32'd0; o_cnt_heartbeats <= 32'd0;
        o_cnt_starts <= 32'd0;
    end
end

endmodule

`resetall
