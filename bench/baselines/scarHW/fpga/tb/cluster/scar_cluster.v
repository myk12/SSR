`timescale 1ns / 1ps
// Three scar_dataplane replicas on one clock. Every other port is driven and
// sampled by test_scar_cluster.py through the instances (node0..node2): host
// memory, the three DMA engines, register access, the PHCs and the switch are Python.
module scar_cluster;
    reg clk = 1'b0;
    reg rst = 1'b1;
    scar_dataplane node0 (.clk(clk), .rst(rst));
    scar_dataplane node1 (.clk(clk), .rst(rst));
    scar_dataplane node2 (.clk(clk), .rst(rst));
endmodule
