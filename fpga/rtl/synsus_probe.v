`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_probe - where the last control frames were in time, for the host.
 *
 * The latency of one hop is what the round is sized by, and nothing on the
 * board measured it until this. Four instants per hop, every one a ToD on
 * the synchronised PHC so a host can subtract across cards:
 *
 *   TX_CTRL_TOD     our last control frame left synsus_tx_engine
 *   TX_MAC_TOD      the MAC finished sending our last Synsus frame (Corundum's
 *                   transmit completion carries the MAC's timestamp): the
 *                   control frame only if no fragment followed it, since
 *                   fragments carry the same transmit tag
 *   RX_MAC_TOD_k    the MAC finished receiving peer k's last accepted
 *                   control frame (the frame's receive timestamp)
 *   RX_LADDER_TOD_k it reached synsus_rx_engine's ladder
 *
 * Then, for the hop k -> us:
 *   Corundum tx  = TX_MAC_TOD(k)  - TX_CTRL_TOD(k)         read on k
 *   fabric       = RX_MAC_TOD_k   - TX_MAC_TOD(k)          across cards
 *   Corundum rx  = RX_LADDER_TOD_k - RX_MAC_TOD_k          read here
 * The two MAC timestamps come in the PHC's RELATIVE base, not ToD; here,
 * where the ToD and the relative clock are both in hand on the same cycle,
 * a MAC timestamp is turned into ToD as tod_now - (rel_now - stamp).
 *
 * Every value is the ToD's ns field alone (0..1e9-1), like the payload stamps
 * since rev104 (synsus_packet.vh): the host only ever takes differences of a few
 * microseconds, modulo the round, and the round divides a second, so the
 * seconds add nothing (synsusctl's mod_round). Until rev110p {sec[15:0], ns},
 * with the seconds in each register's HI word (16 x 16 FF and a borrow).
 *
 * Off every path: written on the side when a frame is accepted or a
 * completion returns, read only by synsus_csr (0x540).
 */

module synsus_probe #(
    // the most nodes this build serves (synsus_dataplane P_NODE_MAX): nothing is
    // kept for a peer past it, the registers read 0
    parameter integer P_NODE_MAX = 8
) (
    input  wire         clk,
    input  wire         rst,

    input  wire [31:0]  i_tod_ns,            // the ToD's ns
    input  wire [31:0]  i_rel_ns,            // the relative clock's ns

    // synsus_tx_engine: our last control frame's departure
    input  wire [31:0]  i_tx_ctrl_ns,
    // synsus_tx_mux: a Synsus transmit completion (any Synsus frame), with the MAC timestamp's ns
    input  wire         i_cpl_pulse,
    input  wire [31:0]  i_cpl_ns,

    // synsus_rx_engine: a peer's control frame was accepted at the ladder at
    // i_rx_tod, i_rx_pipe ns after the MAC timestamped it
    input  wire         i_rx_valid,
    input  wire [7:0]   i_rx_node,
    input  wire [31:0]  i_rx_ns,
    input  wire [31:0]  i_rx_pipe,

    output wire [31:0]  o_tx_ctrl_ns,
    output reg  [31:0]  o_tx_mac_ns = 32'd0,
    output wire [8*32-1:0] o_rx_mac_ns,       // peer k at [32k +: 32]
    output wire [8*32-1:0] o_rx_ladder_ns
);

// a ToD's ns minus a few microseconds, wrapping at the second
function [31:0] ns_minus(input [31:0] ns, input [31:0] d);
    reg [32:0] r;
begin
    r = {1'b0, ns} - {1'b0, d};
    ns_minus = r[32] ? r[31:0] + 32'd1_000_000_000 : r[31:0];
end
endfunction

reg [31:0] rx_mac    [0:7];
reg [31:0] rx_ladder [0:7];

integer i;
initial begin
    for (i = 0; i < 8; i = i + 1) begin
        rx_mac[i]    = 32'd0;
        rx_ladder[i] = 32'd0;
    end
end

assign o_tx_ctrl_ns = i_tx_ctrl_ns;

always @(posedge clk) begin
    if (i_cpl_pulse)
        o_tx_mac_ns <= ns_minus(i_tod_ns, i_rel_ns - i_cpl_ns);
    if (i_rx_valid && i_rx_node < P_NODE_MAX) begin
        rx_ladder[i_rx_node[2:0]] <= i_rx_ns;
        rx_mac[i_rx_node[2:0]]    <= ns_minus(i_rx_ns, i_rx_pipe);
    end
    if (rst) begin
        o_tx_mac_ns <= 32'd0;
        for (i = 0; i < 8; i = i + 1) begin
            rx_mac[i]    <= 32'd0;
            rx_ladder[i] <= 32'd0;
        end
    end
end

genvar g;
generate
    for (g = 0; g < 8; g = g + 1) begin : g_out
        assign o_rx_mac_ns[32*g +: 32]    = (g < P_NODE_MAX) ? rx_mac[g]    : 32'd0;
        assign o_rx_ladder_ns[32*g +: 32] = (g < P_NODE_MAX) ? rx_ladder[g] : 32'd0;
    end
endgenerate

endmodule

`resetall
