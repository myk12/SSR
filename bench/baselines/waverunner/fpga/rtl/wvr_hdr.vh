/*
 * wvr_hdr.vh - the 128-byte header of a Waverunner frame or log message
 * (wvr_packet.vh), as a function. Included inside a module body, after
 * wvr_packet.vh. Byte i of the header is bits [8i +: 8] (Corundum's stream
 * byte order); beat 0 is bits [511:0], beat 1 bits [1023:512].
 */
function [1023:0] wvr_header(
    input [47:0] dmac,
    input [47:0] smac,
    input [7:0]  typ,
    input [7:0]  src,
    input [7:0]  dst,
    input [15:0] oplen,
    input [31:0] term,
    input [47:0] index,
    input [31:0] pterm,
    input [47:0] commit,
    input [7:0]  fault
);
    reg [1023:0] h;
    reg [15:0]   flen, iplen, udplen, csum;
    reg [31:0]   sum;
    integer      i;
begin
    flen   = 16'd128 + ((typ == WVR_T_APPEND || typ == WVR_T_REQUEST) ? oplen : 16'd0);
    iplen  = flen - 16'd14;
    udplen = flen - 16'd34;
    sum    = 32'h4500 + iplen + 32'h4000 + 32'h4011 + 32'h0A00 + {24'd0, src + 8'd1} + 32'h0A00 + {24'd0, dst + 8'd1};
    sum    = {16'd0, sum[15:0]} + {16'd0, sum[31:16]};
    sum    = {16'd0, sum[15:0]} + {16'd0, sum[31:16]};
    csum   = ~sum[15:0];
    h = 1024'd0;
    for (i = 0; i < 6; i = i + 1) begin
        h[8*i +: 8]      = dmac[8*(5-i) +: 8];
        h[8*(6+i) +: 8]  = smac[8*(5-i) +: 8];
    end
    h[8*12 +: 8] = WVR_ETHERTYPE >> 8;
    h[8*13 +: 8] = WVR_ETHERTYPE & 16'hFF;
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
    h[8*34 +: 8] = WVR_UDP_PORT >> 8;
    h[8*35 +: 8] = WVR_UDP_PORT & 16'hFF;
    h[8*36 +: 8] = WVR_UDP_PORT >> 8;
    h[8*37 +: 8] = WVR_UDP_PORT & 16'hFF;
    h[8*38 +: 8] = udplen[15:8];
    h[8*39 +: 8] = udplen[7:0];
    h[8*WVR_OFF_MAGIC  +: 8]  = WVR_MAGIC;
    h[8*WVR_OFF_TYPE   +: 8]  = typ;
    h[8*WVR_OFF_SRC    +: 8]  = src;
    h[8*WVR_OFF_DST    +: 8]  = dst;
    h[8*WVR_OFF_OPLEN  +: 16] = (typ == WVR_T_APPEND || typ == WVR_T_REQUEST) ? oplen : 16'd0;
    h[8*WVR_OFF_FAULT  +: 8]  = fault;
    h[8*WVR_OFF_TERM   +: 32] = term;
    h[8*WVR_OFF_INDEX  +: 48] = index;
    h[8*WVR_OFF_PTERM  +: 32] = pterm;
    h[8*WVR_OFF_COMMIT +: 48] = commit;
    wvr_header = h;
end
endfunction
