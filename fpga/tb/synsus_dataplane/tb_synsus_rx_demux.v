`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * tb_synsus_rx_demux - which way a frame goes, and that it goes exactly one way
 *
 * D2 is the one that earns its place twice over. Byte 12 of a header is an
 * ethertype; byte 12 of a payload row is payload. Classifying every beat on its
 * own is right exactly once per frame and wrong for every beat after it - and
 * with fragmentation a frame is 65 beats, so 64 of them depend on the latch.
 * The test sends a frame whose SECOND beat looks like the other route.
 *
 * D4 is the defect this module was rewritten to fix: unknown traffic used to be
 * dropped at the app boundary with tready held high, so a plain ping to this
 * interface vanished with no back pressure and no counter moving anywhere.
 *
 * D7 and D8 are the 2026-10-16 change (THE HOST NEVER HOLDS SYNSUS UP in the RTL):
 * a stalled host side must never stall the source, Synsus's frames keep flowing,
 * and the host loses whole frames only - those that do not fit its FIFO
 * (HOST_FIFO here: 8 KiB = 128 beats, so the bench stays short; 16 KiB built).
 */

module tb_synsus_rx_demux;

localparam integer DW = 512;
localparam integer KW = DW/8;
localparam integer UW = 49;   // AU200: 48-bit PTP timestamp + 1
localparam integer IDW = 1;   // AU200: one port per interface
localparam integer DESTW = 9;   // AU200: RX_QUEUE_INDEX_WIDTH + 1
localparam integer ETH_OFF = 12;
localparam [15:0]  SYNSUS_ET  = 16'h88B5;
localparam integer CLK_P = 4;
// How long a beat may wait for tready before the bench calls it a stall.
localparam integer STALL_MAX = 64;
localparam integer HOST_FIFO = 8192;

reg clk = 1'b0, rst = 1'b1;
always #(CLK_P/2) clk = ~clk;
initial begin repeat (4) @(posedge clk); rst = 1'b0; end

// ---------------------------------------------------------------- DUT
reg  [DW-1:0]    s_tdata  = {DW{1'b0}};
reg  [KW-1:0]    s_tkeep  = {KW{1'b1}};
reg              s_tvalid = 1'b0;
wire             s_tready;
reg              s_tlast  = 1'b0;
reg  [IDW-1:0]   s_tid    = 0;
reg  [DESTW-1:0] s_tdest  = 0;
reg  [UW-1:0]    s_tuser  = {UW{1'b0}};

wire [DW-1:0]    synsus_tdata;  wire [KW-1:0] synsus_tkeep;
wire             synsus_tvalid; reg           synsus_tready = 1'b1;
wire             synsus_tlast;
wire [IDW-1:0]   synsus_tid;    wire [DESTW-1:0] synsus_tdest; wire [UW-1:0] synsus_tuser;

wire [DW-1:0]    dma_tdata;  wire [KW-1:0] dma_tkeep;
wire             dma_tvalid; reg           dma_tready = 1'b1;
wire             dma_tlast;
wire [IDW-1:0]   dma_tid;    wire [DESTW-1:0] dma_tdest; wire [UW-1:0] dma_tuser;

wire [31:0] n_synsus, n_dma, n_drop;

synsus_rx_demux #(
    .AXIS_IF_DATA_WIDTH(DW), .AXIS_IF_KEEP_WIDTH(KW),
    .AXIS_IF_RX_USER_WIDTH(UW), .AXIS_IF_RX_ID_WIDTH(IDW),
    .AXIS_IF_RX_DEST_WIDTH(DESTW),
    .P_ETHERTYPE_OFFSET_BYTES(ETH_OFF), .P_SYNSUS_ETHERTYPE(SYNSUS_ET),
    .P_HOST_FIFO_BYTES(HOST_FIFO)
) dut (
    .clk(clk), .rst(rst),
    .s_axis_rx_tdata(s_tdata), .s_axis_rx_tkeep(s_tkeep),
    .s_axis_rx_tvalid(s_tvalid), .s_axis_rx_tready(s_tready),
    .s_axis_rx_tlast(s_tlast), .s_axis_rx_tid(s_tid),
    .s_axis_rx_tdest(s_tdest), .s_axis_rx_tuser(s_tuser),

    .m_axis_synsus_tdata(synsus_tdata), .m_axis_synsus_tkeep(synsus_tkeep),
    .m_axis_synsus_tvalid(synsus_tvalid), .m_axis_synsus_tready(synsus_tready),
    .m_axis_synsus_tlast(synsus_tlast), .m_axis_synsus_tid(synsus_tid),
    .m_axis_synsus_tdest(synsus_tdest), .m_axis_synsus_tuser(synsus_tuser),

    .m_axis_dma_tdata(dma_tdata), .m_axis_dma_tkeep(dma_tkeep),
    .m_axis_dma_tvalid(dma_tvalid), .m_axis_dma_tready(dma_tready),
    .m_axis_dma_tlast(dma_tlast), .m_axis_dma_tid(dma_tid),
    .m_axis_dma_tdest(dma_tdest), .m_axis_dma_tuser(dma_tuser),

    .o_synsus_frame_count(n_synsus), .o_dma_frame_count(n_dma), .o_host_drop_count(n_drop)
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

// ---------------------------------------------------------------- monitors
// Count beats on each side, and - the property that matters most - catch any
// beat that appears on BOTH. A demux that drove both valids would deliver every
// frame twice and no single-sided count would notice.
integer synsus_beats = 0, dma_beats = 0, both_beats = 0, lost_beats = 0, dma_frames = 0;
always @(posedge clk) if (!rst) begin
    if (synsus_tvalid && synsus_tready) synsus_beats = synsus_beats + 1;
    if (dma_tvalid && dma_tready) dma_beats = dma_beats + 1;
    if (dma_tvalid && dma_tready && dma_tlast) dma_frames = dma_frames + 1;
    // Both sides offered the same beat (the host side at its FIFO's input).
    if (synsus_tvalid && dut.host_tvalid) both_beats = both_beats + 1;
    // A beat accepted upstream that reached neither side is a silent drop -
    // exactly the failure the old module had. (The host FIFO's deliberate drops
    // happen behind its input and are counted by o_host_drop_count.)
    if (s_tvalid && s_tready && !synsus_tvalid && !dut.host_tvalid)
        lost_beats = lost_beats + 1;
end

// ---------------------------------------------------------------- drivers
function [DW-1:0] mk_beat(input [15:0] et, input [31:0] tag);
begin
    mk_beat = {DW{1'b0}};
    mk_beat[ETH_OFF*8 +: 16] = {et[7:0], et[15:8]};   // big-endian on the wire
    mk_beat[64 +: 32]        = tag;
end
endfunction

// A frame of nb beats. Only beat 0 is a real header; later beats carry
// `body_et` where an ethertype would be, which is what payload actually does.
task send_frame(input [15:0] hdr_et, input [15:0] body_et, input integer nb);
    integer b, guard;
begin
    for (b = 0; b < nb; b = b + 1) begin
        @(negedge clk);
        s_tdata  = mk_beat(b == 0 ? hdr_et : body_et, b[31:0]);
        s_tvalid = 1'b1;
        s_tlast  = (b == nb-1);
        @(posedge clk);
        // BOUNDED. An unbounded `while (!s_tready)` turns a misrouted frame -
        // steered at a consumer that happens to be stalled - into a watchdog
        // timeout with nothing pointing at the cause. Four of this bench's six
        // negative controls failed that way before the guard existed.
        guard = 0;
        while (!s_tready && guard < STALL_MAX) begin
            @(posedge clk);
            guard = guard + 1;
        end
        check(s_tready, "the demux stalled the source - steered at a consumer that is not ready?");
        if (!s_tready) b = nb;      // give up on this frame rather than hang
    end
    @(negedge clk);
    s_tvalid = 1'b0;
    s_tlast  = 1'b0;
end
endtask

task settle(input integer n); begin repeat (n) @(posedge clk); end endtask

initial begin
    #200000;
    $display(""); $display("\033[31mTIMEOUT\033[0m"); $finish;
end

// ---------------------------------------------------------------- tests
integer b0, b1;

initial begin : main
    @(negedge rst); settle(2);

    // ------------------------------------------------------------------ D1
    banner("D1  a Synsus frame goes to synsus_rx_engine, and only there");
    b0 = synsus_beats; b1 = dma_beats;
    send_frame(SYNSUS_ET, 16'h0000, 4);
    settle(4);
    check(synsus_beats == b0 + 4, "the Synsus side did not receive all four beats");
    check(dma_beats == b1,     "beats of a Synsus frame leaked to the host");
    check(n_synsus == 32'd1,      "the Synsus frame was not counted");
    check(n_dma == 32'd0,      "a Synsus frame was counted as host traffic");

    // ------------------------------------------------------------------ D2
    banner("D2  the route is held to tlast, even when a payload beat looks like a header");
    // Beat 0 says Synsus; beats 1..64 carry 0x0800 (IPv4) where the ethertype
    // would be. A per-beat classifier sends beat 0 one way and 64 beats the
    // other - which is precisely what the old splitter did.
    b0 = synsus_beats; b1 = dma_beats;
    send_frame(SYNSUS_ET, 16'h0800, 65);
    settle(4);
    check(synsus_beats == b0 + 65, "a payload beat that looked like IPv4 was misrouted");
    check(dma_beats == b1,      "payload beats leaked to the host");

    // and the mirror image: a host frame whose payload looks like Synsus
    b0 = synsus_beats; b1 = dma_beats;
    send_frame(16'h0800, SYNSUS_ET, 65);
    settle(80);
    check(dma_beats == b1 + 65, "a host frame lost beats to the Synsus side");
    check(synsus_beats == b0,      "a payload beat that looked like Synsus was misrouted");

    // ------------------------------------------------------------------ D3
    banner("D3  no beat is ever delivered to both sides");
    check(both_beats == 0, "a beat was presented to synsus_rx_engine and the host at once");

    // ------------------------------------------------------------------ D4
    banner("D4  unknown traffic reaches the host instead of the floor");
    // The defect this module replaced: consensus_rx_splitter recognised exactly
    // two ethertypes and dropped the rest with tready high.
    b1 = dma_beats;
    send_frame(16'h0806, 16'h0000, 1);      // ARP
    send_frame(16'h0800, 16'h0000, 3);      // IPv4
    send_frame(16'h86DD, 16'h0000, 2);      // IPv6
    send_frame(16'h88CC, 16'h0000, 1);      // LLDP
    settle(20);
    check(dma_beats == b1 + 7, "unknown traffic did not reach the host");
    check(lost_beats == 0,     "a beat was accepted upstream and delivered nowhere");
    check(n_dma == 32'd5,      "host frames were not counted (1 from D2 + 4 here)");

    // ------------------------------------------------------------------ D5
    banner("D5  back pressure comes from the chosen side only");
    // Hold the HOST off and send a Synsus frame: it must flow, because the host's
    // tready is not in its path at all. A demux that ANDed the two readys would
    // deadlock here.
    b0 = synsus_beats;
    dma_tready = 1'b0;
    send_frame(SYNSUS_ET, 16'h0000, 4);
    settle(4);
    check(synsus_beats == b0 + 4, "a Synsus frame was blocked by the host's back pressure");
    dma_tready = 1'b1;

    // ...and the mirror: hold Synsus off, send a host frame.
    b1 = dma_beats;
    synsus_tready = 1'b0;
    send_frame(16'h0800, 16'h0000, 3);
    settle(20);
    check(dma_beats == b1 + 3, "a host frame was blocked by synsus_rx_engine's back pressure");
    synsus_tready = 1'b1;

    // ------------------------------------------------------------------ D6
    banner("D6  a stalled consumer stalls its own side and loses nothing");
    b0 = synsus_beats;
    synsus_tready = 1'b0;
    fork
        send_frame(SYNSUS_ET, 16'h0000, 4);
        begin settle(12); @(negedge clk); synsus_tready = 1'b1; end
    join
    settle(6);
    check(synsus_beats == b0 + 4, "beats were lost while the Synsus consumer was stalled");
    check(lost_beats == 0,     "a beat vanished under back pressure");

    // ------------------------------------------------------------------ D7
    banner("D7  a stalled host never stalls the source; Synsus flows; the host loses whole frames only");
    // Ten 32-beat host frames (2 KiB each) into an 8 KiB FIFO with the host held off,
    // a Synsus frame between every two: send_frame fails if s_tready ever drops.
    // Four host frames fit, six are dropped; once released the host gets exactly
    // the four, whole.
    b0 = synsus_beats; b1 = dma_frames;
    dma_tready = 1'b0;
    begin : d7
        integer k, d0, f0;
        d0 = n_drop; f0 = n_dma;
        for (k = 0; k < 10; k = k + 1) begin
            send_frame(16'h0800, 16'h0000, 32);
            send_frame(SYNSUS_ET, 16'h0000, 4);
        end
        settle(4);
        check(synsus_beats == b0 + 40,  "Synsus frames were held up behind a stalled host");
        check(n_drop - d0 == 6,      "the host FIFO did not drop exactly the six frames that do not fit");
        check(n_dma - f0 == 10,      "host frames taken were not counted (dropped ones included)");
        @(negedge clk); dma_tready = 1'b1;
        settle(200);
        check(dma_frames == b1 + 4,  "the host did not get exactly the four frames that fit");
        check(lost_beats == 0,       "a beat vanished outside the host FIFO's frame drops");
    end

    // ------------------------------------------------------------------ D8
    banner("D8  a host frame larger than the FIFO is dropped whole, without back pressure");
    begin : d8
        integer d0;
        d0 = n_drop; b1 = dma_frames;
        send_frame(16'h0800, 16'h0000, HOST_FIFO / KW + 2);
        send_frame(16'h0800, 16'h0000, 2);
        settle(40);
        check(n_drop - d0 == 1,      "the oversize host frame was not dropped");
        check(dma_frames == b1 + 1,  "the host frame after it was not delivered");
    end

    // ------------------------------------------------------------------ report
    $display("");
    $display("================================================================");
    $display("  tb_synsus_rx_demux: %0d checks, %0d failures", checks, errors);
    $display("  synsus_frames=%0d host_frames=%0d  synsus_beats=%0d host_beats=%0d  both=%0d lost=%0d",
             n_synsus, n_dma, synsus_beats, dma_beats, both_beats, lost_beats);
    if (errors == 0) $display("  \033[32mPASS\033[0m");
    else             $display("  \033[31mFAIL\033[0m");
    $display("================================================================");
    $finish;
end

initial begin
    if (!$test$plusargs("nodump")) begin
        $dumpfile($sformatf("%s/tb_synsus_rx_demux.vcd", `SYNSUS_TB_BUILD));
        $dumpvars(0, tb_synsus_rx_demux);
    end
end

endmodule

`resetall
