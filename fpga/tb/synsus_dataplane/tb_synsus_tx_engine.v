`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * tb_synsus_tx_engine - the per-round frame SEQUENCE, driven by hand
 *
 * This bench plays synsus_core's schedule - the round id, the control window
 * and the payload window - and the buffer directly, and asks only about the
 * sequence:
 *
 *     one control frame a round, always, ahead of any fragment, carrying the
 *     ack it was given
 *     a fragment whenever the buffer offers one, paced, inside the payload
 *     window and the round's budget - and NOTHING when there is nothing to
 *     propose
 *
 * The windows' instants (x, the skew gap, the cutoff) are synsus_core's and
 * tested in tb_synsus_core_timing; here the payload window after the control
 * frame opens PAY_GAP cycles after the control window, as the core opens it.
 *
 * Three of these earn their place over the others:
 *
 *   R4  a proposal that arrives halfway through the round goes out in THAT
 *       round. An engine that planned the round's fragments at its control
 *       frame would pass every other test here.
 *
 *   R5  nothing starts after the cutoff. A fragment started later could land
 *       after a peer's boundary, where it does not count, and the sender's
 *       own count would disagree with everyone's.
 *
 *   R7  no fragment starts outside the payload window. The skew gap and the
 *       cutoff live in it: a fragment started outside it could queue ahead of
 *       a peer's control frame at a switch egress, or land after a peer's
 *       boundary. Watched on every admission of the run.
 *
 * NEGATIVE CONTROLS (edit rtl/synsus_tx_engine.v, never this file)
 *   pay_accepted: drop "&& pay_budget"                         R2 fails
 *   round_end branch: do not reset frag_idx_reg                R2 fails (indices run on)
 *   header: ack on payload frames too (drop "is_ctrl ?")       R1 fails
 *   pacing: load the period at the last beat, not at admission R8 fails (starts a frame
 *                                                              plus a period apart)
 *   probe: drop the ts_db / ts_issue writes                   R9 fails
 *   ctrl_want: drop "&& !ctrl_sent_reg"                       R1 on fail, then a timeout (control frames all round)
 *   pay_accepted: drop "&& !ctrl_want"                        R6 fails (the next slot loses its first beat)
 *   round_end branch: do not clear ctrl_sent_reg              R2 on fail, 20 (no control frame after the first round)
 *   pay_accepted: drop "i_tx_pay_window &&"                   R1, R5 on fail, then a timeout (fragments outside the window)
 */

module tb_synsus_tx_engine;

localparam integer DW        = 512;
localparam integer KW        = DW/8;
localparam integer UW        = 17;
localparam integer NODE_ID   = 1;
localparam integer NODE_CNT  = 3;
localparam integer FRAGS_MAX = 4;
localparam integer PAY_GAP   = 32;   // cycles from the control window to the payload window (the core's skew gap)
localparam integer PACE_GAP  = 20;   // idle cycles the rate cap leaves after a fragment
localparam integer CLK_P     = 4;

`include "synsus_packet.vh"

// 1984 payload bytes is 31 beats; with the header beat a frame is 32 = one page.
localparam integer FRAG_BEATS = SYNSUS_FRAG_BYTES / 64;
// The rate cap is a period from one fragment's start to the next one's: the
// frame's beats plus the idle gap.
localparam integer PACE_PERIOD = FRAG_BEATS + 1 + PACE_GAP;

// ---------------------------------------------------------------- clock / reset
reg clk = 1'b0, rst = 1'b1;
always #(CLK_P/2) clk = ~clk;
initial begin repeat (4) @(posedge clk); rst = 1'b0; end

