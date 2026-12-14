`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * tb_synsus_presence_tracker - the counts behind our ack vector.
 *
 * WHY THIS BENCH EXISTS
 *   Our ack vector comes straight out of this module, and it is what every peer
 *   compares theirs against. A count one too high claims bytes this node does
 *   not hold; a count that moves after the boundary makes what we broadcast
 *   differ from what the verdict record reports. The cases that matter - a gap,
 *   a repeat, a fragment landing just after its round closed, an opening in the
 *   same cycle as a landing - are timing cases a three-node loop
 *   cannot produce on demand, so the module is driven by hand.
 *
 * NEGATIVE CONTROLS (edit rtl/synsus_presence_tracker.v, never this file)
 *   pl_count: drop the "pl_idx_reg == pl_have" term       5 fail (P3: a gap or a repeat counts)
 *   pl_open:  replace with 1'b1                           3 fail (P4: a late fragment counts)
 *   self_count: drop the "&& self_open" term              2 fail (P5: a late self-send counts)
 *   pl_open:  ack_open_reg -> i_ack_open                  2 fail (P13: a fragment past its freeze counts)
 *   o_sent_ack: drop the "+ 8'd1"                         3 fail (P14: a member's entry is its count + 1)
 *   o_sent_ack: ignore i_sound_set                         3 fail (P14: outside the set is 0)
 */

module tb_synsus_presence_tracker;

localparam integer SELF     = 0;
localparam integer DEPTH    = 4;

reg clk = 1'b0, rst = 1'b1;
always #2 clk = ~clk;
initial begin repeat (4) @(posedge clk); rst = 1'b0; end

integer checks = 0, errors = 0;
task check(input cond, input [8*96-1:0] msg);
begin
    checks = checks + 1;
    if (cond !== 1'b1) begin errors = errors + 1; $display("  FAIL [%0t] %0s", $time, msg); end
end
endtask

// ---------------------------------------------------------------- DUT
reg         open = 0;        reg [63:0] open_round = 0;
reg         loc_sent = 0;    reg [63:0] loc_round = 0;
reg [7:0]   pl_node = 0;   reg [63:0] pl_round = 0; reg [15:0] pl_idx = 0;
reg         pl_commit = 0;
reg  [31:0] late0 = 0;
reg  [1:0]  pipe_depth = 2'd1;  // D; the pipeline tests set it
reg         ack_open   = 1'b0;  // synsus_core's o_ack_open (the control frame mid-round); P12, P13 set it
reg  [63:0] q_round = 0;
reg  [7:0]  sound_set = 8'b0000_0111;   // the three nodes; P14 drops one
wire [63:0] prev_ack;           // o_self_row: the counts, under the full set until P14
wire [63:0] sent_ack;
wire [127:0] q_frag;
wire [31:0] late_count;
wire [31:0] q_last;
reg  [47:0] ptp_tod = 48'd0;

synsus_presence_tracker #(
    .P_ROUND_DEPTH(DEPTH)
) dut (
    .clk(clk), .rst(rst),
    .i_cfg_node_id(SELF), .i_cfg_pipe_depth(pipe_depth), .i_ack_open(ack_open),
    .i_open(open), .i_open_round_id(open_round),
    .i_local_sent(loc_sent), .i_local_round_id(loc_round),
    .i_pl_node_id(pl_node), .i_pl_round_id(pl_round), .i_pl_frag_idx(pl_idx),
    .i_pl_commit(pl_commit),
    .i_sound_set(sound_set), .o_sent_ack(sent_ack), .o_self_row(prev_ack),
    .i_q_round_id(q_round), .o_q_frag_count(q_frag),
    .o_q_last_frag_ts(q_last), .i_ptp_tod(ptp_tod),
    .o_late_count(late_count)
);

// ---------------------------------------------------------------- drivers
// Every stimulus is one cycle wide, set on the negedge.
task open_round_t(input [63:0] round);
begin
    @(negedge clk); open = 1; open_round = round;
    @(negedge clk); open = 0;
    @(negedge clk);                 // the ack's counts are registered
end
endtask

task self_sent(input [63:0] round);
begin
    @(negedge clk); loc_sent = 1; loc_round = round;
    @(negedge clk); loc_sent = 0;
end
endtask

// A fragment: its tag, three beats of nothing, commit. The tag stays until
// the next fragment's, as synsus_rx_engine holds it; the tracker reads it at
// the commit.
task fragment(input integer node, input [63:0] round, input integer idx);
begin
    @(negedge clk);
    pl_node = node; pl_round = round; pl_idx = idx;
    @(negedge clk);
    repeat (3) @(negedge clk);
    pl_commit = 1;
    @(negedge clk);
    pl_commit = 0;
end
endtask


task query(input [63:0] round);
begin
    q_round = round;
    #1;
end
endtask

function [15:0] cnt(input integer node);
    cnt = q_frag[node*16 +: 16];
endfunction

function [63:0] ack3(input [7:0] a0, input [7:0] a1, input [7:0] a2);
    ack3 = {40'd0, a2, a1, a0};
endfunction

initial begin
    @(negedge rst);
    repeat (2) @(posedge clk);

    $display("---- P1  a round counts from zero once it opens; nothing before");
    query(64'd10);
    check(q_frag == 128'd0 && prev_ack == 64'd0, "nothing is held before the first opening");
    fragment(1, 64'd10, 0);
    check(late_count == 32'd1, "a fragment before any round opened is late");
    open_round_t(64'd10);
    query(64'd10);
    check(q_frag == 128'd0, "round 10: all zero");
    check(prev_ack == 64'd0, "round 9 was never held: our ack is zero");

    $display("---- P2  peers and self count up; the ack is the previous round's vector");
    self_sent(64'd10); self_sent(64'd10);
    fragment(1, 64'd10, 0); fragment(1, 64'd10, 1); fragment(1, 64'd10, 2);
    fragment(2, 64'd10, 0);
    query(64'd10);
    check(cnt(0) == 2 && cnt(1) == 3 && cnt(2) == 1, "round 10 counts: self 2, node 1 three, node 2 one");
    check(prev_ack == 64'd0, "the open round is not in our ack yet");
    open_round_t(64'd11);
    check(prev_ack == ack3(8'd2, 8'd3, 8'd1), "after the boundary our ack is round 10's vector");
    query(64'd10);
    check(cnt(0) == 2 && cnt(1) == 3 && cnt(2) == 1, "the query reports the same counts for round 10");

    $display("---- P3  the count is a prefix: a gap stops it, a repeat does not add");
    fragment(1, 64'd11, 0);
    fragment(1, 64'd11, 2);            // fragment 1 was lost
    fragment(1, 64'd11, 3);
    query(64'd11);
    check(cnt(1) == 1, "after a gap nothing more counts");
    fragment(2, 64'd11, 0);
    fragment(2, 64'd11, 0);            // a repeat
    query(64'd11);
    check(cnt(2) == 1, "a repeat of fragment 0 is not a second fragment");
    fragment(2, 64'd11, 1);
    query(64'd11);
    check(cnt(2) == 2, "the next in order still counts after a repeat");

    $display("---- P4  only the open round counts: a fragment landing after its boundary is late");
    open_round_t(64'd12);
    fragment(1, 64'd11, 1);            // round 11 is closed
    query(64'd11);
    check(cnt(1) == 1, "a late fragment does not change round 11's count");
    check(late_count == 32'd2, "and is counted as late");
    check(prev_ack == ack3(8'd0, 8'd1, 8'd2), "our ack about round 11 is unchanged");

    $display("---- P5  our own sends count only in the open round");
    self_sent(64'd12);
    self_sent(64'd11);                 // tx still naming the round just closed
    query(64'd12);
    check(cnt(0) == 1, "one self-send in round 12");
    check(late_count == 32'd3, "a self-send for round 11 is late");
    query(64'd11);
    check(cnt(0) == 0, "and does not move round 11");

    $display("---- P6  a held round reports its counts, and its ack the same");
    fragment(1, 64'd12, 0);
    query(64'd12);
    check(cnt(1) == 1, "node 1's count is what arrived");
    open_round_t(64'd13);
    check(prev_ack == ack3(8'd1, 8'd1, 8'd0), "the ack reports the counts");
    open_round_t(64'd14);              // 14 mod 4 == 10 mod 4: round 10 is gone

    $display("---- P7  opening a round clears the slot it reuses");
    query(64'd10);
    check(q_frag == 128'd0 && q_last == 32'd0, "round 10 (counts 2, 3, 1) reads zeros once 14 took its slot");
    query(64'd14);
    check(q_frag == 128'd0, "round 14 starts at zero, round 10's counts did not leak");

    $display("---- P8  a fragment landing on the boundary cycle counts into its own round");
    @(negedge clk);
    pl_node = 2; pl_round = 64'd14; pl_idx = 0;
    @(negedge clk);
    repeat (2) @(negedge clk);
    pl_commit = 1; open = 1; open_round = 64'd15;
    @(negedge clk);
    pl_commit = 0; open = 0;
    @(negedge clk);
    query(64'd14);
    check(cnt(2) == 1, "counted into round 14, which was still open on that edge");
    check(prev_ack == ack3(8'd0, 8'd0, 8'd1), "and the ack about 14 includes it");

    $display("---- P8b last_frag_ts: when the round's latest counted peer fragment was counted");
    open_round_t(64'd16);
    query(64'd16);
    check(q_last == 32'd0, "no fragment of round 16 yet: 0");
    ptp_tod = {16'd3, 32'd500_000};
    fragment(1, 64'd16, 0);
    ptp_tod = {16'd3, 32'd700_000};
    fragment(2, 64'd16, 0);
    ptp_tod = {16'd3, 32'd900_000};
    fragment(2, 64'd16, 5);                          // out of order: not counted, not stamped
    query(64'd16);
    check(q_last == {2'b10, 30'd700_000}, "the latest COUNTED fragment's time, written bit set");
    open_round_t(64'd20);                            // reuses 16's slot
    query(64'd20);
    check(q_last == 32'd0, "a reused slot starts unstamped");

    $display("---- P10 pipeline D = 2: a round counts until the boundary into R+2; the ack is R-2's");
    pipe_depth = 2'd2;
    late0 = late_count;
    open_round_t(64'd30);
    self_sent(64'd30);
    fragment(1, 64'd30, 0);
    open_round_t(64'd31);
    fragment(1, 64'd30, 1);                          // one round late: still R's
    fragment(2, 64'd30, 0);
    fragment(2, 64'd31, 0);                          // and R+1's own, in its own slot
    self_sent(64'd30);                               // our own count is the open round's only
    query(64'd30);
    check(cnt(0) == 1 && cnt(1) == 2 && cnt(2) == 1, "round 30 counts its late fragments, not our late send");
    query(64'd31);
    check(cnt(0) == 0 && cnt(1) == 0 && cnt(2) == 1, "round 31 counts only its own");
    check(late_count == late0 + 32'd1, "the late own send is the only late one");
    open_round_t(64'd32);
    check(prev_ack == ack3(8'd1, 8'd2, 8'd1), "at the boundary into 32 the ack is round 30's");
    fragment(1, 64'd30, 2);                          // two rounds late: past D
    check(late_count == late0 + 32'd2, "a fragment of R after the boundary into R+D is late");
    query(64'd30);
    check(cnt(1) == 2, "and is not counted");
    fragment(2, 64'd31, 1);                          // R+1 still counts at R+2
    query(64'd31);
    check(cnt(2) == 2, "round 31 still counts in 32");
    open_round_t(64'd33);
    check(prev_ack == ack3(8'd0, 8'd0, 8'd2), "at 33 the ack is round 31's");

    $display("---- P11 pipeline D = 3: four slots hold R..R+3; R is read in R+3 and evicted at R+4");
    pipe_depth = 2'd3;
    open_round_t(64'd40);
    fragment(1, 64'd40, 0);
    open_round_t(64'd41);
    open_round_t(64'd42);
    fragment(1, 64'd40, 1);                          // two rounds late: inside D = 3
    fragment(2, 64'd42, 0);
    open_round_t(64'd43);
    check(prev_ack == ack3(8'd0, 8'd2, 8'd0), "at 43 the ack is round 40's, with its late fragment");
    query(64'd40);
    check(cnt(1) == 2, "the query still holds round 40 in 43 (the verdict reads it there)");
    fragment(1, 64'd40, 2);
    query(64'd40);
    check(cnt(1) == 2 && late_count == late0 + 32'd3, "three rounds late is past D = 3");
    open_round_t(64'd44);                            // reuses 40's slot
    query(64'd40);
    check(cnt(1) == 0, "round 40 is gone once 44 opens");
    check(prev_ack == ack3(8'd0, 8'd0, 8'd0), "at 44 the ack is round 41's (nothing)");
    query(64'd42);
    check(cnt(2) == 1, "round 42 is still held");
    pipe_depth = 2'd1;

    $display("---- P12 the control frame at offset x, D = 1: round R counts into R+1 until x - settle, then freezes");
    late0 = late_count;
    open_round_t(64'd50);
    fragment(1, 64'd50, 0);
    open_round_t(64'd51);
    ack_open = 1'b1;                                 // R+1, before x - settle
    fragment(1, 64'd50, 1);                          // D rounds old: still R's
    fragment(2, 64'd50, 0);
    fragment(2, 64'd51, 0);                          // R+1's own, in its own slot
    @(negedge clk);
    check(prev_ack == ack3(8'd0, 8'd2, 8'd1), "while the ack is open it includes R's fragments landing in R+1");
    query(64'd50);
    check(cnt(1) == 2 && cnt(2) == 1 && late_count == late0, "round 50 counts its fragments landing in 51 before x");
    ack_open = 1'b0;                                 // x - settle: the ack about 50 is final
    fragment(1, 64'd50, 2);
    check(late_count == late0 + 32'd1, "a fragment of R after x - settle in R+1 is late");
    @(negedge clk);
    check(prev_ack == ack3(8'd0, 8'd2, 8'd1), "and the ack does not move");
    query(64'd51);
    check(cnt(2) == 1, "round 51 counted its own fragment");
    open_round_t(64'd52);
    ack_open = 1'b1;
    fragment(2, 64'd50, 1);                          // two rounds old: past D even while the ack is open
    check(late_count == late0 + 32'd2, "the ack-open window extends D by part of a round, not more");
    ack_open = 1'b0;

    $display("---- P13 the first cycle of a round: i_ack_open already describes the new round");
    // synsus_core raises o_ack_open on the cycle of its round-start pulse, while
    // the tracker still names the previous round. D = 1: a fragment of round 60
    // stored on the first cycle of 62 is past 60's ack (it left at x in 61).
    late0 = late_count;
    open_round_t(64'd60);
    fragment(1, 64'd60, 0);
    open_round_t(64'd61);                            // x in 61 has passed: ack_open low
    @(negedge clk);
    pl_node = 1; pl_round = 64'd60; pl_idx = 1;
    @(negedge clk);
    repeat (2) @(negedge clk);
    pl_commit = 1; open = 1; open_round = 64'd62; ack_open = 1'b1;   // 62, before x
    @(negedge clk);
    pl_commit = 0; open = 0;
    query(64'd60);
    check(cnt(1) == 1, "round 60 does not count a fragment stored on the first cycle of 62");
    check(late_count == late0 + 32'd1, "it is late");
    fragment(2, 64'd61, 0);                          // from the next cycle on 61 counts in 62
    query(64'd61);
    check(cnt(2) == 1, "round 61 counts in 62 while the ack is open");
    ack_open = 1'b0;

    $display("---- P14 our ack vector: count + 1 for a member, 0 outside the set, at once");
    // Round 70: self 1, node 1 two, node 2 one. Round 71: nobody sends.
    open_round_t(64'd70);
    self_sent(64'd70);
    fragment(1, 64'd70, 0); fragment(1, 64'd70, 1);
    fragment(2, 64'd70, 0);
    open_round_t(64'd71);
    check(sent_ack == ack3(8'd2, 8'd3, 8'd2), "on the wire: each member's count + 1");
    check(prev_ack == ack3(8'd1, 8'd2, 8'd1), "the halt row: the plain counts");
    sound_set = 8'b0000_0011; #1;                   // node 2 dropped: no clock edge
    check(sent_ack == ack3(8'd2, 8'd3, 8'd0), "a node outside the set is 0 on the wire, with no register in between");
    check(prev_ack == ack3(8'd1, 8'd2, 8'd0), "and 0 in the halt row");
    sound_set = 8'b0000_0111;
    open_round_t(64'd72);
    check(sent_ack == ack3(8'd1, 8'd1, 8'd1), "a member that sent nothing is 1, never 0");
    check(prev_ack == 64'd0, "and 0 in plain counts");

    $display("---- P9  reset forgets every round");
    @(negedge clk); rst = 1; @(negedge clk); rst = 0;
    @(negedge clk);
    query(64'd14);
    check(q_frag == 128'd0 && prev_ack == 64'd0 && late_count == 32'd0, "nothing is held after reset");

    $display("");
    $display("  tb_synsus_presence_tracker: %0d checks, %0d failures", checks, errors);
    if (errors == 0) $display("  PASS"); else $display("  FAIL");
    $finish;
end

initial begin #100000; $display("WATCHDOG"); $display("  FAIL"); $finish; end

endmodule

`resetall
