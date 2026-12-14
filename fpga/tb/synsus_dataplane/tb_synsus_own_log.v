`resetall
`timescale 1ns / 1ps
`default_nettype none
/*
 * tb_synsus_own_log - local delivery's bookkeeping, driven by hand.
 *
 *   O1  NEXT = consumer - committed slots + (head slot on the wire)
 *   O2  own_first(R) is NEXT at R's boundary; a commit reads its round's slot
 *   O3  an evaluation's halt about H, D = 1, 2, 3: U = H, sent(H .. H+D), 0 past it
 *   O4  a time fault in the open round O: U = O - D
 *   O5  a leave silent from B: U = B - D, the last round B - 1
 *   O6  a join: own_first = own_first(E), even once E's entries have started; no counts
 *   O7  a hold keeps the latches through boundaries
 *
 * The rounds are driven with a known number of entries sent in each, so every
 * expected value is a sum the bench computes itself.
 *
 * NEGATIVE CONTROL (edit rtl/synsus_own_log.v, never this file)
 *   a join's own_first = next_reg                       O6 fails
 */
module tb_synsus_own_log;

reg clk = 1'b0;
always #2 clk = ~clk;
reg rst = 1'b1;

integer checks = 0, errors = 0;
task check(input cond, input [8*96-1:0] msg);
begin
    checks = checks + 1;
    if (cond !== 1'b1) begin errors = errors + 1; $display("  FAIL [%0t] %0s", $time, msg); end
end
endtask

reg  [31:0] consumer = 32'd0;
reg  [7:0]  committed = 8'd0;
reg         head_started = 1'b0;
reg         round_start = 1'b0;
reg  [63:0] round_id = 64'd0;
reg  [1:0]  depth = 2'd1;
reg         hold = 1'b0;
reg  [63:0] commit_round = 64'd0;
wire [31:0] commit_first;
reg  [1:0]  ev_kind = 2'd0;
reg  [7:0]  ev_reason = 8'd0;
reg  [63:0] ev_round = 64'd0;
wire [31:0] ev_first, ev_counts, next;

synsus_own_log dut (
    .clk(clk), .rst(rst),
    .i_consumer(consumer), .i_committed(committed), .i_head_started(head_started),
    .i_round_start(round_start), .i_round_id(round_id), .i_cfg_pipe_depth(depth), .i_hold(hold),
    .i_commit_round_id(commit_round), .o_commit_first(commit_first),
    .i_event_kind(ev_kind), .i_event_reason(ev_reason), .i_event_round_id(ev_round),
    .o_event_first(ev_first), .o_event_counts(ev_counts), .o_next(next)
);

// The ring position before round r: base + the sum of sent() of the rounds before.
reg [31:0] pos [0:255];
reg [7:0]  sent [0:255];

// Run rounds a .. b: at each boundary the round starts, then its entries go
// out (the consumer moves; nothing else is in the buffer).
task run_rounds(input integer a, input integer b);
    integer r;
begin
    for (r = a; r <= b; r = r + 1) begin
        @(negedge clk); round_start = 1'b1; round_id = r;
        @(negedge clk); round_start = 1'b0;
        pos[r] = consumer;
        consumer = consumer + sent[r];
        repeat (3) @(negedge clk);
    end
end
endtask

function [31:0] counts4(input integer u, input integer l);
    integer k;
begin
    counts4 = 32'd0;
    for (k = 0; k < 4; k = k + 1)
        if (u + k <= l) counts4[(3-k)*8 +: 8] = sent[u + k];
end
endfunction

task ask_event(input [1:0] kind, input [7:0] reason, input [63:0] round);
begin
    @(negedge clk); ev_kind = kind; ev_reason = reason; ev_round = round;
    @(negedge clk); @(negedge clk);      // registered answer
end
endtask

integer i, d, h;
initial begin
    for (i = 0; i < 256; i = i + 1) begin sent[i] = (i * 7 + 3) % 13; pos[i] = 0; end
    repeat (3) @(negedge clk); rst = 1'b0;
    consumer = 32'hFFFF_FFF0;            // the free-running count wraps on the way

    $display("---- O1  NEXT = consumer - committed + head on the wire");
    @(negedge clk); consumer = 32'd100; committed = 8'd5; head_started = 1'b0;
    @(negedge clk); #1 check(next == 32'd95, "5 whole slots not yet gone: the next to start is consumer - 5");
    @(negedge clk); head_started = 1'b1;
    @(negedge clk); #1 check(next == 32'd96, "the head slot is on the wire: one more");
    @(negedge clk); committed = 8'd0; head_started = 1'b0; consumer = 32'hFFFF_FFF0;

    $display("---- O2  own_first(R) = NEXT at R's boundary; a commit reads its round's slot");
    run_rounds(10, 20);
    for (i = 17; i <= 20; i = i + 1) begin
        @(negedge clk); commit_round = i;
        #1 check(commit_first == pos[i], "a commit's own_first is the ring position at its round's boundary");
    end
    check(pos[18] == pos[17] + sent[17], "(the bench's own sums)");

    for (d = 1; d <= 3; d = d + 1) begin
        $display("---- O3  an evaluation's halt about H at H+D's deadline, D = %0d", d);
        depth = d;
        h = 30 + 10 * d;
        run_rounds(h - 3, h + d);
        ask_event(2'd1, 8'd1, h);
        check(ev_first == pos[h], "own_first = own_first(H)");
        check(ev_counts == counts4(h, h + d), "sent(H) .. sent(H+D), zero past H+D");
        check(ev_counts[31:24] == sent[h], "byte 48 is sent(H) (= the halt row's own count)");
    end

    $display("---- O4  a time fault in the open round O: U = O - D");
    depth = 2;
    run_rounds(80, 90);
    ask_event(2'd1, 8'd6, 64'd90);
    check(ev_first == pos[88], "own_first = own_first(O - D)");
    check(ev_counts == counts4(88, 90), "sent(O-D) .. sent(O)");

    $display("---- O5  a leave, silent from B: U = B - D, the last round B - 1");
    depth = 3;
    run_rounds(100, 110);
    ask_event(2'd2, 8'd1, 64'd111);
    check(ev_first == pos[108], "own_first = own_first(B - D)");
    check(ev_counts == counts4(108, 110), "sent(B-3) .. sent(B-1), nothing for B");
    depth = 1;
    ask_event(2'd2, 8'd2, 64'd111);
    check(ev_first == pos[110] && ev_counts == counts4(110, 110), "D = 1: one round, B - 1");

    $display("---- O6  a join: own_first = own_first(E), even once E's entries have started");
    run_rounds(140, 141);                     // E = 141, and two of its entries are already out
    ask_event(2'd3, 8'd0, 64'd141);
    check(sent[141] != 0 && next != pos[141], "(the bench: E has sent, NEXT has moved past its start)");
    check(ev_first == pos[141] && ev_counts == 32'd0, "a join says where the run starts: E's first entry");

    $display("---- O7  a hold keeps the latches through boundaries");
    depth = 2;
    run_rounds(120, 125);
    ask_event(2'd1, 8'd1, 64'd123);           // about 123, sent through 125
    check(ev_counts == counts4(123, 125), "before the hold");
    @(negedge clk); hold = 1'b1;
    // boundaries go on (a halted core's timing runs): 126 .. 129 would overwrite every slot
    run_rounds(126, 129);
    consumer = pos[126];                      // ...but nothing was sent after the halt
    @(negedge clk); @(negedge clk);
    ask_event(2'd1, 8'd1, 64'd123);
    check(ev_first == pos[123] && ev_counts == counts4(123, 125), "held: the halt's rounds are still in their slots");
    @(negedge clk); hold = 1'b0;

    $display("");
    $display("  tb_synsus_own_log: %0d checks, %0d failures", checks, errors);
    if (errors == 0) $display("  PASS"); else $display("  FAIL");
    $finish;
end

initial begin #200000; $display("WATCHDOG"); $display("  FAIL"); $finish; end

endmodule

`resetall
