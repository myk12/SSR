/*
 * scar_hdr.vh - the 64-byte first beat of a scarHW frame (scar_packet.vh), as
 * a function. Included inside a module body, after scar_packet.vh. Byte i of
 * the beat is bits [8i +: 8] (Corundum's stream byte order).
 */
function [511:0] scar_header(
    input [47:0] dmac,
    input [47:0] smac,
    input [1:0]  typ,
    input [7:0]  src,
    input [7:0]  dst,
    input [7:0]  round,
    input [7:0]  values,
    input [7:0]  hb,
    input [7:0]  locked,
    input [7:0]  vbeats,
    input [63:0] inst,
    input [7:0]  body_beats,      // beats after this one
    input [7:0]  group            // the replication group (pipelined), 0 vanilla
);
    reg [511:0] h;
    reg [15:0]  flen, iplen, udplen, csum;
    reg [31:0]  sum;
    integer     i;
begin
    flen   = {2'd0, body_beats, 6'd0} + 16'd64;
    iplen  = flen - 16'd14;
    udplen = flen - 16'd34;
    sum    = 32'h4500 + iplen + 32'h4000 + 32'h4011 + 32'h0A00 + {24'd0, src + 8'd1} + 32'h0A00 + {24'd0, dst + 8'd1};
    sum    = {16'd0, sum[15:0]} + {16'd0, sum[31:16]};
    sum    = {16'd0, sum[15:0]} + {16'd0, sum[31:16]};
    csum   = ~sum[15:0];
    h = 512'd0;
    for (i = 0; i < 6; i = i + 1) begin
        h[8*i +: 8]      = dmac[8*(5-i) +: 8];
        h[8*(6+i) +: 8]  = smac[8*(5-i) +: 8];
    end
    h[8*12 +: 8] = SCAR_ETHERTYPE >> 8;
    h[8*13 +: 8] = SCAR_ETHERTYPE & 16'hFF;
    h[8*14 +: 8] = 8'h45;
    h[8*16 +: 8] = iplen[15:8];
    h[8*17 +: 8] = iplen[7:0];
    h[8*20 +: 8] = 8'h40;                    // DF
    h[8*22 +: 8] = 8'd64;                    // TTL
    h[8*23 +: 8] = 8'd17;                    // UDP
    h[8*24 +: 8] = csum[15:8];
    h[8*25 +: 8] = csum[7:0];
    h[8*26 +: 8] = 8'd10;
    h[8*29 +: 8] = src + 8'd1;
    h[8*30 +: 8] = 8'd10;
    h[8*33 +: 8] = dst + 8'd1;
    h[8*34 +: 8] = SCAR_UDP_PORT >> 8;
    h[8*35 +: 8] = SCAR_UDP_PORT & 16'hFF;
    h[8*36 +: 8] = SCAR_UDP_PORT >> 8;
    h[8*37 +: 8] = SCAR_UDP_PORT & 16'hFF;
    h[8*38 +: 8] = udplen[15:8];
    h[8*39 +: 8] = udplen[7:0];
    h[8*SCAR_OFF_MAGIC  +: 8]  = SCAR_MAGIC;
    h[8*SCAR_OFF_TYPE   +: 8]  = {6'd0, typ};
    h[8*SCAR_OFF_SRC    +: 8]  = src;
    h[8*SCAR_OFF_DST    +: 8]  = dst;
    h[8*SCAR_OFF_ROUND  +: 8]  = round;
    h[8*SCAR_OFF_VALUES +: 8]  = values;
    h[8*SCAR_OFF_HB     +: 8]  = hb;
    h[8*SCAR_OFF_LOCKED +: 8]  = locked;
    h[8*SCAR_OFF_VBEATS +: 8]  = vbeats;
    h[8*SCAR_OFF_INST   +: 64] = inst;
    h[8*SCAR_OFF_GROUP  +: 8]  = group;
    scar_header = h;
end
endfunction
