`timescale 1ns / 1ps
// Five scar_dataplane replicas (t = 2), as scar_cluster.v.
module scar_cluster5;
    reg clk = 1'b0;
    reg rst = 1'b1;
    scar_dataplane node0 (.clk(clk), .rst(rst));
    scar_dataplane node1 (.clk(clk), .rst(rst));
    scar_dataplane node2 (.clk(clk), .rst(rst));
    scar_dataplane node3 (.clk(clk), .rst(rst));
    scar_dataplane node4 (.clk(clk), .rst(rst));
endmodule
