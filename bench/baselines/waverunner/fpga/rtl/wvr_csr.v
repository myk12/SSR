`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * wvr_csr - every host-visible register of the Waverunner baseline, one map.
 * The paper's CSRs (4.1): the followers' MAC / IP (here: node ids and MACs),
 * ACC_ENABLE (CONTROL.enable), and the Raft variables shared with software
 * (Figure 14: matchIndex[], commitIndex, id, isLeader, currentTerm,
 * lastLogIndex, lastLogTerm), which software sets while acceleration is off
 * and reads back after disabling it (4.1).
 *
 * 32-bit registers; 64-bit values low then high. CONFIG registers take writes
 * only while CONTROL.enable is 0. Mirrored in kernel/wvr_regs.h.
 *
 *   0x000 RB type = APP_ID 0x57565201          0x004 RB version 0x00000400 (rev 4: requests forwarded)
 *   0x008 RB next = 0                          0x00C scratch
 *   0x010 CONTROL  bit0 enable (ACC_ENABLE), bit1 isLeader (taken while disabled),
 *                  bit8 flush the proposal ring (pulse, disabled), bit9 clear a proposal read error (pulse)
 *   0x014 STATUS   bit0 running, bit1 halted, bit2 proposal error, bit3 proposal flush pending,
 *                  bit4 idle (no log message unwritten), [15:8] fault (1 term, 2 retransmission beyond the buffer)
 *   0x018 NODE     [7:0] id, [15:8] node count, [23:16] the leader's id (where a follower
 *                  sends its requests), [31:24] quorum (floor(N/2)+1)                CONFIG
 *   0x01C OP_BYTES every operation of the run, 1..1984                             CONFIG
 *   0x020 TERM     currentTerm                                                     CONFIG
 *   0x024 LAST_TERM          lastLogTerm: value to start with / live              CONFIG / RO
 *   0x028 LAST_INDEX lo/hi   lastLogIndex: idem                                   CONFIG / RO
 *   0x030 COMMIT lo/hi       commitIndex (leader): idem                           CONFIG / RO
 *   0x040 PROP_BASE lo/hi, 0x048 PROP_DEPTH (log2), 0x04C PROP_PRODUCER (doorbell),
 *   0x050 PROP_CONSUMER (RO), 0x054 PROP_READS (RO)
 *   0x058 LOG_BASE lo/hi, 0x060 LOG_DEPTH (log2, messages), 0x064 LOG_CONSUMER (doorbell: messages read),
 *   0x068 LOG_PRODUCER (RO: messages written with their descriptor)
 *   0x06C CPL_BASE lo/hi, 0x074 CPL_DEPTH (log2), 0x078 CPL_CONSUMER (doorbell), 0x07C CPL_PRODUCER (RO)
 *   0x080 SRC_MAC hi16, 0x084 SRC_MAC lo32                                         CONFIG
 *   0x088 STAGE_SLOTS  floor(2048 / message beats)                                 CONFIG
 *   0x08C RETX_SLOTS   floor(RETX_BEATS / APPEND beats)                                  CONFIG
 *   0x098 RETX_BEATS   the retransmission buffer in 64-B beats (RO; a build option, 4096 = the
 *                      paper's 256 KiB; rev 4 bitstreams read 0 here, and have 4096)
 *   0x090 BATCH        MCDMA batch size (1: none)                                  CONFIG
 *   0x094 BATCH_TIMEOUT  cycles                                                    CONFIG
 *   0x0A0 + 8k PEER_MAC[k] lo32, +4 hi16 (k = 0..7)                                CONFIG
 *   0x100 + 4k counters (RO), see wvr_dataplane
 *   0x180 + 8k matchIndex[k] lo, +4 hi (RO)
 */

module wvr_csr #
(
    parameter APP_ID = 32'h57565201,
    parameter REG_ADDR_WIDTH = 24,
    parameter REG_DATA_WIDTH = 32,
    parameter REG_STRB_WIDTH = REG_DATA_WIDTH/8,
    parameter integer NCNT = 24,
    parameter integer RETX_BEATS = 4096,
    parameter integer RETX_SLOT_W = 11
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
    output reg                          o_is_leader = 1'b0,
    output reg                          o_prop_flush = 1'b0,
    output reg                          o_prop_clear = 1'b0,
    output reg  [7:0]                   o_node_id = 8'd0,
    output reg  [7:0]                   o_node_count = 8'd3,
    output reg  [7:0]                   o_quorum = 8'd2,
    output reg  [7:0]                   o_leader_id = 8'd0,
    output reg  [15:0]                  o_op_bytes = 16'd64,
    output reg  [31:0]                  o_term = 32'd1,
    output reg  [31:0]                  o_load_last_term = 32'd0,
    output reg  [47:0]                  o_load_last_index = 48'd0,
    output reg  [47:0]                  o_load_commit = 48'd0,
    output reg  [63:0]                  o_prop_base = 64'd0,
    output reg  [4:0]                   o_prop_depth_log2 = 5'd8,
    output reg  [31:0]                  o_prop_producer = 32'd0,
    output reg  [63:0]                  o_log_base = 64'd0,
    output reg  [4:0]                   o_log_depth_log2 = 5'd10,
    output reg  [31:0]                  o_log_consumer = 32'd0,
    output reg  [63:0]                  o_cpl_base = 64'd0,
    output reg  [4:0]                   o_cpl_depth_log2 = 5'd12,
    output reg  [31:0]                  o_cpl_consumer = 32'd0,
    output reg  [47:0]                  o_src_mac = 48'd0,
    output reg  [10:0]                  o_stage_slots = 11'd512,
    output reg  [RETX_SLOT_W-1:0]       o_retx_slots = RETX_BEATS / 3,
    output reg  [15:0]                  o_batch = 16'd1,
    output reg  [31:0]                  o_batch_timeout = 32'd0,
    output reg  [8*48-1:0]              o_peer_mac = {8*48{1'b0}},

    input  wire                         i_running,
    input  wire                         i_halted,
    input  wire [7:0]                   i_fault,
    input  wire                         i_prop_error,
    input  wire                         i_prop_pending,
    input  wire                         i_idle,
    input  wire [31:0]                  i_last_term,
    input  wire [47:0]                  i_last_index,
    input  wire [47:0]                  i_commit,
    input  wire [31:0]                  i_prop_consumer,
    input  wire [31:0]                  i_prop_reads,
    input  wire [31:0]                  i_log_producer,
    input  wire [31:0]                  i_cpl_producer,
    input  wire [8*48-1:0]              i_match,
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
wire [11:0] rmatch = ra - 12'h180;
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
                    if (!o_enable) o_is_leader <= reg_wr_data[1];
                    o_enable     <= reg_wr_data[0];
                    o_prop_flush <= reg_wr_data[8] && !reg_wr_data[0] && !o_enable;
                    o_prop_clear <= reg_wr_data[9];
                end
                12'h04C: o_prop_producer <= reg_wr_data;
                12'h064: o_log_consumer  <= reg_wr_data;
                12'h078: o_cpl_consumer  <= reg_wr_data;
                default: if (cfg_ok) begin
                    case (wa)
                        12'h018: begin
                            o_node_id    <= reg_wr_data[7:0];
                            o_node_count <= reg_wr_data[15:8];
                            o_leader_id  <= reg_wr_data[23:16];
                            o_quorum     <= reg_wr_data[31:24];
                        end
                        12'h01C: o_op_bytes        <= reg_wr_data[15:0];
                        12'h020: o_term            <= reg_wr_data;
                        12'h024: o_load_last_term  <= reg_wr_data;
                        12'h028: o_load_last_index[31:0]  <= reg_wr_data;
                        12'h02C: o_load_last_index[47:32] <= reg_wr_data[15:0];
                        12'h030: o_load_commit[31:0]      <= reg_wr_data;
                        12'h034: o_load_commit[47:32]     <= reg_wr_data[15:0];
                        12'h040: o_prop_base[31:0]  <= reg_wr_data;
                        12'h044: o_prop_base[63:32] <= reg_wr_data;
                        12'h048: o_prop_depth_log2  <= reg_wr_data[4:0];
                        12'h058: o_log_base[31:0]   <= reg_wr_data;
                        12'h05C: o_log_base[63:32]  <= reg_wr_data;
                        12'h060: o_log_depth_log2   <= reg_wr_data[4:0];
                        12'h06C: o_cpl_base[31:0]   <= reg_wr_data;
                        12'h070: o_cpl_base[63:32]  <= reg_wr_data;
                        12'h074: o_cpl_depth_log2   <= reg_wr_data[4:0];
                        12'h080: o_src_mac[47:32]   <= reg_wr_data[15:0];
                        12'h084: o_src_mac[31:0]    <= reg_wr_data;
                        12'h088: o_stage_slots      <= reg_wr_data[10:0];
                        12'h08C: o_retx_slots       <= reg_wr_data[RETX_SLOT_W-1:0];
                        12'h090: o_batch            <= reg_wr_data[15:0];
                        12'h094: o_batch_timeout    <= reg_wr_data;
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
            12'h004: reg_rd_data <= 32'h00000400;
            12'h008: reg_rd_data <= 32'd0;
            12'h00C: reg_rd_data <= scratch;
            12'h010: reg_rd_data <= {30'd0, o_is_leader, o_enable};
            12'h014: reg_rd_data <= {16'd0, i_fault, 3'd0, i_idle, i_prop_pending, i_prop_error, i_halted, i_running};
            12'h018: reg_rd_data <= {o_quorum, o_leader_id, o_node_count, o_node_id};
            12'h01C: reg_rd_data <= {16'd0, o_op_bytes};
            12'h020: reg_rd_data <= o_term;
            12'h024: reg_rd_data <= o_enable ? i_last_term : o_load_last_term;
            12'h028: reg_rd_data <= o_enable ? i_last_index[31:0] : o_load_last_index[31:0];
            12'h02C: reg_rd_data <= {16'd0, o_enable ? i_last_index[47:32] : o_load_last_index[47:32]};
            12'h030: reg_rd_data <= o_enable ? i_commit[31:0] : o_load_commit[31:0];
            12'h034: reg_rd_data <= {16'd0, o_enable ? i_commit[47:32] : o_load_commit[47:32]};
            12'h040: reg_rd_data <= o_prop_base[31:0];
            12'h044: reg_rd_data <= o_prop_base[63:32];
            12'h048: reg_rd_data <= {27'd0, o_prop_depth_log2};
            12'h04C: reg_rd_data <= o_prop_producer;
            12'h050: reg_rd_data <= i_prop_consumer;
            12'h054: reg_rd_data <= i_prop_reads;
            12'h058: reg_rd_data <= o_log_base[31:0];
            12'h05C: reg_rd_data <= o_log_base[63:32];
            12'h060: reg_rd_data <= {27'd0, o_log_depth_log2};
            12'h064: reg_rd_data <= o_log_consumer;
            12'h068: reg_rd_data <= i_log_producer;
            12'h06C: reg_rd_data <= o_cpl_base[31:0];
            12'h070: reg_rd_data <= o_cpl_base[63:32];
            12'h074: reg_rd_data <= {27'd0, o_cpl_depth_log2};
            12'h078: reg_rd_data <= o_cpl_consumer;
            12'h07C: reg_rd_data <= i_cpl_producer;
            12'h080: reg_rd_data <= {16'd0, o_src_mac[47:32]};
            12'h084: reg_rd_data <= o_src_mac[31:0];
            12'h088: reg_rd_data <= {21'd0, o_stage_slots};
            12'h08C: reg_rd_data <= {{(32-RETX_SLOT_W){1'b0}}, o_retx_slots};
            12'h098: reg_rd_data <= RETX_BEATS;
            12'h090: reg_rd_data <= {16'd0, o_batch};
            12'h094: reg_rd_data <= o_batch_timeout;
            default: begin
                reg_rd_data <= 32'd0;
                if (ra >= 12'h0A0 && ra < 12'h0E0)
                    reg_rd_data <= rpeer[2] ? {16'd0, o_peer_mac[48*rpeer[5:3] + 32 +: 16]} : o_peer_mac[48*rpeer[5:3] +: 32];
                else if (ra >= 12'h100 && ra < 12'h100 + 4*NCNT)
                    reg_rd_data <= i_counters[32*((ra - 12'h100) >> 2) +: 32];
                else if (ra >= 12'h180 && ra < 12'h1C0)
                    reg_rd_data <= rmatch[2] ? {16'd0, i_match[48*rmatch[5:3] + 32 +: 16]} : i_match[48*rmatch[5:3] +: 32];
            end
        endcase
    end

    // configuration survives a reset; the doorbells restart with the engines
    if (rst) begin
        reg_wr_ack      <= 1'b0;
        reg_rd_ack      <= 1'b0;
        o_enable        <= 1'b0;
        scratch         <= 32'd0;
        o_prop_producer <= 32'd0;
        o_log_consumer  <= 32'd0;
        o_cpl_consumer  <= 32'd0;
    end
end

endmodule

`resetall
