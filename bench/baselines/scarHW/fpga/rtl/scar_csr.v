`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * scar_csr - every host-visible register of the scarHW baseline, one map (the
 * paper's "hardware settings" that scarHW-server configures, 3.1).
 *
 * 32-bit registers; 64-bit values low then high. CONFIG registers take writes
 * only while CONTROL.enable is 0. Mirrored in kernel/scar_regs.h.
 *
 *   0x000 RB type = APP_ID 0x53434801          0x004 RB version 0x00000300 (rev 3)
 *   0x008 RB next = 0                          0x00C scratch
 *   0x010 CONTROL  bit0 enable (a rising edge clears every engine state),
 *                  bit1 join (with enable: a restarted process joins the running cluster instead of
 *                  calling sync-start, scar_engine S_JOIN; ours, 2026-11-05),
 *                  bit8 flush the proposal ring (pulse, disabled), bit9 clear a proposal read error (pulse)
 *   0x014 STATUS   bit0 started, bit1 running, bit2 halted, bit3 proposal error, bit4 proposal flush
 *                  pending, bit5 idle (every record written), [15:8] halt reason (scar_packet.vh)
 *   0x018 NODE     [7:0] id, [15:8] N (odd, <= 7)                                  CONFIG
 *   0x01C VALUE_BYTES  64 .. 1024, a multiple of 64                                CONFIG
 *   0x020 ROUND_NS     the timer's period (Alg. 2: Delta_I + Delta_W + Delta_D)    CONFIG
 *   0x024 ADJ_NS       a round opened by a message is this much shorter (6.2)      CONFIG
 *   0x028 BOOT_NS      process 0's START to itself, delayed this much (Alg. 3)     CONFIG
 *   0x02C STAGE_SLOTS  floor(2048 / record beats)                                  CONFIG
 *   0x030 ENGINES      replication units used, 1..UNITS (1: scarHW vanilla)        CONFIG
 *   0x034 UNITS        replication units built (RO)
 *   0x040 PROP_BASE lo/hi, 0x048 PROP_DEPTH (log2), 0x04C PROP_PRODUCER (doorbell),
 *   0x050 PROP_CONSUMER (RO), 0x054 PROP_READS (RO)
 *   0x058 REC_BASE lo/hi, 0x060 REC_DEPTH (log2, records), 0x064 REC_CONSUMER (doorbell),
 *   0x068 REC_PRODUCER (RO: records written with their descriptor)
 *   0x06C CPL_BASE lo/hi, 0x074 CPL_DEPTH (log2), 0x078 CPL_CONSUMER (doorbell), 0x07C CPL_PRODUCER (RO)
 *   0x080 SRC_MAC hi16, 0x084 SRC_MAC lo32                                         CONFIG
 *   0x088 INSTANCE lo/hi (RO)
 *   0x090 ENGINE (RO) [7:0] round, [15:8] V, [23:16] locked, [31:24] suspect
 *   0x0A0 + 8k PEER_MAC[k] lo32, +4 hi16 (k = 0..7)                                CONFIG
 *   0x100 + 4k counters (RO), see scar_dataplane
 */

module scar_csr #
(
    parameter APP_ID = 32'h53434801,
    parameter REG_ADDR_WIDTH = 24,
    parameter REG_DATA_WIDTH = 32,
    parameter REG_STRB_WIDTH = REG_DATA_WIDTH/8,
    parameter integer NCNT = 16,
    parameter integer UNITS = 1
)
(
    input  wire                         clk,
    input  wire                         rst,

    input  wire [REG_ADDR_WIDTH-1:0]    reg_wr_addr,
    input  wire [REG_DATA_WIDTH-1:0]    reg_wr_data,
    input  wire [REG_STRB_WIDTH-1:0]    reg_wr_strb,
    input  wire                         reg_wr_en,
    output wire                         reg_wr_wait,
    output reg                          reg_wr_ack = 1'b0,
    input  wire [REG_ADDR_WIDTH-1:0]    reg_rd_addr,
    input  wire                         reg_rd_en,
    output reg  [REG_DATA_WIDTH-1:0]    reg_rd_data = 0,
    output wire                         reg_rd_wait,
    output reg                          reg_rd_ack = 1'b0,

    output reg                          o_enable = 1'b0,
    output reg                          o_join = 1'b0,
    output reg                          o_prop_flush = 1'b0,
    output reg                          o_prop_clear = 1'b0,
    output reg  [7:0]                   o_node_id = 8'd0,
    output reg  [7:0]                   o_node_count = 8'd3,
    output reg  [15:0]                  o_value_bytes = 16'd64,
    output reg  [31:0]                  o_round_ns = 32'd4000,
    output reg  [31:0]                  o_adj_ns = 32'd0,
    output reg  [31:0]                  o_boot_ns = 32'd0,
    output reg  [10:0]                  o_stage_slots = 11'd512,
    output reg  [7:0]                   o_engines = 8'd1,
    output reg  [63:0]                  o_prop_base = 64'd0,
    output reg  [4:0]                   o_prop_depth_log2 = 5'd8,
    output reg  [31:0]                  o_prop_producer = 32'd0,
    output reg  [63:0]                  o_rec_base = 64'd0,
    output reg  [4:0]                   o_rec_depth_log2 = 5'd10,
    output reg  [31:0]                  o_rec_consumer = 32'd0,
    output reg  [63:0]                  o_cpl_base = 64'd0,
    output reg  [4:0]                   o_cpl_depth_log2 = 5'd12,
    output reg  [31:0]                  o_cpl_consumer = 32'd0,
    output reg  [47:0]                  o_src_mac = 48'd0,
    output reg  [8*48-1:0]              o_peer_mac = {8*48{1'b0}},

    input  wire                         i_started,
    input  wire                         i_running,
    input  wire                         i_halted,
    input  wire [7:0]                   i_reason,
    input  wire                         i_prop_error,
    input  wire                         i_prop_pending,
    input  wire                         i_idle,
    input  wire [63:0]                  i_inst,
    input  wire [31:0]                  i_engine,
    input  wire [31:0]                  i_prop_consumer,
    input  wire [31:0]                  i_prop_reads,
    input  wire [31:0]                  i_rec_producer,
    input  wire [NCNT*32-1:0]           i_counters
);

assign reg_wr_wait = 1'b0;
assign reg_rd_wait = 1'b0;

wire [11:0] wa = reg_wr_addr[11:0];
wire [11:0] ra = reg_rd_addr[11:0];
wire        wfull = (reg_wr_strb == {REG_STRB_WIDTH{1'b1}});
wire        cfg_ok = !o_enable;
wire [11:0] wpeer = wa - 12'h0A0;
wire [11:0] rpeer = ra - 12'h0A0;
reg  [31:0] scratch = 32'd0;

always @(posedge clk) begin
    reg_wr_ack   <= 1'b0;
    reg_rd_ack   <= 1'b0;
    o_prop_flush <= 1'b0;
    o_prop_clear <= 1'b0;

    if (reg_wr_en && !reg_wr_ack) begin
        reg_wr_ack <= 1'b1;
        if (wfull) begin
            case (wa)
                12'h00C: scratch <= reg_wr_data;
                12'h010: begin
                    o_enable     <= reg_wr_data[0];
                    o_join       <= reg_wr_data[1];
                    o_prop_flush <= reg_wr_data[8] && !reg_wr_data[0] && !o_enable;
                    o_prop_clear <= reg_wr_data[9];
                end
                12'h04C: o_prop_producer <= reg_wr_data;
                12'h064: o_rec_consumer  <= reg_wr_data;
                12'h078: o_cpl_consumer  <= reg_wr_data;
                default: if (cfg_ok) begin
                    case (wa)
                        12'h018: begin
                            o_node_id    <= reg_wr_data[7:0];
                            o_node_count <= reg_wr_data[15:8];
                        end
                        12'h01C: o_value_bytes     <= reg_wr_data[15:0];
                        12'h020: o_round_ns        <= reg_wr_data;
                        12'h024: o_adj_ns          <= reg_wr_data;
                        12'h028: o_boot_ns         <= reg_wr_data;
                        12'h02C: o_stage_slots     <= reg_wr_data[10:0];
                        12'h030: o_engines         <= (reg_wr_data[7:0] == 8'd0) ? 8'd1 :
                                                      (reg_wr_data[7:0] > UNITS) ? UNITS[7:0] : reg_wr_data[7:0];
                        12'h040: o_prop_base[31:0]  <= reg_wr_data;
                        12'h044: o_prop_base[63:32] <= reg_wr_data;
                        12'h048: o_prop_depth_log2  <= reg_wr_data[4:0];
                        12'h058: o_rec_base[31:0]   <= reg_wr_data;
                        12'h05C: o_rec_base[63:32]  <= reg_wr_data;
                        12'h060: o_rec_depth_log2   <= reg_wr_data[4:0];
                        12'h06C: o_cpl_base[31:0]   <= reg_wr_data;
                        12'h070: o_cpl_base[63:32]  <= reg_wr_data;
                        12'h074: o_cpl_depth_log2   <= reg_wr_data[4:0];
                        12'h080: o_src_mac[47:32]   <= reg_wr_data[15:0];
                        12'h084: o_src_mac[31:0]    <= reg_wr_data;
                        default:
                            if (wa >= 12'h0A0 && wa < 12'h0E0) begin
                                if (wpeer[2]) o_peer_mac[48*wpeer[5:3] + 32 +: 16] <= reg_wr_data[15:0];
                                else          o_peer_mac[48*wpeer[5:3] +: 32]      <= reg_wr_data;
                            end
                    endcase
                end
            endcase
        end
    end

    if (reg_rd_en && !reg_rd_ack) begin
        reg_rd_ack <= 1'b1;
        case (ra)
            12'h000: reg_rd_data <= APP_ID;
            12'h004: reg_rd_data <= 32'h00000300;
            12'h008: reg_rd_data <= 32'd0;
            12'h00C: reg_rd_data <= scratch;
            12'h010: reg_rd_data <= {30'd0, o_join, o_enable};
            12'h014: reg_rd_data <= {16'd0, i_reason, 2'd0, i_idle, i_prop_pending, i_prop_error, i_halted, i_running, i_started};
            12'h018: reg_rd_data <= {16'd0, o_node_count, o_node_id};
            12'h01C: reg_rd_data <= {16'd0, o_value_bytes};
            12'h020: reg_rd_data <= o_round_ns;
            12'h024: reg_rd_data <= o_adj_ns;
            12'h028: reg_rd_data <= o_boot_ns;
            12'h02C: reg_rd_data <= {21'd0, o_stage_slots};
            12'h030: reg_rd_data <= {24'd0, o_engines};
            12'h034: reg_rd_data <= UNITS;
            12'h040: reg_rd_data <= o_prop_base[31:0];
            12'h044: reg_rd_data <= o_prop_base[63:32];
            12'h048: reg_rd_data <= {27'd0, o_prop_depth_log2};
            12'h04C: reg_rd_data <= o_prop_producer;
            12'h050: reg_rd_data <= i_prop_consumer;
            12'h054: reg_rd_data <= i_prop_reads;
            12'h058: reg_rd_data <= o_rec_base[31:0];
            12'h05C: reg_rd_data <= o_rec_base[63:32];
            12'h060: reg_rd_data <= {27'd0, o_rec_depth_log2};
            12'h064: reg_rd_data <= o_rec_consumer;
            12'h068: reg_rd_data <= i_rec_producer;
            12'h06C: reg_rd_data <= o_cpl_base[31:0];
            12'h070: reg_rd_data <= o_cpl_base[63:32];
            12'h074: reg_rd_data <= {27'd0, o_cpl_depth_log2};
            12'h078: reg_rd_data <= o_cpl_consumer;
            12'h07C: reg_rd_data <= i_rec_producer;
            12'h080: reg_rd_data <= {16'd0, o_src_mac[47:32]};
            12'h084: reg_rd_data <= o_src_mac[31:0];
            12'h088: reg_rd_data <= i_inst[31:0];
            12'h08C: reg_rd_data <= i_inst[63:32];
            12'h090: reg_rd_data <= i_engine;
            default: begin
                reg_rd_data <= 32'd0;
                if (ra >= 12'h0A0 && ra < 12'h0E0)
                    reg_rd_data <= rpeer[2] ? {16'd0, o_peer_mac[48*rpeer[5:3] + 32 +: 16]} : o_peer_mac[48*rpeer[5:3] +: 32];
                else if (ra >= 12'h100 && ra < 12'h100 + 4*NCNT)
                    reg_rd_data <= i_counters[32*((ra - 12'h100) >> 2) +: 32];
            end
        endcase
    end

    // configuration survives a reset; the doorbells restart with the engines
    if (rst) begin
        reg_wr_ack      <= 1'b0;
        reg_rd_ack      <= 1'b0;
        o_enable        <= 1'b0;
        o_join          <= 1'b0;
        scratch         <= 32'd0;
        o_prop_producer <= 32'd0;
        o_rec_consumer  <= 32'd0;
        o_cpl_consumer  <= 32'd0;
    end
end

endmodule

`resetall
