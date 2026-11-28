`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * tb_nm_path - nicmeas's modules along a frame's path, with Corundum's parts
 * replaced by behavioural models (the cocotb bench, ../mqnic_core_pcie_us, has
 * the real core). nicprobe's tb_np_path with nicmeas's frame, flows and
 * counters:
 *
 *   nm_gen -> nm_tx_mux (host frames mixed in) -> nm_stamp sync tx
 *     -> CDC (core -> MAC tx clock) -> nm_stamp direct tx
 *     -> MAC model: transmit timestamp at the first beat, its completion
 *        {ts, tag} back into the core clock after a while; the frame leaves
 *        WIRE_NS later on the receive MAC clock with the receive timestamp in
 *        tuser, or is dropped (the switch's loss, DROP_MOD)
 *     -> nm_stamp direct rx -> CDC (MAC rx -> core) -> nm_stamp sync rx (arrivals)
 *     -> nm_rx_sink (host frames on to a sink that applies back-pressure) -> nm_csr
 *
 * Every clock reads the same time ($time in ns), so the stamps can be checked
 * exactly. Checks:
 *   P1 every measured frame becomes one record, in order, with every stamp in
 *      path order, t_mac_rx - t_mac_tx = WIRE_NS, mac_tx_ok, t_mac_tx what the
 *      MAC model stamped, the flags and the length; on the way in, every frame
 *      carries the template, magic, seq, flags and flow, slots with zero upper
 *      bytes and the valid bits of the taps it passed (0, 1, 2 then 6, 7)
 *   P2 every host frame reaches the host sink whole and in order, no frame of
 *      ours does, and every host completion goes on while none of ours does
 *   P3 the counters: SENT = CPL = RX = REC, no drop; the flow's ARRIVED =
 *      RECEIVED = SENT, LOST = LATE = 0; another flow's counters stay 0
 *   P4 SAMPLE_MASK keeps one record in 4; CLEAR empties the FIFO and the counters
 *   P5 BURST 4 sends four back to back; COUNT stops the generator
 *   P6 PERIOD 0: a load flow back to back (t_gen one frame's beats apart at the
 *      sink), no records, its counters right
 *   P7 the switch drops every 5th frame: ARRIVED = RECEIVED = SENT - dropped,
 *      LOST = dropped, records only for what arrived
 *   P8 a second sink fed directly: gaps, reordering and duplicates in seq
 *   P9 host frames (flags bit 4) through the if tx stamp, the if rx stamp and a
 *      third sink: passed on whole, slots 9 and 8 written with their valid bits,
 *      counted, never recorded; a generated frame on the same sink is taken
 */

module tb_nm_path;

`include "nm_packet.vh"

localparam integer DW = 512, KW = 64, UW_TX = 17, UW_RX = 49;
localparam integer WIRE_NS = 1000;

reg clk = 0, mtx = 0, mrx = 0, rst = 1;
always #2 clk = ~clk;          // 250 MHz
always #1.552 mtx = ~mtx;      // ~322 MHz
always #1.549 mrx = ~mrx;      // another ~322 MHz