// ---------------------------------------------------------------- DUT
reg [63:0]  round_id   = 64'd0;
reg [31:0]  run_id     = 32'd7;
reg [63:0]  ack        = 64'h0000_0000_0003_0207;
// synsus_core's schedule. ctrl_win: from x to the round's end. The payload
// window is the pre-window span (pre_open) or the span after the control
// frame: from PAY_GAP cycles into the control window until the test's cutoff
// (post_open cleared by end_round).
reg         ctrl_win   = 1'b0;
reg         pre_open   = 1'b0;
reg         post_open  = 1'b0;
integer     since_x    = 0;        // cycles the control window has been high
always @(posedge clk) since_x <= ctrl_win ? since_x + 1 : 0;
wire        pay_win    = pre_open || (post_open && ctrl_win && since_x >= PAY_GAP);
reg         probe_on   = 1'b0;
reg  [47:0] ptp_tod    = 48'h0012_1234_5678;
reg  [31:0] slot_arrive = 32'h8000_1111;
reg  [31:0] slot_db    = 32'h8000_0101;
reg  [31:0] slot_issue = 32'h8000_0202;

wire [DW-1:0] buf_data;
wire          buf_valid;
wire          buf_ready;
wire          buf_last;

wire [DW-1:0] m_tdata;
wire [KW-1:0] m_tkeep;
wire          m_tvalid;
reg           m_tready = 1'b1;
wire          m_tlast;
wire [UW-1:0] m_tuser;

wire          lo_sent;
wire [63:0]   lo_sent_round;

wire [31:0] n_ctrl_frames, n_pay_frames;
wire [31:0] n_empty, n_overrun;

