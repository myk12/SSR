`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * ssr_probe - where the last control frames were in time, for the host.
 *
 * The latency of one hop is what the round is sized by, and nothing on the
 * board measured it until this. Four instants per hop, every one a ToD on
 * the synchronised PHC so a host can subtract across cards:
 *
 *   TX_CTRL_TOD     our last control frame left ssr_tx_engine
 *   TX_MAC_TOD      the MAC finished sending our last SSR frame (Corundum's
 *                   transmit completion carries the MAC's timestamp): the
 *                   control frame only if no fragment followed it, since
 *                   fragments carry the same transmit tag
 *   RX_MAC_TOD_k    the MAC finished receiving peer k's last accepted
 *                   control frame (the frame's receive timestamp)
 *   RX_LADDER_TOD_k it reached ssr_rx_engine's ladder
 *
 * Then, for the hop k -> us:
 *   Corundum tx  = TX_MAC_TOD(k)  - TX_CTRL_TOD(k)         read on k
 *   fabric       = RX_MAC_TOD_k   - TX_MAC_TOD(k)          across cards
 *   Corundum rx  = RX_LADDER_TOD_k - RX_MAC_TOD_k          read here
 * The two MAC timestamps come in the PHC's RELATIVE base, not ToD; here,
 * where the ToD and the relative clock are both in hand on the same cycle,
 * a MAC timestamp is turned into ToD as tod_now - (rel_now - stamp). The
 * ns field borrows from the seconds. A ToD is {sec[15:0], ns[31:0]}: 18
 * hours without ambiguity (the payload stamps since rev104 are 4 bytes, ns
 * only: ssr_packet.vh).
 *
 * Off every path: written on the side when a frame is accepted or a
 * completion returns, read only by ssr_csr (0x540).
 */

module ssr_probe (
    input  wire         clk,
    input  wire         rst,

    input  wire [47:0]  i_tod,               // {sec[15:0], ns[31:0]}
    input  wire [31:0]  i_rel_ns,            // the relative clock's ns

    // ssr_tx_engine: our last control frame's departure
    input  wire [47:0]  i_tx_ctrl_tod,
    // ssr_tx_mux: an SSR transmit completion (any SSR frame), with the MAC timestamp's ns
    input  wire         i_cpl_pulse,
    input  wire [31:0]  i_cpl_ns,

    // ssr_rx_engine: a peer's control frame was accepted at the ladder at
    // i_rx_tod, i_rx_pipe ns after the MAC timestamped it
    input  wire         i_rx_valid,
    input  wire [7:0]   i_rx_node,
    input  wire [47:0]  i_rx_tod,
    input  wire [31:0]  i_rx_pipe,

    output wire [47:0]  o_tx_ctrl_tod,
    output reg  [47:0]  o_tx_mac_tod = 48'd0,
    output wire [8*48-1:0] o_rx_mac_tod,      // peer k at [48k +: 48]
    output wire [8*48-1:0] o_rx_ladder_tod
);

// tod minus a few microseconds, the ns field borrowing from the seconds
function [47:0] tod_minus(input [47:0] tod, input [31:0] ns);
    reg [32:0] d;
begin
    d = {1'b0, tod[31:0]} - {1'b0, ns};
    tod_minus = d[32] ? {tod[47:32] - 16'd1, d[31:0] + 32'd1_000_000_000}
                      : {tod[47:32], d[31:0]};
end
endfunction

reg [47:0] rx_mac    [0:7];
reg [47:0] rx_ladder [0:7];

integer i;
initial begin
    for (i = 0; i < 8; i = i + 1) begin
        rx_mac[i]    = 48'd0;
        rx_ladder[i] = 48'd0;
    end
end

assign o_tx_ctrl_tod = i_tx_ctrl_tod;

always @(posedge clk) begin
    if (i_cpl_pulse)
        o_tx_mac_tod <= tod_minus(i_tod, i_rel_ns - i_cpl_ns);
    if (i_rx_valid) begin
        rx_ladder[i_rx_node[2:0]] <= i_rx_tod;
        rx_mac[i_rx_node[2:0]]    <= tod_minus(i_rx_tod, i_rx_pipe);
    end
    if (rst) begin
        o_tx_mac_tod <= 48'd0;
        for (i = 0; i < 8; i = i + 1) begin
            rx_mac[i]    <= 48'd0;
            rx_ladder[i] <= 48'd0;
        end
    end
end

genvar g;
generate
    for (g = 0; g < 8; g = g + 1) begin : g_out
        assign o_rx_mac_tod[48*g +: 48]    = rx_mac[g];
        assign o_rx_ladder_tod[48*g +: 48] = rx_ladder[g];
    end
endgenerate

endmodule

`resetall