integer errors = 0, checks = 0;
task check(input cond, input [8*100-1:0] msg);
    begin
        checks = checks + 1;
        if (cond !== 1'b1) begin   // an X fails too
            errors = errors + 1; $display("  FAIL @%0t: %0s", $time, msg);
        end
    end
endtask

// the time in ns, moved at the half ns so that no clock edge reads it while it changes
reg [31:0] now = 0;
initial begin #0.5; forever #1 now = now + 1; end

function [31:0] rd32(input [DW-1:0] d, input integer off);
    rd32 = {d[off*8 +: 8], d[(off+1)*8 +: 8], d[(off+2)*8 +: 8], d[(off+3)*8 +: 8]};
endfunction
function [15:0] rd16(input [DW-1:0] d, input integer off);
    rd16 = {d[off*8 +: 8], d[(off+1)*8 +: 8]};
endfunction
function is_ours(input [DW-1:0] d);
    is_ours = rd16(d, NM_OFF_ETHERTYPE) == NM_ETHERTYPE && d[NM_OFF_IP_PROTO*8 +: 8] == NM_IP_PROTO
           && rd16(d, NM_OFF_UDP_DPORT) == NM_UDP_PORT && rd32(d, NM_OFF_MAGIC) == NM_MAGIC;
endfunction

// ---------------------------------------------------------------- the CSR
reg  [23:0] wr_addr = 0, rd_addr = 0;
reg  [31:0] wr_data = 0;
reg         wr_en = 0, rd_en = 0;
wire        wr_ack, rd_ack;
wire [31:0] rd_data;

task reg_write(input [23:0] a, input [31:0] d);
    begin
        @(posedge clk); wr_addr <= a; wr_data <= d; wr_en <= 1;
        @(posedge clk); while (!wr_ack) @(posedge clk);
        wr_en <= 0;
    end
endtask
reg [31:0] rv;
task reg_read(input [23:0] a);
    begin
        @(posedge clk); rd_addr <= a; rd_en <= 1;
        @(posedge clk); while (!rd_ack) @(posedge clk);
        rv = rd_data; rd_en <= 0;
    end
endtask

wire        gen_enable, gen_meas, nm_clear;
wire [2:0]  tx_port;
wire [31:0] period, jitter, count, sent, missed;
wire [7:0]  burst;
wire [15:0] len, flow;
wire [42*8-1:0] template;
wire        cap_valid;
wire [13:0] cap_seq;
wire [31:0] cap_ts;
wire        hit;
wire [3:0]  hit_flow;
wire [3:0]  tbl_flow;
wire [1:0]  tbl_word;
wire [31:0] tbl_data;
wire        rec_valid;
wire [9*32-1:0] rec_data;

nm_csr #(.PORT_COUNT(1), .IF_COUNT(1)) csr (
    .clk(clk), .rst(rst),
    .reg_wr_addr(wr_addr), .reg_wr_data(wr_data), .reg_wr_strb(4'hF), .reg_wr_en(wr_en), .reg_wr_wait(), .reg_wr_ack(wr_ack),
    .reg_rd_addr(rd_addr), .reg_rd_en(rd_en), .reg_rd_data(rd_data), .reg_rd_wait(), .reg_rd_ack(rd_ack),
    .i_now(now), .i_ptp_locked(1'b1),
    .o_gen_enable(gen_enable), .o_meas(gen_meas), .o_tx_port(tx_port), .o_period(period), .o_jitter(jitter),
    .o_burst(burst), .o_len(len), .o_count(count), .o_flow(flow), .o_template(template),
    .i_sent(sent), .i_missed(missed), .o_clear(nm_clear),
    .i_cap_valid(cap_valid), .i_cap_seq(cap_seq), .i_cap_ts(cap_ts),
    .i_hit(hit), .i_hit_flow(hit_flow),
    .o_tbl_flow(tbl_flow), .o_tbl_word(tbl_word), .i_tbl_data(tbl_data),
    .i_rec_valid(rec_valid), .i_rec_data(rec_data));

// the template the host tool would write: Ethernet, IPv4 (total length len - 14,
// protocol 17), UDP to NM_UDP_PORT with checksum 0
reg [7:0] tpl [0:41];
task set_template(input [15:0] flen);
    integer i;
    reg [31:0] wv;
    begin
        for (i = 0; i < 42; i = i + 1) tpl[i] = 8'h00;
        for (i = 0; i < 6; i = i + 1) begin tpl[i] = 8'h02 + i; tpl[6 + i] = 8'h10 + i; end
        tpl[12] = 8'h08; tpl[13] = 8'h00;
        tpl[14] = 8'h45; tpl[16] = (flen - 14) >> 8; tpl[17] = (flen - 14) & 8'hFF;
        tpl[22] = 8'h40; tpl[23] = 8'd17; tpl[24] = 8'hA5; tpl[25] = 8'h5A;   // a checksum: the host's job, carried as is
        tpl[26] = 8'd10; tpl[29] = 8'd1; tpl[30] = 8'd10; tpl[33] = 8'd2;
        tpl[34] = 8'h13; tpl[35] = 8'h88; tpl[36] = NM_UDP_PORT[15:8]; tpl[37] = NM_UDP_PORT[7:0];
        tpl[38] = (flen - 34) >> 8; tpl[39] = (flen - 34) & 8'hFF;
        for (i = 0; i < 11; i = i + 1) begin
            wv = {i*4+3 < 42 ? tpl[i*4+3] : 8'd0, i*4+2 < 42 ? tpl[i*4+2] : 8'd0, tpl[i*4+1], tpl[i*4]};
            reg_write(24'h200 + 4*i, wv);
        end
        reg_write(24'h020, flen);
    end
endtask

// ---------------------------------------------------------------- generator + host frames
wire [DW-1:0] g_tdata; wire [KW-1:0] g_tkeep; wire g_tvalid, g_tready, g_tlast; wire [UW_TX-1:0] g_tuser;
nm_gen gen (.clk(clk), .rst(rst), .i_enable(gen_enable), .i_period(period), .i_jitter_mask(jitter), .i_burst(burst),
    .i_len(len), .i_count(count), .i_template(template), .i_flags({4'd0, tx_port, gen_meas}), .i_flow(flow),
    .i_now(now), .m_axis_tdata(g_tdata), .m_axis_tkeep(g_tkeep), .m_axis_tvalid(g_tvalid), .m_axis_tready(g_tready),
    .m_axis_tlast(g_tlast), .m_axis_tuser(g_tuser), .o_sent(sent), .o_missed(missed));

// host frames: n beats, beat b byte i = (frame*7 + b*13 + i), tag {1, frame[4:0]}
reg  [DW-1:0] h_tdata = 0; reg h_tvalid = 0, h_tlast = 0; reg [UW_TX-1:0] h_tuser = 0; wire h_tready;
reg  host_on = 0;
integer h_frame = 0, h_beat = 0, h_beats = 3;
function [DW-1:0] host_beat(input integer f, input integer b);
    integer i;
    begin
        for (i = 0; i < KW; i = i + 1) host_beat[i*8 +: 8] = (f * 7 + b * 13 + i) & 8'hFF;
        if (b == 0) host_beat[12*8 +: 16] = 16'h0008;   // IPv4, but never our port and magic
    end
endfunction
always @(posedge clk) begin
    if (!h_tvalid) begin
        if (host_on && ($random & 7) == 0) begin
            h_beats = 1 + ($random & 3); h_beat = 0;
            h_tvalid <= 1; h_tdata <= host_beat(h_frame, 0); h_tlast <= (h_beats == 1);
            h_tuser  <= {1'b1, 10'd0, h_frame[4:0], 1'b0};
        end
    end else if (h_tready) begin
        if (h_tlast) begin
            h_frame = h_frame + 1; h_tvalid <= 0;
        end else begin
            h_beat = h_beat + 1;
            h_tdata <= host_beat(h_frame, h_beat); h_tlast <= (h_beat == h_beats - 1);
        end
    end
end

wire [DW-1:0] mx_tdata; wire [KW-1:0] mx_tkeep; wire mx_tvalid, mx_tready, mx_tlast; wire [UW_TX-1:0] mx_tuser;
nm_tx_mux #(.USER_WIDTH(UW_TX)) mux (.clk(clk), .rst(rst),
    .s_axis_host_tdata(h_tdata), .s_axis_host_tkeep({KW{1'b1}}), .s_axis_host_tvalid(h_tvalid), .s_axis_host_tready(h_tready),
    .s_axis_host_tlast(h_tlast), .s_axis_host_tid(1'b0), .s_axis_host_tdest(1'b0), .s_axis_host_tuser(h_tuser),
    .s_axis_gen_tdata(g_tdata), .s_axis_gen_tkeep(g_tkeep), .s_axis_gen_tvalid(g_tvalid), .s_axis_gen_tready(g_tready),
    .s_axis_gen_tlast(g_tlast), .s_axis_gen_tuser(g_tuser),
    .m_axis_tdata(mx_tdata), .m_axis_tkeep(mx_tkeep), .m_axis_tvalid(mx_tvalid), .m_axis_tready(mx_tready),
    .m_axis_tlast(mx_tlast), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(mx_tuser));

wire [DW-1:0] st_tdata; wire [KW-1:0] st_tkeep; wire st_tvalid, st_tlast; wire [UW_TX-1:0] st_tuser; reg st_tready = 1;
nm_stamp #(.USER_WIDTH(UW_TX), .SLOT(NM_SLOT_SYNC_TX)) sync_tx (.clk(clk), .rst(rst), .i_now(now),
    .s_axis_tdata(mx_tdata), .s_axis_tkeep(mx_tkeep), .s_axis_tvalid(mx_tvalid), .s_axis_tready(mx_tready),
    .s_axis_tlast(mx_tlast), .s_axis_tuser(mx_tuser),
    .m_axis_tdata(st_tdata), .m_axis_tkeep(st_tkeep), .m_axis_tvalid(st_tvalid), .m_axis_tready(st_tready),
    .m_axis_tlast(st_tlast), .m_axis_tuser(st_tuser), .o_hit(), .o_flow());

// ---------------------------------------------------------------- CDC core -> MAC tx (a beat queue)
localparam integer Q = 8192;
reg [DW+KW+1+UW_TX-1:0] q1 [0:Q-1]; reg [31:0] q1t [0:Q-1]; integer q1w = 0, q1r = 0;
always @(posedge clk) begin
    st_tready <= (q1w - q1r) < Q - 8;
    if (st_tvalid && st_tready) begin q1[q1w % Q] = {st_tdata, st_tkeep, st_tlast, st_tuser}; q1t[q1w % Q] = now; q1w = q1w + 1; end
end
reg  [DW-1:0] dt_in_tdata; reg [KW-1:0] dt_in_tkeep; reg dt_in_tvalid = 0, dt_in_tlast; reg [UW_TX-1:0] dt_in_tuser;
wire dt_in_tready;
always @(posedge mtx) begin
    if (!dt_in_tvalid || dt_in_tready) begin
        if (q1r < q1w && now >= q1t[q1r % Q] + 8) begin   // the synchroniser's lag
            {dt_in_tdata, dt_in_tkeep, dt_in_tlast, dt_in_tuser} <= q1[q1r % Q]; q1r = q1r + 1; dt_in_tvalid <= 1;
        end else
            dt_in_tvalid <= 0;
    end
end

wire [DW-1:0] dt_tdata; wire [KW-1:0] dt_tkeep; wire dt_tvalid, dt_tlast; wire [UW_TX-1:0] dt_tuser;
nm_stamp #(.USER_WIDTH(UW_TX), .SLOT(NM_SLOT_DIRECT_TX)) direct_tx (.clk(mtx), .rst(rst), .i_now(now),
    .s_axis_tdata(dt_in_tdata), .s_axis_tkeep(dt_in_tkeep), .s_axis_tvalid(dt_in_tvalid), .s_axis_tready(dt_in_tready),
    .s_axis_tlast(dt_in_tlast), .s_axis_tuser(dt_in_tuser),
    .m_axis_tdata(dt_tdata), .m_axis_tkeep(dt_tkeep), .m_axis_tvalid(dt_tvalid), .m_axis_tready(1'b1),
    .m_axis_tlast(dt_tlast), .m_axis_tuser(dt_tuser), .o_hit(), .o_flow());

// ---------------------------------------------------------------- the MAC model
// transmit: stamp the first beat, queue the completion, and the beats WIRE_NS later;
// with drop_mod > 0 a frame of ours with seq % drop_mod == 1 never reaches the receiver
reg [31:0] mac_tx_ts [0:65535];   // by seq, what the MAC stamped (for the check)
reg [DW+KW+1+64-1:0] wq [0:Q-1]; integer wqw = 0, wqr = 0;   // {beat, keep, last, rx time}
reg [47:0] cq [0:Q-1]; integer cqw = 0, cqr = 0;             // {tag, ts ns}
reg        mt_sop = 1, mt_drop = 0; reg [31:0] mt_ts;
integer    drop_mod = 0, dropped = 0;
always @(posedge mtx) begin
    if (dt_tvalid) begin
        if (mt_sop) begin
            mt_ts = now;
            cq[cqw % Q] = {dt_tuser[16:1], mt_ts}; cqw = cqw + 1;
            mt_drop = 0;
            if (is_ours(dt_tdata)) begin
                mac_tx_ts[rd32(dt_tdata, NM_OFF_SEQ_LO) & 16'hFFFF] = mt_ts;
                if (drop_mod > 0 && rd32(dt_tdata, NM_OFF_SEQ_LO) % drop_mod == 1) begin
                    mt_drop = 1; dropped = dropped + 1;
                end
            end
        end
        if (!mt_drop) begin
            wq[wqw % Q] = {dt_tdata, dt_tkeep, dt_tlast, 32'd0, mt_ts + WIRE_NS}; wqw = wqw + 1;
        end
        mt_sop = dt_tlast;
    end
end
// completions into the core clock, a while later
reg  [31:0] cpl_ts; reg [15:0] cpl_tag; reg cpl_valid = 0; wire cpl_ready;
wire [47:0] cpl_m_ts; wire [15:0] cpl_m_tag; wire cpl_m_valid; reg cpl_m_ready = 1;
always @(posedge clk) begin
    if (cpl_valid && cpl_ready) cpl_valid <= 0;
    if ((!cpl_valid || cpl_ready) && cqr < cqw && now > cq[cqr % Q][31:0] + 200) begin
        {cpl_tag, cpl_ts} <= cq[cqr % Q]; cqr = cqr + 1; cpl_valid <= 1;
    end
    cpl_m_ready <= ($random & 3) != 0;
end
nm_cpl_split cpl (.clk(clk), .rst(rst),
    .s_axis_cpl_ts({cpl_ts, 16'h0}), .s_axis_cpl_tag(cpl_tag), .s_axis_cpl_valid(cpl_valid), .s_axis_cpl_ready(cpl_ready),
    .m_axis_cpl_ts(cpl_m_ts), .m_axis_cpl_tag(cpl_m_tag), .m_axis_cpl_valid(cpl_m_valid), .m_axis_cpl_ready(cpl_m_ready),
    .o_cap_valid(cap_valid), .o_cap_seq(cap_seq), .o_cap_ts_ns(cap_ts));
integer host_cpl = 0, ours_cpl_leaked = 0;
always @(posedge clk) if (cpl_m_valid && cpl_m_ready) begin
    if (cpl_m_tag[15]) host_cpl = host_cpl + 1; else ours_cpl_leaked = ours_cpl_leaked + 1;
end

// receive: the beats leave on the rx MAC clock at their time, the first with tuser = {ts, bad}
reg  [DW-1:0] mr_tdata; reg [KW-1:0] mr_tkeep; reg mr_tvalid = 0, mr_tlast; reg [UW_RX-1:0] mr_tuser; reg mr_sop = 1;
reg  [31:0] mr_t;
always @(posedge mrx) begin
    mr_tvalid <= 0;
    if (wqr < wqw && now >= wq[wqr % Q][31:0]) begin
        mr_t = wq[wqr % Q][31:0];
        {mr_tdata, mr_tkeep, mr_tlast} <= wq[wqr % Q][DW+KW+1+64-1:64];
        if (mr_sop) mr_tuser <= {mr_t, 16'h0, 1'b0};
        mr_sop = wq[wqr % Q][64]; wqr = wqr + 1;
        mr_tvalid <= 1;
    end
end

wire [DW-1:0] dr_tdata; wire [KW-1:0] dr_tkeep; wire dr_tvalid, dr_tlast; wire [UW_RX-1:0] dr_tuser;
nm_stamp #(.USER_WIDTH(UW_RX), .SLOT(NM_SLOT_DIRECT_RX)) direct_rx (.clk(mrx), .rst(rst), .i_now(now),
    .s_axis_tdata(mr_tdata), .s_axis_tkeep(mr_tkeep), .s_axis_tvalid(mr_tvalid), .s_axis_tready(),
    .s_axis_tlast(mr_tlast), .s_axis_tuser(mr_tuser),
    .m_axis_tdata(dr_tdata), .m_axis_tkeep(dr_tkeep), .m_axis_tvalid(dr_tvalid), .m_axis_tready(1'b1),
    .m_axis_tlast(dr_tlast), .m_axis_tuser(dr_tuser), .o_hit(), .o_flow());

// CDC MAC rx -> core
reg [DW+KW+1+UW_RX-1:0] q2 [0:Q-1]; reg [31:0] q2t [0:Q-1]; integer q2w = 0, q2r = 0;
always @(posedge mrx) if (dr_tvalid) begin q2[q2w % Q] = {dr_tdata, dr_tkeep, dr_tlast, dr_tuser}; q2t[q2w % Q] = now; q2w = q2w + 1; end
reg  [DW-1:0] sr_in_tdata; reg [KW-1:0] sr_in_tkeep; reg sr_in_tvalid = 0, sr_in_tlast; reg [UW_RX-1:0] sr_in_tuser;
wire sr_in_tready;
always @(posedge clk) begin
    if (!sr_in_tvalid || sr_in_tready) begin
        if (q2r < q2w && now >= q2t[q2r % Q] + 8) begin
            {sr_in_tdata, sr_in_tkeep, sr_in_tlast, sr_in_tuser} <= q2[q2r % Q]; q2r = q2r + 1; sr_in_tvalid <= 1;
        end else
            sr_in_tvalid <= 0;
    end
end

wire [DW-1:0] sr_tdata; wire [KW-1:0] sr_tkeep; wire sr_tvalid, sr_tready, sr_tlast; wire [UW_RX-1:0] sr_tuser;
nm_stamp #(.USER_WIDTH(UW_RX), .SLOT(NM_SLOT_SYNC_RX)) sync_rx (.clk(clk), .rst(rst), .i_now(now),
    .s_axis_tdata(sr_in_tdata), .s_axis_tkeep(sr_in_tkeep), .s_axis_tvalid(sr_in_tvalid), .s_axis_tready(sr_in_tready),
    .s_axis_tlast(sr_in_tlast), .s_axis_tuser(sr_in_tuser),
    .m_axis_tdata(sr_tdata), .m_axis_tkeep(sr_tkeep), .m_axis_tvalid(sr_tvalid), .m_axis_tready(sr_tready),
    .m_axis_tlast(sr_tlast), .m_axis_tuser(sr_tuser), .o_hit(hit), .o_flow(hit_flow));

// every frame of ours as the sink sees it: beat 0's fields, beat 1's slots and valid bits
reg  [DW-1:0] mon_b0; reg mon_ours = 0; integer mon_beat = 0, mon_frames = 0, mon_bad = 0;
reg  [1:0] exp_meas;
integer s;
reg mon_ok;
always @(posedge clk) begin
    if (sr_tvalid && sr_tready) begin
        if (mon_beat == 0) begin
            mon_b0 = sr_tdata; mon_ours = is_ours(sr_tdata);
            if (mon_ours) begin
                mon_ok = 1;
                for (s = 0; s < 42; s = s + 1) if (sr_tdata[s*8 +: 8] !== tpl[s]) mon_ok = 0;
                if (rd16(sr_tdata, NM_OFF_VER) !== NM_VER || rd16(sr_tdata, NM_OFF_HDR_LEN) !== NM_HDR_LEN) mon_ok = 0;
                if (rd32(sr_tdata, NM_OFF_SEQ) !== 32'd0) mon_ok = 0;             // the seq's upper half
                if (rd16(sr_tdata, NM_OFF_FLAGS) !== {8'd0, 4'd0, tx_port, gen_meas}) mon_ok = 0;
                if (rd16(sr_tdata, NM_OFF_FLOW) !== flow) mon_ok = 0;
                if (rd16(sr_tdata, 62) !== 16'd0) mon_ok = 0;
                if (!mon_ok) mon_bad = mon_bad + 1;
            end
        end else if (mon_beat == 1 && mon_ours) begin
            mon_ok = 1;
            if (rd32(sr_tdata, NM_OFF_VALID - KW) !== 32'h000000C7) mon_ok = 0;   // slots 0, 1, 2, 6, 7
            for (s = 0; s < 10; s = s + 1)
                if (rd16(sr_tdata, NM_OFF_SLOT0 + 6*s - KW) !== 16'd0) mon_ok = 0;
            for (s = 3; s < 6; s = s + 1)
                if (rd32(sr_tdata, NM_OFF_SLOT0 + 6*s + 2 - KW) !== 32'd0) mon_ok = 0;   // nobody writes 3, 4, 5
            if (!mon_ok) mon_bad = mon_bad + 1;
            mon_frames = mon_frames + 1;
        end
        mon_beat = sr_tlast ? 0 : mon_beat + 1;
    end
end

wire [DW-1:0] hs_tdata; wire hs_tvalid, hs_tlast; reg hs_tready = 1;
nm_rx_sink #(.USER_WIDTH(UW_RX), .IF_INDEX(3'd1)) sink (.clk(clk), .rst(rst), .i_now(now), .i_clear(nm_clear),
    .s_axis_tdata(sr_tdata), .s_axis_tkeep(sr_tkeep), .s_axis_tvalid(sr_tvalid), .s_axis_tready(sr_tready),
    .s_axis_tlast(sr_tlast), .s_axis_tid(1'b0), .s_axis_tdest(9'd0), .s_axis_tuser(sr_tuser),
    .m_axis_tdata(hs_tdata), .m_axis_tkeep(), .m_axis_tvalid(hs_tvalid), .m_axis_tready(hs_tready),
    .m_axis_tlast(hs_tlast), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
    .i_rd_flow(tbl_flow), .i_rd_word(tbl_word), .o_rd_data(tbl_data),
    .o_rec_valid(rec_valid), .o_rec_data(rec_data));

// the host's sink: back-pressure, and every beat checked against what was sent
integer hr_frame = 0, hr_beat = 0, host_bad = 0, ours_leaked = 0;
always @(posedge clk) begin
    hs_tready <= ($random & 3) != 0;
    if (hs_tvalid && hs_tready) begin
        if (hr_beat == 0 && is_ours(hs_tdata)) ours_leaked = ours_leaked + 1;
        else if (hs_tdata != host_beat(hr_frame, hr_beat)) host_bad = host_bad + 1;
        if (hs_tlast) begin hr_frame = hr_frame + 1; hr_beat = 0; end else hr_beat = hr_beat + 1;
    end
end

// the generator's frame starts (P6: back to back = one frame's beats apart)
integer g_beat = 0, g_frames = 0; reg [31:0] g_first = 0, g_last = 0;
always @(posedge clk) if (g_tvalid && g_tready) begin
    if (g_beat == 0) begin
        if (g_frames == 0) g_first = now;
        g_last = now; g_frames = g_frames + 1;
    end
    g_beat = g_tlast ? 0 : g_beat + 1;
end

// ---------------------------------------------------------------- P8's sink, fed directly
reg  [DW-1:0] p8_tdata = 0; reg p8_tvalid = 0, p8_tlast = 0; reg p8_clear = 0;
reg  [3:0] p8_flow = 0; reg [1:0] p8_word = 0; wire [31:0] p8_data;
nm_rx_sink #(.USER_WIDTH(UW_RX)) sink8 (.clk(clk), .rst(rst), .i_now(now), .i_clear(p8_clear),
    .s_axis_tdata(p8_tdata), .s_axis_tkeep({KW{1'b1}}), .s_axis_tvalid(p8_tvalid), .s_axis_tready(),
    .s_axis_tlast(p8_tlast), .s_axis_tid(1'b0), .s_axis_tdest(9'd0), .s_axis_tuser({UW_RX{1'b0}}),
    .m_axis_tdata(), .m_axis_tkeep(), .m_axis_tvalid(), .m_axis_tready(1'b1),
    .m_axis_tlast(), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
    .i_rd_flow(p8_flow), .i_rd_word(p8_word), .o_rd_data(p8_data),
    .o_rec_valid(), .o_rec_data());
task p8_frame(input [3:0] f, input [31:0] sq);
    integer i;
    begin
        p8_tdata = 0;
        for (i = 0; i < 42; i = i + 1) p8_tdata[i*8 +: 8] = tpl[i];
        p8_tdata[NM_OFF_MAGIC*8 +: 32]  = {NM_MAGIC[7:0], NM_MAGIC[15:8], NM_MAGIC[23:16], NM_MAGIC[31:24]};
        p8_tdata[NM_OFF_SEQ_LO*8 +: 32] = {sq[7:0], sq[15:8], sq[23:16], sq[31:24]};
        p8_tdata[(NM_OFF_FLOW+1)*8 +: 8] = {4'd0, f};
        @(posedge clk); p8_tvalid <= 1; p8_tlast <= 0;
        @(posedge clk); p8_tdata <= 0; p8_tlast <= 1;
        @(posedge clk); p8_tvalid <= 0; p8_tlast <= 0;
    end
endtask
task p8_read(input [3:0] f, input [1:0] wd);
    begin p8_flow = f; p8_word = wd; #1; rv = p8_data; end
endtask

// ---------------------------------------------------------------- P9: if tx stamp -> if rx stamp -> sink
reg  [DW-1:0] p9_tdata = 0; reg p9_tvalid = 0, p9_tlast = 0;
wire [DW-1:0] p9a_tdata, p9b_tdata, p9o_tdata; wire p9a_tvalid, p9a_tlast, p9b_tvalid, p9b_tlast, p9o_tvalid, p9o_tlast;
wire p9a_tready, p9b_tready;
reg  [3:0] p9_flow = 0; reg [1:0] p9_word = 0; wire [31:0] p9_data; wire p9_rec;
nm_stamp #(.USER_WIDTH(1), .SLOT(NM_SLOT_IF_TX)) p9_txs (.clk(clk), .rst(rst), .i_now(now),
    .s_axis_tdata(p9_tdata), .s_axis_tkeep({KW{1'b1}}), .s_axis_tvalid(p9_tvalid), .s_axis_tready(),
    .s_axis_tlast(p9_tlast), .s_axis_tuser(1'b0),
    .m_axis_tdata(p9a_tdata), .m_axis_tkeep(), .m_axis_tvalid(p9a_tvalid), .m_axis_tready(p9a_tready),
    .m_axis_tlast(p9a_tlast), .m_axis_tuser(), .o_hit(), .o_flow());
nm_stamp #(.USER_WIDTH(1), .SLOT(NM_SLOT_IF_RX)) p9_rxs (.clk(clk), .rst(rst), .i_now(now + 32'd1000),
    .s_axis_tdata(p9a_tdata), .s_axis_tkeep({KW{1'b1}}), .s_axis_tvalid(p9a_tvalid), .s_axis_tready(p9a_tready),
    .s_axis_tlast(p9a_tlast), .s_axis_tuser(1'b0),
    .m_axis_tdata(p9b_tdata), .m_axis_tkeep(), .m_axis_tvalid(p9b_tvalid), .m_axis_tready(p9b_tready),
    .m_axis_tlast(p9b_tlast), .m_axis_tuser(), .o_hit(), .o_flow());
nm_rx_sink #(.USER_WIDTH(UW_RX)) sink9 (.clk(clk), .rst(rst), .i_now(now), .i_clear(1'b0),
    .s_axis_tdata(p9b_tdata), .s_axis_tkeep({KW{1'b1}}), .s_axis_tvalid(p9b_tvalid), .s_axis_tready(p9b_tready),
    .s_axis_tlast(p9b_tlast), .s_axis_tid(1'b0), .s_axis_tdest(9'd0), .s_axis_tuser({UW_RX{1'b0}}),
    .m_axis_tdata(p9o_tdata), .m_axis_tkeep(), .m_axis_tvalid(p9o_tvalid), .m_axis_tready(1'b1),
    .m_axis_tlast(p9o_tlast), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
    .i_rd_flow(p9_flow), .i_rd_word(p9_word), .o_rd_data(p9_data),
    .o_rec_valid(p9_rec), .o_rec_data());
integer p9_out_frames = 0, p9_out_beats = 0, p9_recs = 0, p9_bad = 0;
reg [31:0] p9_t0 = 0;   // now at the frame's first beat into the chain
always @(posedge clk) begin
    if (p9_rec) p9_recs <= p9_recs + 1;
    if (p9o_tvalid) begin
        p9_out_beats <= p9_out_beats + 1;
        if (p9o_tlast) p9_out_frames <= p9_out_frames + 1;
        // beat 1: valid bits 8 and 9 (the slots' values are checked in host order below)
        if (!p9o_tlast) begin
            if (p9o_tdata[(NM_OFF_FLAGS+1)*8 + NM_FLAG_HOST] != 1'b1) p9_bad <= p9_bad + 1;
        end else begin
            if ((p9o_tdata[(NM_OFF_VALID - KW)*8 +: 32] & 32'h00030000) != 32'h00030000) p9_bad <= p9_bad + 1;
        end
    end
end
// the rx stamp, read back in host order from the passed frame
reg [31:0] p9_if_rx = 0, p9_if_tx = 0;
always @(posedge clk) if (p9o_tvalid && p9o_tlast) begin
    p9_if_tx <= {p9o_tdata[(NM_OFF_SLOT0 + 6*NM_SLOT_IF_TX + 2 - KW)*8 +: 8], p9o_tdata[(NM_OFF_SLOT0 + 6*NM_SLOT_IF_TX + 3 - KW)*8 +: 8],
                 p9o_tdata[(NM_OFF_SLOT0 + 6*NM_SLOT_IF_TX + 4 - KW)*8 +: 8], p9o_tdata[(NM_OFF_SLOT0 + 6*NM_SLOT_IF_TX + 5 - KW)*8 +: 8]};
    p9_if_rx <= {p9o_tdata[(NM_OFF_SLOT0 + 6*NM_SLOT_IF_RX + 2 - KW)*8 +: 8], p9o_tdata[(NM_OFF_SLOT0 + 6*NM_SLOT_IF_RX + 3 - KW)*8 +: 8],
                 p9o_tdata[(NM_OFF_SLOT0 + 6*NM_SLOT_IF_RX + 4 - KW)*8 +: 8], p9o_tdata[(NM_OFF_SLOT0 + 6*NM_SLOT_IF_RX + 5 - KW)*8 +: 8]};
end
task p9_frame(input [3:0] f, input [31:0] sq, input host);
    integer i;
    begin
        p9_tdata = 0;
        for (i = 0; i < 42; i = i + 1) p9_tdata[i*8 +: 8] = tpl[i];
        p9_tdata[NM_OFF_MAGIC*8 +: 32]  = {NM_MAGIC[7:0], NM_MAGIC[15:8], NM_MAGIC[23:16], NM_MAGIC[31:24]};
        p9_tdata[NM_OFF_SEQ_LO*8 +: 32] = {sq[7:0], sq[15:8], sq[23:16], sq[31:24]};
        p9_tdata[(NM_OFF_FLAGS+1)*8 +: 8] = host ? 8'h10 : 8'h01;
        p9_tdata[(NM_OFF_FLOW+1)*8 +: 8] = {4'd0, f};
        @(posedge clk); p9_tvalid <= 1; p9_tlast <= 0; p9_t0 <= now;
        @(posedge clk); p9_tdata <= 0; p9_tlast <= 1;
        @(posedge clk); p9_tvalid <= 0; p9_tlast <= 0;
    end
endtask

// ---------------------------------------------------------------- reading the records and counters
reg [31:0] w [0:9];
integer level, n, j, last_seq, recs;
task drain(input integer expect_step, output integer got);
    begin
        got = 0;
        reg_read(24'h100); level = rv;
        for (n = 0; n < level; n = n + 1) begin
            for (j = 0; j < 10; j = j + 1) begin reg_read(24'h110 + 4 * j); w[j] = rv; end
            reg_write(24'h104, 1);
            check(last_seq < 0 || (expect_step > 0 ? w[0] == last_seq + expect_step : w[0] > last_seq), "P1: records in seq order");
            last_seq = w[0];
            check(w[1][31] == 1'b1, "P1: mac_tx_ok");
            check(w[1][29:27] == 3'd1, "P1: the receiving interface");
            check(w[1][23:16] == 8'h01, "P1: the flags (measured, port 0)");
            check(w[1][15:0] == len, "P1: the frame length");
            check(w[2] <= w[3] && w[3] < w[4] && w[4] <= w[5] && w[5] < w[6] && w[6] <= w[7] && w[7] < w[8] && w[8] <= w[9],
                  "P1: t_gen <= sync_tx < direct_tx <= mac_tx < mac_rx <= direct_rx < sync_rx <= if_rx");
            check(w[6] - w[5] == WIRE_NS, "P1: t_mac_rx - t_mac_tx = the wire");
            check(w[5] == mac_tx_ts[w[0] & 16'hFFFF], "P1: t_mac_tx is the MAC's stamp");
            check(w[3] - w[2] < 40 && w[9] - w[8] < 40, "P1: no wait between gen / sync tx and sync rx / if rx");
            got = got + 1;
        end
    end
endtask
task flow_counts(input [3:0] f, output [31:0] arr, output [31:0] rcv, output [31:0] lst, output [31:0] lat);
    begin
        reg_read(24'h400 + 16*f + 0); arr = rv;
        reg_read(24'h400 + 16*f + 4); rcv = rv;
        reg_read(24'h400 + 16*f + 8); lst = rv;
        reg_read(24'h400 + 16*f + 12); lat = rv;
    end
endtask

integer got, total, k;
reg [31:0] c_arr, c_rcv, c_lst, c_lat;
initial begin
    repeat (10) @(posedge clk); rst <= 0; repeat (10) @(posedge clk);
    reg_read(24'h000); check(rv == 32'h4E4D4501, "the ID register");

    $display("[P1-P3] 200 measured frames of 1024 B every 2 us, flow 5, with host frames mixed in");
    host_on = 1;
    set_template(1024);
    reg_write(24'h014, 500); reg_write(24'h018, 63); reg_write(24'h024, 200); reg_write(24'h028, 5);
    reg_write(24'h010, 32'h3);
    last_seq = -1; total = 0;
    repeat (40) begin #12000; drain(1, got); total = total + got; end
    #20000; drain(1, got); total = total + got;
    reg_write(24'h010, 32'h2);
    host_on = 0; #5000;
    check(total == 200, "P1: 200 records");
    check(mon_frames == 200 && mon_bad == 0, "P1: every frame's header, slots and valid bits");
    reg_read(24'h040); check(rv == 200, "P3: SENT 200");
    reg_read(24'h048); check(rv == 200, "P3: CPL 200");
    reg_read(24'h050); check(rv == 200, "P3: RX 200");
    reg_read(24'h054); check(rv == 200, "P3: REC 200");
    reg_read(24'h058); check(rv == 0, "P3: REC_DROP 0");
    flow_counts(5, c_arr, c_rcv, c_lst, c_lat);
    check(c_arr == 200 && c_rcv == 200 && c_lst == 0 && c_lat == 0, "P3: flow 5 ARRIVED 200 RECEIVED 200 LOST 0 LATE 0");
    flow_counts(4, c_arr, c_rcv, c_lst, c_lat);
    check(c_arr == 0 && c_rcv == 0 && c_lst == 0 && c_lat == 0, "P3: flow 4 untouched");
    check(ours_leaked == 0, "P2: no frame of ours reached the host");
    check(host_bad == 0, "P2: every host beat as sent");
    check(hr_frame == h_frame, "P2: every host frame reached the host");
    check(ours_cpl_leaked == 0, "P2: no completion of ours reached the interface");
    check(host_cpl == h_frame, "P2: every host completion went on");
    $display("        %0d records, %0d host frames, %0d host completions", total, hr_frame, host_cpl);

    $display("[P4] SAMPLE_MASK 3: one record in 4, 128-B frames; CLEAR");
    reg_write(24'h010, 32'h100);
    flow_counts(5, c_arr, c_rcv, c_lst, c_lat);
    check(c_arr == 0 && c_rcv == 0, "P4: CLEAR zeroes the flow counters");
    reg_write(24'h038, 3); set_template(128); reg_write(24'h024, 40);
    reg_write(24'h010, 32'h3);
    last_seq = -1; total = 0;
    #100000; drain(4, got); total = got;
    reg_write(24'h010, 32'h2);
    check(total == 10, "P4: 10 of 40 recorded");
    reg_write(24'h024, 8); reg_write(24'h010, 32'h3); #30000; reg_write(24'h010, 32'h2);
    reg_read(24'h100); check(rv == 2, "P4: 2 records waiting");
    reg_write(24'h010, 32'h100);
    reg_read(24'h100); check(rv == 0, "P4: CLEAR empties the FIFO");
    reg_write(24'h038, 0);

    $display("[P5] BURST 4: back to back; COUNT 12 stops it");
    set_template(256);
    reg_write(24'h014, 5000); reg_write(24'h018, 0); reg_write(24'h01C, 4); reg_write(24'h024, 12);
    reg_write(24'h010, 32'h3);
    #80000; reg_read(24'h040);
    check(rv == 12, "P5: COUNT 12 sent");
    begin : burst_check
        integer gaps_ok;
        reg [31:0] prev_gen;
        gaps_ok = 1; prev_gen = 0;
        reg_read(24'h100); level = rv;
        check(level == 12, "P5: 12 records");
        for (n = 0; n < level; n = n + 1) begin
            reg_read(24'h110 + 8); w[2] = rv; reg_read(24'h110); w[0] = rv;
            reg_write(24'h104, 1);
            // within a burst the next frame's t_gen follows the previous by its 4 beats (16 ns)
            if (n % 4 != 0 && w[2] - prev_gen != 16) gaps_ok = 0;
            prev_gen = w[2];
        end
        check(gaps_ok, "P5: a burst goes back to back (t_gen 16 ns apart at 4 beats)");
    end
    reg_write(24'h010, 32'h0);
    reg_write(24'h01C, 1);

    $display("[P6] PERIOD 0: 300 frames of a load flow (3) back to back, 1024 B");
    reg_write(24'h010, 32'h100);
    mon_frames = 0;
    set_template(1024); reg_write(24'h028, 3);
    reg_write(24'h014, 0); reg_write(24'h024, 300);
    g_frames = 0;
    reg_write(24'h010, 32'h1);
    #150000;
    reg_write(24'h010, 32'h0);
    reg_read(24'h040); check(rv == 300, "P6: SENT 300");
    reg_read(24'h044); check(rv == 0, "P6: MISSED 0");
    reg_read(24'h054); check(rv == 0, "P6: no records of a load flow");
    flow_counts(3, c_arr, c_rcv, c_lst, c_lat);
    check(c_arr == 300 && c_rcv == 300 && c_lst == 0 && c_lat == 0, "P6: flow 3 ARRIVED 300 RECEIVED 300 LOST 0 LATE 0");
    check(mon_frames == 300 && mon_bad == 0, "P6: every load frame's header, slots and valid bits");
    check(ours_leaked == 0, "P6: none reached the host");
    check(g_frames == 300 && g_last - g_first == 299 * 16 * 4, "P6: 300 frames, each 16 beats after the previous");

    $display("[P7] the switch drops every 5th frame of the measured flow (9)");
    reg_write(24'h010, 32'h100);
    reg_write(24'h028, 9); reg_write(24'h014, 400); reg_write(24'h018, 31); reg_write(24'h024, 100);
    drop_mod = 5; dropped = 0;
    reg_write(24'h010, 32'h3);
    last_seq = -1; total = 0;
    repeat (20) begin #10000; drain(0, got); total = total + got; end
    reg_write(24'h010, 32'h2);
    #10000; drain(0, got); total = total + got;
    drop_mod = 0;
    reg_read(24'h040); check(rv == 100, "P7: SENT 100");
    flow_counts(9, c_arr, c_rcv, c_lst, c_lat);
    check(dropped == 20, "P7: the model dropped 20");
    check(c_arr == 80 && c_rcv == 80 && c_lst == 20 && c_lat == 0, "P7: flow 9 ARRIVED 80 RECEIVED 80 LOST 20 LATE 0");
    check(total == 80, "P7: 80 records");

    $display("[P8] gaps, reordering and duplicates: flow 2 gets seq 0 1 2 5 6 4 7 7 9, flow 7 gets 3");
    p8_clear = 1; @(posedge clk); p8_clear = 0;
    p8_frame(2, 0); p8_frame(2, 1); p8_frame(2, 2); p8_frame(2, 5); p8_frame(2, 6);
    p8_frame(2, 4); p8_frame(2, 7); p8_frame(7, 3); p8_frame(2, 7); p8_frame(2, 9);
    repeat (4) @(posedge clk);
    p8_read(2, 1); check(rv == 9, "P8: flow 2 RECEIVED 9");
    p8_read(2, 2); check(rv == 3, "P8: flow 2 LOST 3 (3, 4 at 5; 8 at 9)");
    p8_read(2, 3); check(rv == 2, "P8: flow 2 LATE 2 (4 after 6, the second 7)");
    p8_read(7, 1); check(rv == 1, "P8: flow 7 RECEIVED 1");
    p8_read(7, 2); check(rv == 3, "P8: flow 7 LOST 3 (it starts at 3)");
    p8_read(7, 0); check(rv == 0, "P8: word 0 reads 0 in the sink");

    $display("[P9] host frames: if tx stamp -> if rx stamp -> sink, passed on; a generated frame is taken");
    p9_frame(3, 0, 1); repeat (3) @(posedge clk);
    check(p9_out_frames == 1 && p9_out_beats == 2, "P9: the host frame passed whole");
    check(p9_bad == 0, "P9: flags kept, valid bits 8 and 9");
    check(p9_if_tx - p9_t0 <= 32'd16, "P9: slot 9 = the tx stamp's time at the first beat's handshake");
    check(p9_if_rx - p9_if_tx == 32'd1000, "P9: slot 8 = the rx stamp's time");
    p9_frame(3, 1, 0); repeat (3) @(posedge clk);
    check(p9_out_frames == 1, "P9: a generated (non-host) frame is taken off");
    check(p9_recs == 1, "P9: ... and recorded; the host frame was not");
    p9_frame(3, 2, 1); repeat (3) @(posedge clk);
    check(p9_out_frames == 2 && p9_bad == 0, "P9: a second host frame passed");
    p9_flow = 3; p9_word = 1; #1; check(p9_data == 3, "P9: RECEIVED counts all three");
    p9_word = 2; #1; check(p9_data == 0, "P9: LOST 0");

    $display("  checks   : %0d", checks);
    $display("  errors   : %0d", errors);
    if (errors == 0) $display("ALL TESTS PASSED");
    $finish;
end

initial begin #3000000; $display("TIMEOUT"); $finish; end

endmodule

`resetall