synsus_tx_engine #(
    .AXIS_DATA_WIDTH(DW), .AXIS_USER_WIDTH(UW)
) dut (
    .clk(clk), .rst(rst),
    .i_cfg_node_id(NODE_ID), .i_cfg_src_mac(48'h02_00_00_00_00_00),
    .i_cfg_frags_per_round(FRAGS_MAX), .i_cfg_pace_period(PACE_PERIOD),
    .i_cfg_probe(probe_on), .i_ptp_tod(ptp_tod), .o_tx_ctrl_ns(), .i_buf_tx_arrive(slot_arrive),
    .i_buf_tx_db(slot_db), .i_buf_tx_issue(slot_issue),
    .i_tx_ctrl_window(ctrl_win), .i_tx_pay_window(pay_win),
    .i_tx_round_id(round_id), .i_tx_run_id(run_id),
    .i_tx_ack(ack),

    .i_buf_rd_data(buf_data), .i_buf_rd_valid(buf_valid),
    .o_buf_rd_ready(buf_ready), .i_buf_tx_last(buf_last),

    .m_axis_tdata(m_tdata), .m_axis_tkeep(m_tkeep), .m_axis_tvalid(m_tvalid),
    .m_axis_tready(m_tready), .m_axis_tlast(m_tlast), .m_axis_tuser(m_tuser),

    .o_local_sent(lo_sent), .o_local_sent_round(lo_sent_round),

    .o_ctrl_frame_count(n_ctrl_frames), .o_pay_frame_count(n_pay_frames),
    .o_empty_count(n_empty), .o_overrun_count(n_overrun)
);

// ---------------------------------------------------------------- bookkeeping
integer checks = 0, errors = 0;
task check(input cond, input [8*96-1:0] msg);
begin
    checks = checks + 1;
    if (cond !== 1'b1) begin
        errors = errors + 1;
        $display("  \033[31mFAIL\033[0m [%0t] %0s", $time, msg);
    end
end
endtask
task banner(input [8*96-1:0] msg);
begin $display(""); $display("---- %0s", msg); end
endtask

// ---------------------------------------------------------------- wire monitor
// Header fields go out most-significant byte first, so reading them back means
// undoing that. Everything the tests assert about a frame comes from here.
function [15:0] rd16(input [DW-1:0] b, input integer off);
    reg [15:0] v;
begin v = b[off*8 +: 16]; rd16 = {v[7:0], v[15:8]}; end
endfunction
function [31:0] rd32(input [DW-1:0] b, input integer off);
    reg [31:0] v;
begin v = b[off*8 +: 32]; rd32 = {v[7:0], v[15:8], v[23:16], v[31:24]}; end
endfunction
function [63:0] rd64(input [DW-1:0] b, input integer off);
    reg [63:0] v;
begin v = b[off*8 +: 64];
      rd64 = {v[7:0],v[15:8],v[23:16],v[31:24],v[39:32],v[47:40],v[55:48],v[63:56]};
end
endfunction

integer frames_seen = 0;
reg     in_frame    = 1'b0;

// Ordered log of what actually went out. Checking the monitor's "most recent
// header" only works while frames are far enough apart that a settle() lands
// between them, and fragments follow the control frame immediately. Order is
// the property under test, so record it rather than infer it from delays.
localparam integer LOG_MAX = 64;
reg [7:0]  log_kind  [0:LOG_MAX-1];
reg [15:0] log_frag  [0:LOG_MAX-1];
reg [63:0] log_ack   [0:LOG_MAX-1];
reg [7:0]  log_sound [0:LOG_MAX-1];
reg [63:0] log_round [0:LOG_MAX-1];
integer log_i;
initial for (log_i = 0; log_i < LOG_MAX; log_i = log_i + 1) begin
    log_kind[log_i]  = 8'hFF;
    log_frag[log_i]  = 16'hFFFF;
    log_ack[log_i]   = {64{1'b1}};
    log_round[log_i] = {64{1'b1}};
end

// captured from the most recent header beat
reg [7:0]  f_kind, f_node, f_flags;
reg [15:0] f_len;
reg [15:0] f_frag;
reg [31:0] f_run;
reg [63:0] f_round;
integer    f_beats;
reg [DW-1:0] first_pl;   // the most recent fragment's first payload beat

always @(posedge clk) begin
    if (rst) begin in_frame <= 1'b0; end
    else if (m_tvalid && m_tready) begin
        if (!in_frame) begin
            f_node  <= m_tdata[SYNSUS_OFF_NODE_ID*8 +: 8];
            f_kind  <= m_tdata[SYNSUS_OFF_KIND   *8 +: 8];
            f_flags <= m_tdata[SYNSUS_OFF_FLAGS  *8 +: 8];
            f_len   <= rd16(m_tdata, SYNSUS_OFF_LENGTH);
            f_run   <= rd32(m_tdata, SYNSUS_OFF_RUN_ID);
            f_frag  <= rd16(m_tdata, SYNSUS_OFF_FRAG_IDX);
            f_round <= rd64(m_tdata, SYNSUS_OFF_ROUND_ID);
            f_beats <= 1;
            in_frame <= !m_tlast;
            if (frames_seen < LOG_MAX) begin
                log_kind [frames_seen] <= m_tdata[SYNSUS_OFF_KIND*8 +: 8];
                log_frag [frames_seen] <= rd16(m_tdata, SYNSUS_OFF_FRAG_IDX);
                log_ack  [frames_seen] <= m_tdata[SYNSUS_OFF_ACK*8 +: 64];
                log_sound[frames_seen] <= m_tdata[SYNSUS_OFF_SOUND_SET*8 +: 8];
                log_round[frames_seen] <= rd64(m_tdata, SYNSUS_OFF_ROUND_ID);
            end
        end else begin
            f_beats  <= f_beats + 1;
            in_frame <= !m_tlast;
            if (f_beats == 1 && f_kind == SYNSUS_KIND_PAYLOAD) first_pl <= m_tdata;
        end
        if (m_tlast) frames_seen <= frames_seen + 1;
    end
end

// ---------------------------------------------------------------- fake buffer
// synsus_proposal_buffer's read side, reduced to what synsus_tx_engine consumes: while a
// slot is committed, its next beat is offered, tx_last on the slot's final one.
// The tests post slots (as the host would, at any moment); the buffer counts
// them out as their last beats are taken.
integer posted = 0, popped = 0, fb_beat = 0;
assign buf_valid = !rst && (posted != popped);
assign buf_last  = buf_valid && (fb_beat == FRAG_BEATS-1);
assign buf_data  = {{(DW-32){1'b0}}, fb_beat[31:0]};
always @(posedge clk) begin
    if (rst) begin
        fb_beat <= 0;
    end else if (buf_valid && buf_ready) begin
        if (fb_beat == FRAG_BEATS-1) begin fb_beat <= 0; popped <= popped + 1; end
        else                          fb_beat <= fb_beat + 1;
    end
end

task post(input integer n);
begin @(negedge clk); posted = posted + n; end
endtask

// ---------------------------------------------------------------- drivers
// A round as synsus_core plays it: the boundary (the round id moves on, and the
// control window falls on that same cycle), then x a few cycles later (the
// control window rises, and the payload window after it opens PAY_GAP cycles
// on), and the cutoff - end_round - after which the engine finishes the
// fragment it is on and goes idle before the next boundary. A test that wants
// a slot to wait for the NEXT round posts it after end_round.
task boundary(input [63:0] r);
begin
    @(negedge clk); round_id = r; ctrl_win = 1'b0;
end
endtask

task start_round(input [63:0] r);
begin
    boundary(r);
    @(posedge clk); @(posedge clk); @(negedge clk); ctrl_win = 1'b1; post_open = 1'b1;
    @(posedge clk); @(negedge clk);
end
endtask

task end_round;
begin
    @(negedge clk); post_open = 1'b0;
    while (dut.state_reg != 2'd0) @(negedge clk);
    @(negedge clk);
end
endtask

task settle(input integer n);
begin repeat (n) @(posedge clk); end
endtask

// ---------------------------------------------------------------- watchdog
initial begin
    #2000000;
    $display(""); $display("\033[31mTIMEOUT\033[0m"); $finish;
end

// ---------------------------------------------------------------- tests
integer base_f, sent_count, n_pre;
reg [63:0] last_sent_round;

// R7's monitor: every admission (o_local_sent, registered on the admission
// cycle) must come while the payload window was high.
integer cyc = 0;
reg     pay_win_d = 1'b0;
integer win_violations = 0;
always @(posedge clk) begin
    if (!rst && lo_sent && !pay_win_d) win_violations = win_violations + 1;
    pay_win_d <= pay_win;
end

// Cycle stamp of each fragment's first beat, for the pacing test.
reg     pace_arm = 1'b0;
integer pace_n = 0;
integer pace_at [0:7];
always @(posedge clk) begin
    cyc = cyc + 1;
    // Admissions, not wire starts: the period is enforced between admissions,
    // and a MAC stall may hold one frame's start on the wire back.
    if (pace_arm && dut.pay_accepted && pace_n < 8) begin
        pace_at[pace_n] = cyc;
        pace_n = pace_n + 1;
    end
end

// count local sends independently of the tests
initial sent_count = 0;
always @(posedge clk) if (!rst && lo_sent) begin
    sent_count = sent_count + 1;
    last_sent_round = lo_sent_round;
end

// A round's worth of frames: control, gap, n fragments paced.
function integer round_cycles(input integer n);
    round_cycles = PAY_GAP + n*PACE_PERIOD + 40;
endfunction

initial begin : main
    @(negedge rst); settle(2);

    // ------------------------------------------------------------------ R1
    banner("R1  three slots waiting: control frame with the ack first, then three fragments");
    post(3);
    base_f = frames_seen;
    start_round(64'd100);
    settle(round_cycles(3));
    end_round;

    check(frames_seen == base_f + 4, "one control frame and three fragments did not go out");
    check(log_kind[base_f+0] == SYNSUS_KIND_CTRL,    "frame 0 of the round is not the control frame");
    check(log_ack[base_f+0]  == ack,              "the control frame does not carry the ack it was given");
    check(log_frag[base_f+0] == 16'd0,            "the control frame is not a fragment: frag_idx 0");
    check(log_kind[base_f+1] == SYNSUS_KIND_PAYLOAD && log_frag[base_f+1] == 16'd0, "fragment 0 wrong");
    check(log_kind[base_f+2] == SYNSUS_KIND_PAYLOAD && log_frag[base_f+2] == 16'd1, "fragment 1 wrong");
    check(log_kind[base_f+3] == SYNSUS_KIND_PAYLOAD && log_frag[base_f+3] == 16'd2, "fragment 2 wrong");
    check(log_ack[base_f+1] == 64'd0 && log_ack[base_f+3] == 64'd0, "a payload frame must not carry the ack");
    // Byte 15 is reserved: zero on every frame (the sound set is in the ack).
    check(log_sound[base_f+0] == 8'd0 && log_sound[base_f+1] == 8'd0 && log_sound[base_f+3] == 8'd0,
          "byte 15 is reserved: zero on the control frame and on fragments");
    check(log_round[base_f+3] == 64'd100,       "a fragment carries a different round id");
    check(f_beats == FRAG_BEATS + 1,            "a fragment must be exactly one page of beats: header + 63");
    check(sent_count == 3 && last_sent_round == 64'd100, "o_local_sent: three pulses naming round 100");
    check(n_ctrl_frames == 32'd1 && n_pay_frames == 32'd3, "frame counters wrong");

    // ------------------------------------------------------------------ R2
    banner("R2  P_FRAGS_PER_ROUND caps a round; the rest go out next round, numbered from 0");
    post(FRAGS_MAX + 2);
    base_f = frames_seen;
    start_round(64'd101);
    settle(round_cycles(FRAGS_MAX) + 200);
    end_round;
    check(frames_seen == base_f + 1 + FRAGS_MAX, "the round sent more (or fewer) than its budget");
    check(log_frag[base_f + FRAGS_MAX] == FRAGS_MAX - 1, "the last fragment of the round has the wrong index");
    base_f = frames_seen;
    start_round(64'd102);
    settle(round_cycles(2));
    end_round;
    check(frames_seen == base_f + 3, "the two left over did not go out in the next round");
    check(log_frag[base_f+1] == 16'd0 && log_frag[base_f+2] == 16'd1, "the next round's indices do not start at 0");
    check(log_round[base_f+1] == 64'd102, "the left-over fragments carry the old round id");

    // ------------------------------------------------------------------ R3
    banner("R3  nothing to propose: the control frame goes out, and NOTHING else");
    base_f = frames_seen;
    start_round(64'd103);
    settle(PAY_GAP + 200);
    end_round;
    check(frames_seen == base_f + 1, "a payload frame went out with nothing to propose");
    check(log_kind[base_f] == SYNSUS_KIND_CTRL, "wrong kind");
    start_round(64'd104);              // round 103 is over: it sent nothing
    settle(20);
    check(n_empty == 32'd1, "the empty round was not counted");

    // ------------------------------------------------------------------ R4
    banner("R4  a proposal posted halfway through the round goes out in that round");
    settle(2000);                      // well into round 104, nothing sent yet
    base_f = frames_seen;
    post(2);
    settle(round_cycles(2));
    check(frames_seen == base_f + 2, "a mid-round proposal waited for the next round");
    check(log_round[base_f] == 64'd104 && log_frag[base_f] == 16'd0, "it went out as round 104, fragment 0");
    check(log_frag[base_f+1] == 16'd1, "and the second as fragment 1");

    // ------------------------------------------------------------------ R5
    banner("R5  nothing starts after the cutoff; what is left goes out next round");
    end_round;                         // round 104 reaches its cutoff
    base_f = frames_seen;
    post(1);
    settle(round_cycles(1) + 200);
    check(frames_seen == base_f, "a fragment started after the cutoff");
    start_round(64'd105);
    settle(round_cycles(1));
    end_round;
    check(frames_seen == base_f + 2, "the held slot did not go out in the next round");
    check(log_round[base_f+1] == 64'd105 && log_frag[base_f+1] == 16'd0,
          "it went out as fragment 0 of the new round");
    // A slot waiting between the boundary and x, with no pre-window, waits:
    // both windows are shut there.
    end_round;
    post(1);
    base_f = frames_seen;
    boundary(64'd200);                 // the boundary, x not yet
    settle(round_cycles(1) + 200);
    check(frames_seen == base_f, "a fragment went out between the boundary and the control frame");
    @(negedge clk); ctrl_win = 1'b1; post_open = 1'b1;
    settle(round_cycles(1));
    check(frames_seen == base_f + 2 && log_kind[base_f] == SYNSUS_KIND_CTRL && log_round[base_f+1] == 64'd200,
          "after the control frame, the waiting slot went out with the new round's id");
    end_round;
    // The cutoff also holds a fragment the pacing gap was about to release.
    post(2);
    base_f = frames_seen;
    start_round(64'd106);
    settle(PAY_GAP + FRAG_BEATS + 8);  // first fragment out, second waiting on the pacing gap
    end_round;
    settle(round_cycles(1) + 200);
    check(frames_seen == base_f + 2, "the cutoff did not stop the second fragment");
    start_round(64'd107);
    settle(round_cycles(1));
    end_round;

    // ------------------------------------------------------------------ R6
    banner("R6  x finding a frame on the bus: the control frame follows it at once, ahead of any fragment");
    post(2);
    start_round(64'd108);
    settle(PAY_GAP + 4);              // into the first fragment
    m_tready = 1'b0;                  // freeze it on the wire
    settle(4);
    check(dut.state_reg != 2'd0, "the engine should be mid-frame here");
    base_f = frames_seen;
    boundary(64'd109);                // round 109 ...
    // ... reaches x with the pre-window still open and a slot waiting
    @(posedge clk); @(negedge clk); ctrl_win = 1'b1; pre_open = 1'b1;
    settle(4);
    check(dut.ctrl_want == 1'b1, "the control frame is not wanted while the engine is busy");
    settle(PACE_PERIOD);              // held past its pacing period: the waiting slot is due too
    m_tready = 1'b1;
    settle(FRAG_BEATS + 8);
    @(negedge clk); pre_open = 1'b0; post_open = 1'b1;
    check(frames_seen >= base_f + 2, "the held fragment and the control frame did not both go out");
    check(log_kind[base_f] == SYNSUS_KIND_PAYLOAD && log_round[base_f] == 64'd108,
          "the held fragment of round 108 did not finish first");
    check(log_kind[base_f+1] == SYNSUS_KIND_CTRL && log_round[base_f+1] == 64'd109,
          "the control frame of round 109 did not follow it, ahead of the waiting fragment");
    check(n_overrun == 32'd0, "a control frame that went out was counted as an overrun");
    settle(PAY_GAP + FRAG_BEATS + 40);
    end_round;
    check(frames_seen == base_f + 3 && log_kind[base_f+2] == SYNSUS_KIND_PAYLOAD && log_round[base_f+2] == 64'd109,
          "the waiting slot did not follow as round 109's fragment");
    // The buffer was not read while the control frame was taken: the slot
    // went out whole, from its first beat.
    check(first_pl[31:0] == 32'd0 && f_beats == FRAG_BEATS + 1,
          "the waiting slot lost a beat to the control frame's admission");

    banner("R6b a control frame whose window falls first is given up and counted");
    // The held fragment ends on the boundary cycle itself: the engine is idle
    // there for the first time, and the control window has fallen.
    post(1);
    start_round(64'd110);
    settle(PAY_GAP + 4);
    m_tready = 1'b0;
    settle(4);
    start_round(64'd111);             // x finds the fragment frozen
    settle(4);
    check(dut.ctrl_want == 1'b1, "round 111's control frame is not wanted");
    while (!(dut.state_reg == 2'd3 && dut.beat_valid_reg && dut.beat_last_reg)) begin
        @(negedge clk); m_tready = 1'b1;   // one beat at a time, up to the last
        @(negedge clk); m_tready = 1'b0;
    end
    base_f = frames_seen;
    @(negedge clk); m_tready = 1'b1;       // the last beat leaves at this edge ...
    boundary(64'd112);                     // ... and the boundary is the next one
    settle(2);
    check(n_overrun == 32'd1, "the control frame given up at the boundary was not counted");
    check(dut.ctrl_want == 1'b0, "the control frame is still wanted in the next round");
    settle(FRAG_BEATS + 40);
    check(frames_seen == base_f + 1 && log_kind[base_f] == SYNSUS_KIND_PAYLOAD,
          "something besides the held fragment went out: round 111's control frame must not");
    @(negedge clk); ctrl_win = 1'b1; post_open = 1'b1;     // round 112 goes on as usual
    settle(PAY_GAP + 40);
    end_round;
    check(log_kind[base_f+1] == SYNSUS_KIND_CTRL && log_round[base_f+1] == 64'd112, "round 112's control frame did not go out");

    // ------------------------------------------------------------------ R7
    banner("R7  fragments start only inside the payload window");
    // A slot waits with the control frame out and the window shut; it goes the
    // moment the window opens. The monitor below checks every admission of the
    // whole run.
    post(1);
    base_f = frames_seen;
    boundary(64'd113);
    @(negedge clk); ctrl_win = 1'b1;                    // x, but no payload window yet
    settle(PAY_GAP + 100);
    check(frames_seen == base_f + 1 && log_kind[base_f] == SYNSUS_KIND_CTRL,
          "something besides the control frame went out with the payload window shut");
    @(negedge clk); post_open = 1'b1;
    settle(4);
    check(sent_count > 0 && last_sent_round == 64'd113, "the waiting slot did not go the moment the window opened");
    settle(FRAG_BEATS + 20);
    end_round;
    check(win_violations == 0, "a fragment was admitted outside the payload window");
    settle(400);

    // ------------------------------------------------------------------ R8
    banner("R8  the rate cap: consecutive fragments START a pacing period apart");
    // Without it the fragments go back to back at
    // whatever the transmit path can manage, and (N-1) senders can swamp one
    // receiver. A single transmitter cannot observe the incast it prevents, so
    // the bench checks the only local evidence there is: the spacing.
    post(3);
    pace_arm  = 1'b1;
    pace_n    = 0;
    start_round(64'd111);
    settle(PAY_GAP + 3*PACE_PERIOD + 60);
    end_round;
    pace_arm = 1'b0;

    check(pace_n >= 3, "did not see three fragments start");
    check((pace_at[1] - pace_at[0]) == PACE_PERIOD && (pace_at[2] - pace_at[1]) == PACE_PERIOD,
          "fragments did not start exactly a pacing period apart");
    $display("     fragment starts at cycles %0d, %0d, %0d (deltas %0d, %0d; period %0d)",
             pace_at[0], pace_at[1], pace_at[2], pace_at[1] - pace_at[0], pace_at[2] - pace_at[1], PACE_PERIOD);
    settle(4);

    // With the MAC stalling inside a frame, the stall eats into the gap after
    // it: the next start is still one period after this one's, or as soon as
    // the frame is out when the stall is longer than the gap - never earlier.
    banner("R8b the rate cap under back-pressure: never closer than a period");
    settle(round_cycles(3));
    post(3);
    pace_arm = 1'b1;
    pace_n   = 0;
    start_round(64'd112);
    fork
        begin : stall
            integer k;
            for (k = 0; k < 3*PACE_PERIOD + PAY_GAP + 40; k = k + 1) begin
                @(negedge clk); m_tready = (($random & 3) != 0);
            end
            m_tready = 1'b1;
        end
    join
    settle(3*PACE_PERIOD + 200);
    end_round;
    pace_arm = 1'b0;
    check(pace_n >= 3, "did not see three fragments start under back-pressure");
    check((pace_at[1] - pace_at[0]) >= PACE_PERIOD && (pace_at[2] - pace_at[1]) >= PACE_PERIOD,
          "two fragments started closer than a pacing period");
    $display("     deltas %0d, %0d (period %0d)", pace_at[1] - pace_at[0], pace_at[2] - pace_at[1], PACE_PERIOD);
    settle(round_cycles(1));

    // ------------------------------------------------------------------ R9
    banner("R9  CFG_PROBE: ts_db, ts_issue, ts_arrive, ts_tx in the first payload beat, 4 bytes each");
    probe_on = 1'b1;
    post(1);
    start_round(64'd113);
    settle(round_cycles(1));
    end_round;
    probe_on = 1'b0;
    check(rd32(first_pl, SYNSUS_PROBE_OFF_TS_DB)     == slot_db,    "ts_db is not the slot's");
    check(rd32(first_pl, SYNSUS_PROBE_OFF_TS_ISSUE)  == slot_issue, "ts_issue is not the slot's");
    check(rd32(first_pl, SYNSUS_PROBE_OFF_TS_ARRIVE) == slot_arrive, "ts_arrive is not the slot's stamp");
    check(rd32(first_pl, SYNSUS_PROBE_OFF_TS_TX)     == {2'b10, ptp_tod[29:0]},  "ts_tx is not the PHC at admission, as a stamp");
    check(rd32(first_pl, 0) == 32'd0 && rd32(first_pl, SYNSUS_PROBE_OFF_TS_MAC_RX) == 32'd0,
          "the probe wrote outside the sender's stamps");
    settle(4);

    banner("R10 the pre-window: fragments before the control frame carry the round's id, numbered from 0, and the numbering goes on after it");
    post(3);
    base_f = frames_seen;
    boundary(64'd120);
    // synsus_core opens the pre-window at 16 ns into the round
    @(posedge clk); @(posedge clk); @(negedge clk); pre_open = 1'b1;
    settle(PACE_PERIOD + 20);              // room for one or two, not three
    @(negedge clk); pre_open = 1'b0;
    while (dut.state_reg != 2'd0) @(negedge clk);
    n_pre = frames_seen - base_f;
    check(n_pre >= 1 && n_pre <= 2, "the pre-window did not send one or two fragments");
    check(log_kind[base_f] == SYNSUS_KIND_PAYLOAD && log_round[base_f] == 64'd120 && log_frag[base_f] == 16'd0,
          "the first fragment of the pre-window is not round 120's fragment 0");
    settle(40);
    check(frames_seen == base_f + n_pre, "a fragment went out between the pre-window and the control frame");
    @(negedge clk); ctrl_win = 1'b1; post_open = 1'b1;
    settle(round_cycles(3));
    end_round;
    check(log_kind[base_f + n_pre] == SYNSUS_KIND_CTRL && log_round[base_f + n_pre] == 64'd120,
          "the control frame did not follow the pre-window's fragments, with the round's id");
    check(frames_seen == base_f + 4 && log_kind[base_f + 3] == SYNSUS_KIND_PAYLOAD && log_round[base_f + 3] == 64'd120
          && log_frag[base_f + 3] == 16'd2,
          "after the control frame the round's numbering did not go on (the third fragment is not idx 2)");
    settle(4);

    check(win_violations == 0, "the whole run: a fragment was admitted outside the payload window");

    // ------------------------------------------------------------------ report
    $display("");
    $display("================================================================");
    $display("  tb_synsus_tx_engine: %0d checks, %0d failures", checks, errors);
    $display("  ctrl=%0d pay=%0d empty=%0d overrun=%0d",
             n_ctrl_frames, n_pay_frames, n_empty, n_overrun);
    if (errors == 0) $display("  \033[32mPASS\033[0m");
    else             $display("  \033[31mFAIL\033[0m");
    $display("================================================================");
    $finish;
end

initial begin
    if (!$test$plusargs("nodump")) begin
        $dumpfile($sformatf("%s/tb_synsus_tx_engine.vcd", `SYNSUS_TB_BUILD));
        $dumpvars(0, tb_synsus_tx_engine);
    end
end

endmodule

`resetall
