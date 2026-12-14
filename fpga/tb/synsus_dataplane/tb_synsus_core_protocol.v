`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * tb_synsus_core_protocol - exercises SECTION 3 (consensus pipeline + FSM) of synsus_core.v
 *
 * NODE_COUNT synsus_core instances share a PTP time source and a broadcast
 * CSR write bus, and are wired to each other through a small network model
 * that stands in for everything between two cores: synsus_tx_engine,
 * the wire, synsus_rx_engine and synsus_presence_tracker.
 *
 *   - Every round each running node broadcasts one control frame, and that
 *     frame doubles as its one fragment for the round: a receiver that gets it
 *     counts 1 for the sender. At its boundary a node's counts become its ACK
 *     VECTOR about the round just ended (byte k = what it holds of node k, its
 *     own byte = what it sent).
 *   - The control frame carries the sender's vector about the previous round.
 *     A receiver whose own vector about that round is identical hands the core
 *     a "trusted" pulse - synsus_rx_engine's ack rung - and nothing otherwise.
 *
 * Two knobs let the tests break the cluster: link_enable_mask gags a node's
 * transmitter, and asym_drop_* loses one node's frame to one other node for one
 * round. The inject_* registers push a trusted pulse straight at one core, so
 * that evaluations which cannot arise from healthy traffic - a sound set that
 * would grow, a node id out of range - can still be reached.
 *
 * NEGATIVE CONTROLS (edit rtl/synsus_core.v, never this file; run at n = 5)
 *   eval_agreed_row_valid: quorum -> ">= 1"             AGREEMENT + TOLERANCE fire (Test 1)
 *   eval_witness_mask: drop "& current_sound_set_reg"   Test 4 fails (the node halts)
 *   rx_accept never sets a witness bit                  every node halts (Test 0)
 */
module tb_synsus_core_protocol;

localparam integer CLK_PERIOD_NS     = 4;
// Node count is a build-time knob: `iverilog -DSYNSUS_TB_NODE_COUNT=5`.
// Running at 5 matters because several protocol properties are vacuous at 3.
// A 3-member quorum is 2, and any two 2-subsets of a 3-set intersect, so a
// cluster of 3 cannot express the case where two nodes draw quorums that miss
// each other. Every expectation below is derived from NODE_COUNT rather than
// written as a literal, so both sizes exercise the same assertions.
`ifndef SYNSUS_TB_NODE_COUNT
`define SYNSUS_TB_NODE_COUNT 3
`endif
localparam integer NODE_COUNT        = `SYNSUS_TB_NODE_COUNT;
localparam integer ROUND_LENGTH_NS   = 4000;
localparam integer GUARD_TIME_NS     = 50;
localparam integer CTRL_PERIOD_NS      = 646;
localparam integer PROP_DEAD_NS        = 250;
localparam integer ACK_FREEZE_NS   = 32;
localparam integer PAY_START_NS    = PROP_DEAD_NS + GUARD_TIME_NS + ACK_FREEZE_NS + 128;   // x + the skew gap
localparam integer ROUNDS_PER_SECOND = 1_000_000_000 / ROUND_LENGTH_NS;
localparam integer CYCLES_PER_ROUND  = ROUND_LENGTH_NS / CLK_PERIOD_NS;

// The core has no register bus of its own; each node's registers are an
// synsus_csr in front of it, as in synsus_dataplane. Offsets are synsus_csr's map.
localparam [23:0] REG_CONTROL                    = 24'h100;
localparam [23:0] REG_STATUS                     = 24'h104;
localparam [23:0] REG_CONFIG_RUN_ID              = 24'h108;
localparam [23:0] REG_CONFIG_MEMBERSHIP          = 24'h10C;
localparam [23:0] REG_CONFIG_EFFECTIVE_ROUND_LOW = 24'h110;
localparam [23:0] REG_CURRENT_RUN_ID             = 24'h120;
localparam [23:0] REG_CURRENT_SOUND_SET          = 24'h124;
localparam [23:0] REG_HALT_REASON                = 24'h140;
localparam [23:0] REG_HALT_ROUND_LOW             = 24'h144;
localparam [23:0] REG_HALT_WITNESS               = 24'h14C;
localparam [23:0] REG_HALT_SOUND_SET             = 24'h154;
localparam [23:0] REG_HALT_SELF_ACK_LOW          = 24'h158;
localparam [23:0] REG_HALT_SELF_ACK_HIGH         = 24'h15C;
localparam [23:0] REG_CFG_ROUND_NS               = 24'h050;
localparam [23:0] REG_WATCHDOG                   = 24'h12C;
localparam [23:0] REG_KICK                       = 24'h130;
localparam [23:0] REG_CONFIG_EFFECTIVE_ROUND_HIGH= 24'h114;
localparam [23:0] REG_COMMIT_COUNT_LOW           = 24'h408;
localparam [23:0] REG_HALT_COUNT                 = 24'h410;
localparam [7:0]  TOO_SMALL = ALL_MEMBERS & ~((8'd1 << (NODE_COUNT-2)) - 8'd1);

// Derived expectations. GAGGED/DROP_SRC are the last node; DROP_VICTIM is a
// node that is neither the source nor the local reference node 0.
localparam [7:0]   ALL_MEMBERS  = (8'd1 << NODE_COUNT) - 8'd1;
localparam integer GAGGED_NODE  = NODE_COUNT - 1;
localparam integer DROP_SRC     = NODE_COUNT - 1;
localparam integer DROP_VICTIM  = 1;
localparam [7:0]   AFTER_GAG    = ALL_MEMBERS & ~(8'd1 << GAGGED_NODE);
localparam [7:0]   AFTER_DROP   = ALL_MEMBERS & ~(8'd1 << DROP_VICTIM);

// A running node's sound set may never hold fewer members than a quorum of the
// FULL membership. This is the tolerance bound floor((n-1)/2) restated: witness
// count >= quorum, and the sound set IS the witness set. Sizing the quorum from
// the node's own shrinking sound set instead lets this ratchet downwards - the
// cluster keeps committing with a minority - which is invisible at n=3 because
// a 3-member quorum of 2 cannot shrink below 2 anyway.
localparam integer QUORUM = (NODE_COUNT >> 1) + 1;

localparam [3:0] HALT_NONE               = 4'd0;
localparam [3:0] HALT_NO_AGREED_ROW      = 4'd1;
localparam [3:0] HALT_TIME_FAULT         = 4'd6;

// -------------------------------------------------------------------------
// clock / reset / PTP time
// -------------------------------------------------------------------------
reg clk = 1'b0;
reg rst = 1'b1;
always #(CLK_PERIOD_NS/2.0) clk = ~clk;

reg [47:0] time_seconds     = 48'd7;
reg [31:0] time_nanoseconds = 32'd0;
reg        time_valid       = 1'b1;
reg [1:0]  tb_pipe_depth    = 2'd1;   // D for every core; the pipeline tests set it
reg        time_step        = 1'b0;
reg        time_advancing   = 1'b0;

always @(posedge clk) begin
    if (time_advancing) begin
        if (time_nanoseconds + CLK_PERIOD_NS >= 32'd1_000_000_000) begin
            time_nanoseconds <= time_nanoseconds + CLK_PERIOD_NS - 32'd1_000_000_000;
            time_seconds     <= time_seconds + 48'd1;
        end else begin
            time_nanoseconds <= time_nanoseconds + CLK_PERIOD_NS;
        end
    end
end

reg enable_input = 1'b0;

// -------------------------------------------------------------------------
// CSR bus: writes broadcast, reads muxed by csr_read_node
// -------------------------------------------------------------------------
reg  [23:0] csr_write_addr   = 24'd0;
reg  [31:0] csr_write_data   = 32'd0;
reg         csr_write_enable = 1'b0;
reg  [23:0] csr_read_addr    = 24'd0;
reg         csr_read_enable  = 1'b0;

wire        csr_write_ack [0:NODE_COUNT-1];
wire        csr_read_ack  [0:NODE_COUNT-1];
wire [31:0] csr_read_data [0:NODE_COUNT-1];

// -------------------------------------------------------------------------
// node signals
// -------------------------------------------------------------------------
wire [63:0] round_id      [0:NODE_COUNT-1];
reg  [31:0] round_base_ns [0:NODE_COUNT-1];   // ToD ns at the last boundary, per node
wire [31:0] round_offset_ns [0:NODE_COUNT-1];
wire        round_start   [0:NODE_COUNT-1];
wire        tx_start      [0:NODE_COUNT-1];   // the control window's rising edge: our control frame
wire        ctrl_win      [0:NODE_COUNT-1];   // synsus_core o_tx_ctrl_window
wire [63:0] tx_round_id   [0:NODE_COUNT-1];
wire [31:0] tx_run_id     [0:NODE_COUNT-1];
wire        commit_valid  [0:NODE_COUNT-1];
wire [63:0] commit_round  [0:NODE_COUNT-1];
wire [7:0]  commit_set    [0:NODE_COUNT-1];
wire        halt          [0:NODE_COUNT-1];
wire [7:0]  node_sound_set [0:NODE_COUNT-1];   // white-box taps for the monitors
wire        node_running   [0:NODE_COUNT-1];
wire [7:0]  node_witness   [0:NODE_COUNT-1];   // who has agreed with this node so far
wire [7:0]  commit_used    [0:NODE_COUNT-1];   // the sound set a commit was compared under
wire [7:0]  node_membership[0:NODE_COUNT-1];   // what the last activation installed
wire        node_core_running [0:NODE_COUNT-1];// synsus_core o_running
// One node's software clearing its enable, without touching the others (the
// register bus here writes every node at once).
reg  [NODE_COUNT-1:0] node_enable_mask = {NODE_COUNT{1'b1}};
// Which nodes a CORE_KICK write reaches (the bus writes every node at once):
// a node outside it is one whose control plane has stopped kicking.
reg  [NODE_COUNT-1:0] kick_mask = {NODE_COUNT{1'b1}};
wire        pay_open       [0:NODE_COUNT-1];   // synsus_core o_tx_pay_window
// the last event each node sent towards the verdict ring
reg  [1:0]  ev_kind   [0:NODE_COUNT-1];
reg  [7:0]  ev_reason [0:NODE_COUNT-1];
reg  [63:0] ev_round  [0:NODE_COUNT-1];
reg  [31:0] ev_run    [0:NODE_COUNT-1];
reg  [7:0]  ev_set    [0:NODE_COUNT-1];
reg  [7:0]  ev_wit    [0:NODE_COUNT-1];
reg  [7:0]  ev_used   [0:NODE_COUNT-1];
reg  [63:0] ev_row    [0:NODE_COUNT-1];
integer     ev_count  [0:NODE_COUNT-1];
localparam [1:0] EV_HALT = 2'd1, EV_LEAVE = 2'd2, EV_JOIN = 2'd3;

// The ack vector a node's tracker would hand synsus_core, made recognisable: it
// names the node and the round it is read in, so the halt record shows when
// it was frozen (Test 12).
function [63:0] self_ack_of(input integer node, input [63:0] round);
begin
    self_ack_of = {node[7:0], 24'h5A5A5A, round[31:0]};
end
endfunction

// -------------------------------------------------------------------------
// network model
// -------------------------------------------------------------------------
reg [NODE_COUNT-1:0] link_enable_mask = {NODE_COUNT{1'b1}};

// One-directional, one-round drop: src -> dst in round asym_drop_round only.
// Symmetric loss is invisible to agreement - every node misses the same frame
// and their vectors stay identical. Asymmetry is the discriminating case.
reg [7:0]  asym_drop_src   = 8'hFF;
reg [7:0]  asym_drop_dst   = 8'hFF;
reg [63:0] asym_drop_round = {64{1'b1}};

reg        net_valid_reg = 1'b0;
reg [7:0]  net_src_reg   = 8'd0;
reg [63:0] net_vec_reg   = 64'd0;
reg [63:0] net_round_reg = 64'd0;

// THE MODEL HAS TO SERIALISE
//
//   Every node pulses tx_start on the SAME cycle: all nodes send their control
//   frames at the same round offset. Writing net_valid_reg / net_src_reg
//   straight from whichever node pulses would be three non-blocking writes to
//   one register in one cycle - last write wins, two nodes' frames vanish, and
//   the protocol rightly reads that as two peers going silent.
//
//   So the model latches the whole round's frames on the shared pulse and emits
//   them one per cycle. That is also closer to the wire, where the N control
//   frames arrive back to back separated by propagation and guard time rather
//   than all at once.
reg [63:0] pend_vec_arr   [0:NODE_COUNT-1];
reg [63:0] pend_round_arr [0:NODE_COUNT-1];
reg        pend_valid_arr [0:NODE_COUNT-1];
integer    net_emit_idx;

integer net_j;
initial begin
    net_emit_idx = NODE_COUNT;        // idle; arrays power up X otherwise
    for (net_j = 0; net_j < NODE_COUNT; net_j = net_j + 1) begin
        pend_valid_arr[net_j] = 1'b0;
        pend_vec_arr[net_j]   = 64'd0;
        pend_round_arr[net_j] = 64'd0;
    end
end

integer net_i;
reg     any_start;
always @(posedge clk) begin
    net_valid_reg <= 1'b0;

    any_start = 1'b0;
    for (net_i = 0; net_i < NODE_COUNT; net_i = net_i + 1)
        if (tx_start[net_i]) any_start = 1'b1;

    if (any_start) begin
        for (net_i = 0; net_i < NODE_COUNT; net_i = net_i + 1) begin
            pend_valid_arr[net_i] <= tx_start[net_i] && link_enable_mask[net_i];
            pend_vec_arr[net_i]   <= vec_ack(net_i);
            pend_round_arr[net_i] <= tx_round_id[net_i];
        end
        net_emit_idx <= 0;
    end else if (net_emit_idx < NODE_COUNT) begin
        if (pend_valid_arr[net_emit_idx]) begin
            net_valid_reg <= 1'b1;
            net_src_reg   <= net_emit_idx[7:0];
            net_vec_reg   <= pend_vec_arr[net_emit_idx];
            net_round_reg <= pend_round_arr[net_emit_idx];
        end
        net_emit_idx <= net_emit_idx + 1;
    end
end

// a hand-crafted trusted pulse, aimed at a single core
reg        inject_valid  = 1'b0;
reg [7:0]  inject_target = 8'd0;
reg [7:0]  inject_src    = 8'd0;

wire        rx_heard    [0:NODE_COUNT-1];   // the frame reached this node
wire        rx_valid    [0:NODE_COUNT-1];   // ...and its ack equals ours: trusted
wire [7:0]  rx_node_id  [0:NODE_COUNT-1];

// THE COUNTS MODEL (synsus_presence_tracker, reduced)
//   heard[n]    bit k: node k's frame for the open round reached node n
//   sent[n]     node n sent its frame this round
//   vec_prev[n] node n's ack vector about the round before the open one,
//               latched at its boundary: byte k = heard bit k, own byte = sent
reg [7:0]  heard_model [0:NODE_COUNT-1];
reg        sent_model  [0:NODE_COUNT-1];
reg [63:0] vec_prev    [0:NODE_COUNT-1];
// The pipeline: the vector goes out D rounds after its round,
// so the model keeps the last three and sends the one D back.
reg [63:0] vec_d2      [0:NODE_COUNT-1];
reg [63:0] vec_d3      [0:NODE_COUNT-1];
integer   pm_i;
initial for (pm_i = 0; pm_i < NODE_COUNT; pm_i = pm_i + 1) begin
    heard_model[pm_i] = 8'd0; sent_model[pm_i] = 1'b0; vec_prev[pm_i] = 64'd0;
    vec_d2[pm_i] = 64'd0; vec_d3[pm_i] = 64'd0;
end
// A wire per node, not a function: a continuous assignment re-evaluates a
// function only when its arguments change, never when the arrays it reads do.
wire [63:0] vec_ack_w [0:NODE_COUNT-1];
function [63:0] vec_ack(input integer node);
begin
    vec_ack = vec_ack_w[node];
end
endfunction

function [63:0] to_vec(input [7:0] heard, input integer self, input sent);
    integer k;
begin
    to_vec = 64'd0;
    for (k = 0; k < 8; k = k + 1)
        to_vec[k*8 +: 8] = (k == self) ? {7'd0, sent} : {7'd0, heard[k]};
end
endfunction

// -------------------------------------------------------------------------
// DUTs
// -------------------------------------------------------------------------
genvar node_index;
generate
for (node_index = 0; node_index < NODE_COUNT; node_index = node_index + 1) begin : g_node

    wire injected_here = inject_valid && (inject_target == node_index);
    wire dropped_here  = (net_src_reg   == asym_drop_src)
                      && (asym_drop_dst == node_index)
                      && (net_round_reg == asym_drop_round);

    assign rx_heard[node_index]   = net_valid_reg && (net_src_reg != node_index) && !dropped_here;
    // The ack rung: trusted only if the sender's vector is ours.
    assign rx_valid[node_index]   = injected_here
                                  || (rx_heard[node_index] && (net_vec_reg == vec_ack_w[node_index]));
    assign vec_ack_w[node_index] = (tb_pipe_depth == 2'd3) ? vec_d3[node_index]
                                 : (tb_pipe_depth == 2'd2) ? vec_d2[node_index] : vec_prev[node_index];
    assign rx_node_id[node_index] = injected_here ? inject_src   : net_src_reg;

    // Where in the round we are, for the "decided at the deadline" check.
    // Sampled on the (registered) start pulse, so it is a few cycles late;
    // the check tolerates that.
    always @(posedge clk)
        if (round_start[node_index]) round_base_ns[node_index] <= time_nanoseconds;
    assign round_offset_ns[node_index] = time_nanoseconds - round_base_ns[node_index];

    always @(posedge clk) begin
        if (rst) begin
            heard_model[node_index] <= 8'd0;
            sent_model[node_index]  <= 1'b0;
            vec_prev[node_index]    <= 64'd0;
            vec_d2[node_index]      <= 64'd0;
            vec_d3[node_index]      <= 64'd0;
        end else if (round_start[node_index]) begin
            vec_d3[node_index]      <= vec_d2[node_index];
            vec_d2[node_index]      <= vec_prev[node_index];
            vec_prev[node_index]    <= to_vec(heard_model[node_index], node_index, sent_model[node_index]);
            heard_model[node_index] <= 8'd0;
            sent_model[node_index]  <= 1'b0;
        end else begin
            if (rx_heard[node_index])
                heard_model[node_index] <= heard_model[node_index] | (8'd1 << net_src_reg);
            if (tx_start[node_index])
                sent_model[node_index] <= 1'b1;
        end
    end

    // this node's registers
    wire        csr_enable, csr_reboot, csr_pending, activate_taken;
    wire [31:0] cfg_run_id;
    wire [7:0]  cfg_membership;
    wire [63:0] cfg_effective_round;
    wire        timing_armed, excludes_self;
    wire [7:0]  cur_membership, halt_witness, halt_membership, halt_sound_set, halt_prev_sound_set;
    wire [3:0]  halt_reason;
    wire [63:0] halt_round_id, round_count, commit_count;
    wire [31:0] halt_count;

    wire [31:0] tfc_w;
    wire [63:0] halt_self_ack_w;
    wire        running_w;
    wire [23:0] wd_rounds_w;
    wire        wd_kick_w, wd_fired_w;
    wire        ev_valid_w;
    wire [1:0]  ev_kind_w;
    wire [7:0]  ev_reason_w, ev_set_w, ev_wit_w, ev_used_w;
    wire [63:0] ev_round_w, ev_row_w;
    wire [31:0] ev_run_w;


    // the 0x040 block, from the csr to the core: what the wrapper wires too
    wire [7:0]  cfg_node_id_w, cfg_node_count_w, cfg_frags_w;
    wire [3:0]  cfg_quorum_w;
    wire [47:0] cfg_mac_w;
    wire [31:0] cfg_round_ns_w, cfg_rps_w, cfg_tx_start_w, cfg_deadline_w, cfg_cutoff_w;
    wire [7:0]  cfg_pace_w;
    wire [31:0] cfg_paystart_w;

    synsus_csr #(
        .P_NODE_ID(node_index), .P_NODE_COUNT(NODE_COUNT), .P_QUORUM((NODE_COUNT >> 1) + 1),
        .P_ROUND_NS(ROUND_LENGTH_NS), .P_ROUNDS_PER_SEC(ROUNDS_PER_SECOND),
        .P_TX_START_NS(PROP_DEAD_NS + GUARD_TIME_NS + ACK_FREEZE_NS),
        .P_CTRL_DEADLINE_NS(CTRL_PERIOD_NS), .P_ACK_FREEZE_NS(ACK_FREEZE_NS),
        .P_PAY_START_NS(PAY_START_NS)
    ) csr (
        .clk(clk), .rst(rst),
        .reg_wr_addr(csr_write_addr), .reg_wr_data(csr_write_data),
        .reg_wr_strb(4'hF), .reg_wr_en(csr_write_enable),
        .reg_wr_wait(), .reg_wr_ack(csr_write_ack[node_index]),
        .reg_rd_addr(csr_read_addr), .reg_rd_en(csr_read_enable),
        .reg_rd_data(csr_read_data[node_index]), .reg_rd_wait(),
        .reg_rd_ack(csr_read_ack[node_index]),
        .o_cfg_node_id(cfg_node_id_w), .o_cfg_node_count(cfg_node_count_w), .o_cfg_quorum(cfg_quorum_w),
        .o_cfg_src_mac(cfg_mac_w), .o_cfg_round_ns(cfg_round_ns_w), .o_cfg_rounds_per_sec(cfg_rps_w),
        .o_cfg_tx_start_ns(cfg_tx_start_w), .o_cfg_ctrl_deadline_ns(cfg_deadline_w),
        .o_cfg_pay_cutoff_ns(cfg_cutoff_w), .o_cfg_pace_period(cfg_pace_w), .o_cfg_pay_start_ns(cfg_paystart_w),
        .o_cfg_frags_per_round(cfg_frags_w),
        .o_core_enable(csr_enable), .o_core_reboot(csr_reboot),
        .o_activate_pending(csr_pending), .i_activate_taken(activate_taken),
        .o_cfg_run_id(cfg_run_id), .o_cfg_membership(cfg_membership),
        .o_cfg_effective_round(cfg_effective_round),
        .i_halt(halt[node_index]), .i_timing_armed(timing_armed), .i_ptp_time_valid(time_valid),
        .i_config_excludes_self(excludes_self), .i_round_id(round_id[node_index]),
        .i_cur_run_id(dut.current_run_id_reg), .i_cur_sound_set(dut.current_sound_set_reg),
        .i_cur_membership(cur_membership),
        .i_halt_reason(halt_reason), .i_halt_round_id(halt_round_id),
        .i_halt_witness(halt_witness), .i_halt_membership(halt_membership),
        .i_halt_sound_set(halt_sound_set), .i_halt_prev_sound_set(halt_prev_sound_set),
        .i_halt_self_ack(halt_self_ack_w), .i_core_running(running_w),
        .o_cfg_watchdog_rounds(wd_rounds_w), .o_watchdog_kick(wd_kick_w), .i_watchdog_fired(wd_fired_w),
        .i_round_count(round_count),
        .i_commit_count(commit_count), .i_halt_count(halt_count),
        .i_time_fault_count(tfc_w),
        // not in this bench: the proposal ring, delivery, the datapath counters
        .i_prop_idle('0), .i_prop_error('0), .i_prop_pending('0), .i_prop_error_code('0),
        .i_prop_consumer('0), .i_prop_fetch('0), .i_prop_inflight('0), .i_prop_next('0), .i_prop_reads('0),
        .i_prop_read_errors('0), .i_unit_idle('0), .i_tag_high_water('0), .i_verdict_seq('0),
        .i_tx_ctrl_frames('0), .i_tx_pay_frames('0), .i_tx_empty('0), .i_tx_overrun('0),
        .i_tx_host_frames('0), .i_rx_frames('0),
        .i_rx_accept('0), .i_rx_ctrl('0), .i_rx_malformed('0), .i_rx_ctrl_late('0),
        .i_rx_window_drop('0), .i_rx_member_drop('0), .i_rx_sound_drop('0), .i_rx_run_drop('0),
        .i_rx_round_drop('0), .i_rx_host_frames('0), .i_rx_ack_disagree('0), .i_stage_push('0),
        .i_stage_full('0), .i_pay_desc('0), .i_pay_cpl('0), .i_pay_starve('0),
        .i_pres_late('0),
        .i_verdict_overflow('0)
    );

    synsus_core dut (
        .clk(clk), .rst(rst), .i_enable(enable_input && csr_enable && node_enable_mask[node_index]),
        .i_reboot(csr_reboot), .i_activate_pending(csr_pending),
        .o_activate_taken(activate_taken),
        .i_cfg_run_id(cfg_run_id), .i_cfg_membership(cfg_membership),
        .i_cfg_effective_round(cfg_effective_round),
        .i_cfg_node_id(cfg_node_id_w), .i_cfg_node_count(cfg_node_count_w), .i_cfg_quorum(cfg_quorum_w),
        .i_cfg_round_ns(cfg_round_ns_w), .i_cfg_rounds_per_sec(cfg_rps_w),
        .i_cfg_tx_start_ns(cfg_tx_start_w), .i_cfg_ctrl_deadline_ns(cfg_deadline_w),
        .i_cfg_pay_cutoff_ns(cfg_cutoff_w), .i_cfg_pay_pre_end_ns(32'd0), .i_cfg_pay_start_ns(cfg_paystart_w), .i_cfg_round_offset(64'd0), .i_cfg_pipe_depth(tb_pipe_depth),

        .i_ptp_tod_sec(time_seconds), .i_ptp_tod_ns(time_nanoseconds),
        .i_ptp_time_valid(time_valid), .i_ptp_step(time_step),


        .o_round_id(round_id[node_index]),
        .o_round_start_pulse(round_start[node_index]),
        .o_rx_ctrl_window(), .o_rx_pay_enable(),

        .o_tx_round_id(tx_round_id[node_index]),
        .o_tx_run_id(tx_run_id[node_index]),
        .o_tx_ctrl_window(ctrl_win[node_index]),
        .o_tx_pay_window(pay_open[node_index]),

        .i_self_ack(self_ack_of(node_index, round_id[node_index])),
        .i_rx_valid(rx_valid[node_index]),
        .i_rx_node_id(rx_node_id[node_index]),

        .o_commit_valid(commit_valid[node_index]),
        .o_commit_round_id(commit_round[node_index]),
        .o_commit_set(commit_set[node_index]),
        .o_commit_used_set(commit_used[node_index]),
        .o_event_valid(ev_valid_w), .o_event_kind(ev_kind_w), .o_event_reason(ev_reason_w),
        .o_event_round_id(ev_round_w), .o_event_run_id(ev_run_w), .o_event_set(ev_set_w),
        .o_event_witness(ev_wit_w), .o_event_used_set(ev_used_w), .o_event_row(ev_row_w),
        .i_cfg_watchdog_rounds(wd_rounds_w), .i_watchdog_kick(wd_kick_w && kick_mask[node_index]),
        .o_watchdog_fired(wd_fired_w),

        .o_halt(halt[node_index]),
        .o_timing_armed(timing_armed), .o_config_excludes_self(excludes_self),
        .o_cur_membership(cur_membership),
        .o_halt_reason(halt_reason), .o_halt_round_id(halt_round_id),
        .o_halt_witness(halt_witness), .o_halt_membership(halt_membership),
        .o_halt_sound_set(halt_sound_set), .o_halt_prev_sound_set(halt_prev_sound_set),
        .o_halt_self_ack(halt_self_ack_w), .o_running(running_w),
        .o_round_count(round_count),
        .o_commit_count(commit_count), .o_halt_count(halt_count),
        .o_time_fault_count(tfc_w)
    );

    assign node_sound_set[node_index] = dut.current_sound_set_reg;
    assign node_witness[node_index]   = dut.judged_witness_reg;
    assign node_running[node_index]   = dut.o_running;
    assign node_membership[node_index]   = cur_membership;
    assign node_core_running[node_index] = running_w;
    // One control frame a round: the control window's rising edge (the tx
    // engine sends it once while the window is high).
    reg ctrl_win_d = 1'b0;
    always @(posedge clk) ctrl_win_d <= ctrl_win[node_index];
    assign tx_start[node_index] = ctrl_win[node_index] && !ctrl_win_d;
    always @(posedge clk) if (ev_valid_w) begin
        check(!commit_valid[node_index], $sformatf("node %0d: an event on a commit's cycle", node_index));
        ev_kind[node_index]   <= ev_kind_w;   ev_reason[node_index] <= ev_reason_w;
        ev_round[node_index]  <= ev_round_w;  ev_run[node_index]    <= ev_run_w;
        ev_set[node_index]    <= ev_set_w;    ev_wit[node_index]    <= ev_wit_w;
        ev_used[node_index]   <= ev_used_w;   ev_row[node_index]    <= ev_row_w;
        ev_count[node_index]  <= ev_count[node_index] + 1;
    end
end
endgenerate

// -------------------------------------------------------------------------
// helpers
// -------------------------------------------------------------------------
integer error_count = 0;
integer check_count = 0;

task check(input condition, input string message);
begin
    check_count = check_count + 1;
    if (condition !== 1'b1) begin
        $display("[%0t] ERROR: %0s", $realtime, message);
        error_count = error_count + 1;
    end
end
endtask

reg        csr_last_acked = 1'b0;
reg [31:0] csr_read_value = 32'd0;

task csr_write(input [23:0] address, input [31:0] data);
    integer poll_count;
begin
    @(negedge clk);
    csr_write_addr = address; csr_write_data = data; csr_write_enable = 1'b1;
    csr_last_acked = 1'b0; poll_count = 0;
    while (!csr_last_acked && poll_count < 16) begin
        @(posedge clk); #0.1;
        if (csr_write_ack[0]) csr_last_acked = 1'b1;
        poll_count = poll_count + 1;
    end
    @(negedge clk); csr_write_enable = 1'b0;
end
endtask

task csr_read_node(input [23:0] address, input integer node);
    integer poll_count;
begin
    @(negedge clk);
    csr_read_addr = address; csr_read_enable = 1'b1;
    csr_last_acked = 1'b0; csr_read_value = 32'hDEAD_BEEF; poll_count = 0;
    while (!csr_last_acked && poll_count < 16) begin
        @(posedge clk); #0.1;
        if (csr_read_ack[node]) begin
            csr_last_acked = 1'b1;
            csr_read_value = csr_read_data[node];
        end
        poll_count = poll_count + 1;
    end
    @(negedge clk); csr_read_enable = 1'b0;
end
endtask

task wait_rounds(input integer count);
begin
    repeat (count * CYCLES_PER_ROUND) @(posedge clk);
end
endtask

// Bring all three nodes up together into a healthy run.
task bring_up(input [31:0] run_id_value);
    integer bring_up_i;
begin
    // A new run restarts the commit stream at a fresh round, so the continuity
    // monitor has to forget the previous frontier or it reports a false gap.
    for (bring_up_i = 0; bring_up_i < NODE_COUNT; bring_up_i = bring_up_i + 1)
        commit_seen[bring_up_i] = 1'b0;

    csr_write(REG_CONTROL, 32'h0000_0000);              // disable, so config unlocks
    csr_write(REG_CONFIG_RUN_ID, run_id_value);
    csr_write(REG_CONFIG_MEMBERSHIP, {24'd0, ALL_MEMBERS});
    csr_write(REG_CONFIG_EFFECTIVE_ROUND_LOW, 32'h0000_0100);
    enable_input = 1'b1;
    csr_write(REG_CONTROL, 32'h0000_0003);              // enable | activate
    wait_rounds(4);                                     // arm, activate, prime
end
endtask

// -------------------------------------------------------------------------
// commit observation
// -------------------------------------------------------------------------
integer    commit_count   [0:NODE_COUNT-1];
reg [63:0] last_commit_round [0:NODE_COUNT-1];
reg [31:0] last_commit_run_id[0:NODE_COUNT-1];
reg [7:0]  last_commit_set   [0:NODE_COUNT-1];
reg        commit_seen       [0:NODE_COUNT-1];
integer    halt_count [0:NODE_COUNT-1];

integer obs_i;
initial begin
    for (obs_i = 0; obs_i < NODE_COUNT; obs_i = obs_i + 1) begin
        commit_count[obs_i]      = 0;
        last_commit_round[obs_i]  = 64'd0;
        last_commit_run_id[obs_i] = 32'd0;
        last_commit_set[obs_i]   = 8'd0;
        commit_seen[obs_i]       = 1'b0;
        halt_count[obs_i]        = 0;
    end
end

// Continuous invariant: commits from one node must be strictly consecutive.
// A gap means a round was silently skipped.
always @(posedge clk) begin
    for (obs_i = 0; obs_i < NODE_COUNT; obs_i = obs_i + 1) begin
        if (commit_valid[obs_i]) begin
            // Continuity holds WITHIN a run, not across one. A new run_id means
            // the pipeline was reset - by a reboot or a live reconfiguration -
            // and the commit stream legitimately restarts. The gap it leaves is
            // exactly the round before activation (never judged) plus the activation round, so it is
            // checked rather than merely tolerated.
            if (commit_seen[obs_i] && tx_run_id[obs_i] != last_commit_run_id[obs_i])
                check(commit_round[obs_i] == last_commit_round[obs_i] + {62'd0, tb_pipe_depth} + 64'd1,
                      $sformatf("node %0d: first commit of a new run is round %0d after %0d; expected +D+1 (the D rounds before activation are never judged, then the activation round itself)",
                                obs_i, commit_round[obs_i], last_commit_round[obs_i]));
            else if (commit_seen[obs_i])
                check(commit_round[obs_i] == last_commit_round[obs_i] + 64'd1,
                      $sformatf("node %0d committed round %0d after %0d (gap)",
                                obs_i, commit_round[obs_i], last_commit_round[obs_i]));
            // The commit always trails the round in progress by exactly one:
            // round R gathers fragments, round R+1's control period gathers
            // the witnesses that judge them, and R is decided at that deadline -
            // inside R+1, never at the boundary into R+2.
            check(commit_round[obs_i] + {62'd0, tb_pipe_depth} == round_id[obs_i],
                  $sformatf("node %0d committed round %0d while in round %0d (lag != D)",
                            obs_i, commit_round[obs_i], round_id[obs_i]));
            check(round_offset_ns[obs_i] >= CTRL_PERIOD_NS && round_offset_ns[obs_i] < CTRL_PERIOD_NS + 100,
                  $sformatf("node %0d committed at %0d ns into the round; expected just past the control deadline (%0d)",
                            obs_i, round_offset_ns[obs_i], CTRL_PERIOD_NS));
            // What a commit was compared under is the sound set in force
            // before it: the previous commit's set within a run, the installed
            // membership at a run's first commit. The verdict record masks the
            // committed counts with it.
            if (commit_seen[obs_i] && tx_run_id[obs_i] == last_commit_run_id[obs_i])
                check(commit_used[obs_i] == last_commit_set[obs_i],
                      $sformatf("node %0d round %0d: compared under %02h, the set in force was %02h",
                                obs_i, commit_round[obs_i], commit_used[obs_i], last_commit_set[obs_i]));
            else
                check(commit_used[obs_i] == node_membership[obs_i],
                      $sformatf("node %0d round %0d: first commit of a run compared under %02h, installed %02h",
                                obs_i, commit_round[obs_i], commit_used[obs_i], node_membership[obs_i]));
            commit_count[obs_i]      = commit_count[obs_i] + 1;
            last_commit_round[obs_i]  = commit_round[obs_i];
            last_commit_run_id[obs_i] = tx_run_id[obs_i];
            last_commit_set[obs_i]   = commit_set[obs_i];
            commit_seen[obs_i]       = 1'b1;
        end
        if (halt[obs_i] && halt_count[obs_i] == 0)
            halt_count[obs_i] = 1;
    end
end

// -------------------------------------------------------------------------
// always-on safety monitors
// -------------------------------------------------------------------------
function automatic [3:0] popcount8(input [7:0] v);
    integer b;
    begin
        popcount8 = 4'd0;
        for (b = 0; b < 8; b = b + 1) popcount8 = popcount8 + {3'd0, v[b]};
    end
endfunction

// (1) Agreement. Two nodes committing the same round must commit the same
// thing - and what a node commits is its own ack vector for that round (the
// prefix of each node's fragments it holds). This is the property the whole
// protocol exists to provide, so it is checked continuously rather than inside
// any one test.
//
// NOT the sound set. That is each node's own view of who is still in, and it
// may legitimately differ: a node whose control frame reaches nobody in R+1
// is dropped by the others while it, still hearing them, keeps them all -
// and both sides commit the same vector for R.
localparam integer COMMIT_LOG_DEPTH = 64;
reg [63:0] commit_log_round [0:COMMIT_LOG_DEPTH-1];
reg [63:0] commit_log_vec   [0:COMMIT_LOG_DEPTH-1];
reg        commit_log_valid [0:COMMIT_LOG_DEPTH-1];

integer mon_i, log_idx;
initial for (mon_i = 0; mon_i < COMMIT_LOG_DEPTH; mon_i = mon_i + 1)
    commit_log_valid[mon_i] = 1'b0;

always @(posedge clk) begin
    for (mon_i = 0; mon_i < NODE_COUNT; mon_i = mon_i + 1) begin
        if (commit_valid[mon_i]) begin
            log_idx = commit_round[mon_i] % COMMIT_LOG_DEPTH;
            if (commit_log_valid[log_idx] &&
                commit_log_round[log_idx] == commit_round[mon_i]) begin
                check(commit_log_vec[log_idx] == vec_ack(mon_i),
                      $sformatf("AGREEMENT: round %0d committed as %016h by an earlier node, %016h by node %0d",
                                commit_round[mon_i], commit_log_vec[log_idx],
                                vec_ack(mon_i), mon_i));
            end else begin
                commit_log_valid[log_idx] = 1'b1;
                commit_log_round[log_idx] = commit_round[mon_i];
                commit_log_vec[log_idx]   = vec_ack(mon_i);
            end
        end
    end

    // (2) Tolerance bound. A commit means a quorum of witnesses agreed, and the
    // sound set IS that witness set - so a committing node must hold at least
    // QUORUM members. Checked at the commit rather than continuously: between
    // activation and its first evaluation a node legitimately holds whatever
    // membership the control plane handed it, which may itself be below quorum.
    // What must never happen is that it COMMITS from there.
    for (mon_i = 0; mon_i < NODE_COUNT; mon_i = mon_i + 1)
        if (!rst && commit_valid[mon_i])
            check(popcount8(node_sound_set[mon_i]) >= QUORUM[3:0],
                  $sformatf("TOLERANCE: node %0d committed round %0d with sound set %02h (%0d members) below quorum %0d",
                            mon_i, commit_round[mon_i], node_sound_set[mon_i],
                            popcount8(node_sound_set[mon_i]), QUORUM));
end

// -------------------------------------------------------------------------
// main
// -------------------------------------------------------------------------
integer n;
integer pipe_d;
reg [63:0] drop_round;
integer commits_before [0:NODE_COUNT-1];
integer tx_start_count [0:NODE_COUNT-1];
initial for (tsc_i = 0; tsc_i < NODE_COUNT; tsc_i = tsc_i + 1) ev_count[tsc_i] = 0;
integer tsc_i;
initial for (tsc_i = 0; tsc_i < NODE_COUNT; tsc_i = tsc_i + 1) tx_start_count[tsc_i] = 0;
always @(posedge clk)
    for (tsc_i = 0; tsc_i < NODE_COUNT; tsc_i = tsc_i + 1)
        if (tx_start[tsc_i]) tx_start_count[tsc_i] = tx_start_count[tsc_i] + 1;
integer    tx_before;
reg [63:0] stop_round;
reg [63:0] halt_round_read;
reg [63:0] self_ack_read;
reg [63:0] agreed_round;
integer    victim;
integer    byte_i;
reg [31:0] halt_count_before;
reg [63:0] target_round;

initial begin
    $dumpfile($sformatf("%s/tb_synsus_core_protocol_%0d.vcd", `SYNSUS_TB_BUILD, NODE_COUNT));
    $dumpvars(0, tb_synsus_core_protocol);

    rst = 1'b1; enable_input = 1'b0; time_advancing = 1'b0;
    repeat (10) @(posedge clk);
    time_advancing = 1'b1;
    rst = 1'b0;
    repeat (5) @(posedge clk);

    // ================= Test 0: healthy three-node run =================
    $display("[%0t] Test 0: healthy %0d-node run", $realtime, NODE_COUNT);
    bring_up(32'h0000_00A1);

    for (n = 0; n < NODE_COUNT; n = n + 1) begin
        check(!halt[n], $sformatf("node %0d halted during a healthy run", n));
        check(node_sound_set[n] == ALL_MEMBERS,
              $sformatf("node %0d sound set %02h, expected %02h",
                        n, node_sound_set[n], ALL_MEMBERS));
    end

    for (n = 0; n < NODE_COUNT; n = n + 1) commits_before[n] = commit_count[n];
    wait_rounds(10);
    for (n = 0; n < NODE_COUNT; n = n + 1) begin
        check(commit_count[n] - commits_before[n] >= 8,
              $sformatf("node %0d produced %0d commits over 10 rounds",
                        n, commit_count[n] - commits_before[n]));
        check(last_commit_set[n] == ALL_MEMBERS,
              $sformatf("node %0d commit set %02h, expected %02h",
                        n, last_commit_set[n], ALL_MEMBERS));
        check(!halt[n], $sformatf("node %0d halted mid-run", n));
    end

    // all three must agree on what they have committed
    agreed_round = last_commit_round[0];
    for (n = 1; n < NODE_COUNT; n = n + 1)
        check(last_commit_round[n] == agreed_round,
              $sformatf("node %0d frontier %0d != node0 %0d",
                        n, last_commit_round[n], agreed_round));

    csr_read_node(REG_CURRENT_RUN_ID, 0);
    check(csr_read_value == 32'h0000_00A1,
          $sformatf("CURRENT_RUN_ID %08h, expected 000000a1", csr_read_value));

    // ============ Test 1: a node goes silent; the rest shrink ============
    $display("[%0t] Test 1: node %0d stops transmitting", $realtime, GAGGED_NODE);
    link_enable_mask = AFTER_GAG[NODE_COUNT-1:0];
    wait_rounds(6);

    for (n = 0; n < GAGGED_NODE; n = n + 1) begin
        check(!halt[n], $sformatf("node %0d must survive losing one peer", n));
        check(node_sound_set[n] == AFTER_GAG,
              $sformatf("node %0d sound set %02h, expected %02h after shrink",
                        n, node_sound_set[n], AFTER_GAG));
    end
    check(halt[GAGGED_NODE],
          $sformatf("node %0d must halt once it is cut out of the sound set", GAGGED_NODE));

    csr_read_node(REG_HALT_REASON, GAGGED_NODE);
    check(csr_read_value[3:0] == HALT_NO_AGREED_ROW,
          $sformatf("node %0d halt reason %0d, expected %0d (no agreed row)",
                    GAGGED_NODE, csr_read_value[3:0], HALT_NO_AGREED_ROW));

    csr_read_node(REG_CURRENT_SOUND_SET, 0);
    check(csr_read_value[7:0] == AFTER_GAG,
          $sformatf("node 0 CURRENT_SOUND_SET %02h, expected %02h",
                    csr_read_value[7:0], AFTER_GAG));

    // the surviving pair must keep committing, now with the smaller set
    for (n = 0; n < GAGGED_NODE; n = n + 1) commits_before[n] = commit_count[n];
    wait_rounds(6);
    for (n = 0; n < GAGGED_NODE; n = n + 1) begin
        check(commit_count[n] - commits_before[n] >= 4,
              $sformatf("node %0d stopped committing after the shrink (%0d commits)",
                        n, commit_count[n] - commits_before[n]));
        check(last_commit_set[n] == AFTER_GAG,
              $sformatf("node %0d commit set %02h, expected %02h",
                        n, last_commit_set[n], AFTER_GAG));
    end
    check(halt_count[GAGGED_NODE] == 1,
          $sformatf("node %0d should have halted exactly once", GAGGED_NODE));

    // ============ Test 2: reboot the cluster with a fresh run_id =========
    $display("[%0t] Test 2: reboot and reactivate with a new run_id", $realtime);
    link_enable_mask = {NODE_COUNT{1'b1}};
    csr_write(REG_CONTROL, 32'h0000_0004);      // reboot pulse
    repeat (8) @(posedge clk);
    for (n = 0; n < NODE_COUNT; n = n + 1)
        check(!halt[n], $sformatf("node %0d still halted after reboot", n));

    bring_up(32'h0000_00B2);
    for (n = 0; n < NODE_COUNT; n = n + 1) begin
        check(!halt[n], $sformatf("node %0d failed to rejoin after reboot", n));
        check(node_sound_set[n] == ALL_MEMBERS,
              $sformatf("node %0d sound set %02h after rejoin, expected %02h",
                        n, node_sound_set[n], ALL_MEMBERS));
        check(tx_run_id[n] == 32'h0000_00B2,
              $sformatf("node %0d run_id %08h, expected 000000b2", n, tx_run_id[n]));
    end
    for (n = 0; n < NODE_COUNT; n = n + 1) commits_before[n] = commit_count[n];
    wait_rounds(6);
    check(commit_count[0] - commits_before[0] >= 4, "cluster did not resume committing");

    // ============ Test 3: the core records what it is handed =============
    // The receive filter - run, round, sound set, membership, and the ack
    // rung - lives in synsus_rx_engine. synsus_core keeps only a bounds check on the
    // mask the node id indexes. Pinning that stops anyone quietly re-adding a
    // filter here and ending up with two copies of the rule.
    //
    // Injected a few cycles after node 0's boundary, when the new PREVIOUS
    // stage holds only node 0 itself and no real control frame has arrived.
    $display("[%0t] Test 3: the core records what synsus_rx_engine hands it", $realtime);
    for (n = 0; n < NODE_COUNT; n = n + 1) commits_before[n] = commit_count[n];

    @(posedge round_start[0]);
    repeat (4) @(posedge clk);
    check(node_witness[0] == 8'h01, $sformatf("node 0 starts the stage witnessed by itself alone (%02h)", node_witness[0]));
    inject_target = 8'd0; inject_src = 8'd1;
    @(negedge clk); inject_valid = 1'b1;
    @(negedge clk); inject_valid = 1'b0;
    repeat (2) @(posedge clk);
    check(node_witness[0] == 8'h03,
          $sformatf("a trusted pulse from node 1 lands unfiltered (%02h)", node_witness[0]));

    // A node id past the configured cluster size would index past the
    // membership the evaluation masks with.
    inject_src = 8'd7;
    @(negedge clk); inject_valid = 1'b1;
    @(negedge clk); inject_valid = 1'b0;
    repeat (2) @(posedge clk);
    check(node_witness[0][7] == 1'b0, "a pulse from a node id past P_NODE_COUNT must not land");

    wait_rounds(5);
    check(!halt[0], "node 0 halted after an injected pulse");
    check(commit_count[0] - commits_before[0] >= 3,
          "node 0 stopped committing after an injected pulse");

    // ============ Test 4: a sound set that would grow does not ===========
    // Only reachable by injection: healthy traffic cannot make a node outside
    // the sound set trusted, because synsus_rx_engine refuses its frames. Shrink
    // the cluster first, then hand node 0 a trusted pulse from the node it
    // dropped.
    $display("[%0t] Test 4: sound set growth is rejected", $realtime);
    link_enable_mask = AFTER_GAG[NODE_COUNT-1:0];
    wait_rounds(6);
    check(node_sound_set[0] == AFTER_GAG,
          $sformatf("precondition: node 0 should have shrunk to %02h", AFTER_GAG));

    commits_before[0] = commit_count[0];
    @(posedge round_start[0]);
    repeat (4) @(posedge clk);
    inject_target = 8'd0; inject_src = GAGGED_NODE[7:0];
    @(negedge clk); inject_valid = 1'b1;
    @(negedge clk); inject_valid = 1'b0;
    wait_rounds(4);
    check(node_sound_set[0] == AFTER_GAG,
          $sformatf("node 0 sound set widened to %02h - monotonicity violated",
                    node_sound_set[0]));
    check(!halt[0] && commit_count[0] - commits_before[0] >= 3,
          "node 0 must keep committing: the stray pulse is masked, not fatal");

    // ============ Test 5: PTP fault halts a running node =================
    $display("[%0t] Test 5: PTP step halts the cluster", $realtime);
    link_enable_mask = {NODE_COUNT{1'b1}};
    csr_write(REG_CONTROL, 32'h0000_0004);       // reboot
    repeat (8) @(posedge clk);
    bring_up(32'h0000_00C3);
    check(!halt[0], "precondition: node 0 running before the step");

    @(negedge clk); time_step = 1'b1;
    @(negedge clk); time_step = 1'b0;
    repeat (6) @(posedge clk);

    for (n = 0; n < NODE_COUNT; n = n + 1)
        check(halt[n], $sformatf("node %0d did not halt on a PTP step", n));
    csr_read_node(REG_HALT_REASON, 0);
    check(csr_read_value[3:0] == HALT_TIME_FAULT,
          $sformatf("halt reason %0d, expected %0d (time fault)",
                    csr_read_value[3:0], HALT_TIME_FAULT));

    // a halted node must be silent even though the timing keeps running
    for (n = 0; n < NODE_COUNT; n = n + 1) commits_before[n] = commit_count[n];
    wait_rounds(4);
    for (n = 0; n < NODE_COUNT; n = n + 1)
        check(commit_count[n] == commits_before[n],
              $sformatf("node %0d kept committing while halted", n));

    // ====== Test 6: one-way loss on the first round of a run ================
    // Node DROP_SRC -> node DROP_VICTIM is dropped for exactly the ACTIVATION
    // round. The victim's vector about that round lacks DROP_SRC's fragment;
    // everyone else's has it. So in the next control period the victim agrees
    // with nobody and halts (no agreed row), while the others agree with each
    // other and drop the victim. A startup fault is not an exotic case, so the
    // checks below pin the halt reason, the witness record and the survivors'
    // sound set.
    $display("[%0t] Test 6: one-way loss on the activation round", $realtime);
    csr_write(REG_CONTROL, 32'h0000_0004);       // reboot
    repeat (8) @(posedge clk);

    for (n = 0; n < NODE_COUNT; n = n + 1) commit_seen[n] = 1'b0;
    csr_write(REG_CONTROL, 32'h0000_0000);
    csr_write(REG_CONFIG_RUN_ID, 32'h0000_00D4);
    csr_write(REG_CONFIG_MEMBERSHIP, {24'd0, ALL_MEMBERS});
    csr_write(REG_CONFIG_EFFECTIVE_ROUND_LOW, 32'h0000_0100);
    enable_input = 1'b1;
    csr_write(REG_CONTROL, 32'h0000_0003);       // enable | activate

    csr_read_node(REG_HALT_COUNT, DROP_VICTIM);
    halt_count_before = csr_read_value;

    wait (tx_run_id[0] == 32'h0000_00D4);        // the activation boundary
    #0.1;
    asym_drop_src   = DROP_SRC[7:0];
    asym_drop_dst   = DROP_VICTIM[7:0];
    asym_drop_round = round_id[0];
    wait_rounds(1);
    asym_drop_round = {64{1'b1}};                // one round only
    wait_rounds(4);

    for (n = 0; n < NODE_COUNT; n = n + 1)
        if (n != DROP_VICTIM)
            check(!halt[n],
                  $sformatf("node %0d must survive a loss it did not suffer", n));
    check(halt[DROP_VICTIM],
          $sformatf("node %0d must halt: its view of that round is uncorroborated",
                    DROP_VICTIM));

    csr_read_node(REG_HALT_REASON, DROP_VICTIM);
    check(csr_read_value[3:0] == HALT_NO_AGREED_ROW,
          $sformatf("node %0d halt reason %0d, expected %0d (no agreed row)",
                    DROP_VICTIM, csr_read_value[3:0], HALT_NO_AGREED_ROW));
    // The halt record says who agreed with the victim: nobody but itself.
    csr_read_node(REG_HALT_WITNESS, DROP_VICTIM);
    check(csr_read_value[7:0] == (8'd1 << DROP_VICTIM),
          $sformatf("node %0d HALT_WITNESS %02h, expected only itself (%02h)",
                    DROP_VICTIM, csr_read_value[7:0], 8'd1 << DROP_VICTIM));

    for (n = 0; n < NODE_COUNT; n = n + 1)
        if (n != DROP_VICTIM)
            check(node_sound_set[n] == AFTER_DROP,
                  $sformatf("node %0d sound set %02h, expected %02h",
                            n, node_sound_set[n], AFTER_DROP));

    for (n = 0; n < NODE_COUNT; n = n + 1) commits_before[n] = commit_count[n];
    wait_rounds(5);
    for (n = 0; n < NODE_COUNT; n = n + 1)
        if (n != DROP_VICTIM)
            check(commit_count[n] - commits_before[n] >= 3,
                  $sformatf("node %0d stopped committing after excluding node %0d",
                            n, DROP_VICTIM));
    check(last_commit_set[0] == AFTER_DROP,
          $sformatf("node 0 commit set %02h, expected %02h",
                    last_commit_set[0], AFTER_DROP));

    csr_read_node(REG_HALT_COUNT, DROP_VICTIM);
    check(csr_read_value == halt_count_before + 32'd1,
          $sformatf("HALT_COUNT %0d, expected %0d", csr_read_value, halt_count_before + 1));

    // ====== Test 7: walking the cluster down to its tolerance bound ========
    // Needs n >= 5. At n = 3 the bound is 2 and a quorum of 2 cannot shrink
    // below 2, so there is nothing to walk.
    //
    // Three one-way drops from the same source, in separate rounds, each one
    // knocking out a different victim. A 5-node cluster tolerates 2 failures;
    // the third must take everyone down. If the quorum were sized from each
    // node's own shrinking sound set, the survivors' bar would fall as fast as
    // their membership and a 2-node minority would sail past the bound and keep
    // committing - which the TOLERANCE monitor above is watching for.
    if (NODE_COUNT >= 5) begin
        $display("[%0t] Test 7: successive drops past the tolerance bound", $realtime);
        csr_write(REG_CONTROL, 32'h0000_0004);       // reboot
        repeat (8) @(posedge clk);
        bring_up(32'h0000_00E5);
        for (n = 0; n < NODE_COUNT; n = n + 1)
            check(!halt[n], $sformatf("precondition: node %0d running", n));

        for (victim = 1; victim <= 3; victim = victim + 1) begin
            @(posedge round_start[0]);
            #0.1;
            asym_drop_src   = DROP_SRC[7:0];
            asym_drop_dst   = victim[7:0];
            asym_drop_round = round_id[0];
            wait_rounds(1);
            asym_drop_round = {64{1'b1}};
            wait_rounds(4);
            $display("    after dropping %0d->%0d : sound sets %02h %02h %02h %02h %02h  halted %b%b%b%b%b",
                     DROP_SRC, victim,
                     node_sound_set[0], node_sound_set[1], node_sound_set[2],
                     node_sound_set[3], node_sound_set[4],
                     halt[0], halt[1], halt[2], halt[3], halt[4]);
        end

        // Two failures are survivable, the third is not.
        for (n = 0; n < NODE_COUNT; n = n + 1)
            check(halt[n],
                  $sformatf("node %0d still running after the cluster passed its tolerance bound", n));

        for (n = 0; n < NODE_COUNT; n = n + 1) commits_before[n] = commit_count[n];
        wait_rounds(4);
        for (n = 0; n < NODE_COUNT; n = n + 1)
            check(commit_count[n] == commits_before[n],
                  $sformatf("node %0d kept committing past the tolerance bound", n));
    end

    // ====== Test 8: live reconfiguration =================================
    // The cluster takes a new membership and run_id at a round the control
    // plane names, WITHOUT being stopped first. Cold start and reconfiguration
    // go through the same install path; the only difference is which state the
    // node was in when the effective round arrived.
    $display("[%0t] Test 8: live reconfiguration at a named round", $realtime);
    csr_write(REG_CONTROL, 32'h0000_0004);       // reboot
    repeat (8) @(posedge clk);
    link_enable_mask = {NODE_COUNT{1'b1}};
    asym_drop_round  = {64{1'b1}};
    bring_up(32'h0000_00F6);
    for (n = 0; n < NODE_COUNT; n = n + 1)
        check(!halt[n], $sformatf("precondition: node %0d running", n));

    // Stage the next config while the cluster keeps running.
    @(posedge round_start[0]);
    #0.1;
    target_round = round_id[0] + 64'd8;
    csr_write(REG_CONFIG_EFFECTIVE_ROUND_LOW,  target_round[31:0]);
    csr_write(REG_CONFIG_EFFECTIVE_ROUND_HIGH, target_round[63:32]);
    csr_write(REG_CONFIG_RUN_ID,     32'h0000_0A07);
    csr_write(REG_CONFIG_MEMBERSHIP, {24'd0, AFTER_GAG});
    csr_write(REG_CONTROL, 32'h0000_0003);       // stay enabled, arm the activation

    // Armed configs are frozen: a late write must not be able to move the
    // effective round out from under an activation that is already pending.
    csr_write(REG_CONFIG_RUN_ID, 32'hDEAD_BEEF);
    csr_read_node(REG_CONFIG_RUN_ID, 0);
    check(csr_read_value == 32'h0000_0A07,
          $sformatf("armed config must be write-locked, read back %08h", csr_read_value));

    // Nothing may change before the named round.
    wait_rounds(3);
    for (n = 0; n < NODE_COUNT; n = n + 1) begin
        check(tx_run_id[n] == 32'h0000_00F6,
              $sformatf("node %0d switched early: run_id %08h", n, tx_run_id[n]));
        check(!halt[n], $sformatf("node %0d halted while waiting to reconfigure", n));
    end
    check(round_id[0] < target_round, "test setup: should still be before the effective round");

    // Test 15 (the quiet round): the payload window opens as usual in the
    // rounds before E-1, stays shut through all of E-1, and opens again in E.
    while (round_id[0] < target_round - 64'd2) @(posedge round_start[0]);
    @(posedge tx_start[0]); repeat ((PAY_START_NS - PROP_DEAD_NS - GUARD_TIME_NS - ACK_FREEZE_NS) / CLK_PERIOD_NS + 3) @(posedge clk);
    check(pay_open[0], "Test 15: the payload window must open as usual two rounds before the activation");
    @(posedge round_start[0]);
    #0.1;
    check(round_id[0] == target_round - 64'd1, "Test 15: setup, the round before the activation");
    for (byte_i = 0; byte_i < CYCLES_PER_ROUND - 8; byte_i = byte_i + 1) begin
        check(!pay_open[0], "Test 15: the round before an activation must carry no payload, from its first cycle");
        @(posedge clk); #0.1;
    end

    // Cross the effective round. The continuity monitor handles the run change
    // by itself, and will assert that the gap is exactly 3 rounds.
    wait (round_id[0] >= target_round);
    @(posedge tx_start[0]); repeat ((PAY_START_NS - PROP_DEAD_NS - GUARD_TIME_NS - ACK_FREEZE_NS) / CLK_PERIOD_NS + 3) @(posedge clk);
    check(pay_open[0], "Test 15: the payload window must open again in the activation round");
    for (n = 0; n < GAGGED_NODE; n = n + 1)
        check(ev_kind[n] == EV_JOIN && ev_round[n] == target_round && ev_run[n] == 32'h0000_0A07 && ev_set[n] == AFTER_GAG,
              $sformatf("Test 13: node %0d's last event %0d round %0d run %08h set %02h, expected a JOIN of 00000a07 at %0d",
                        n, ev_kind[n], ev_round[n], ev_run[n], ev_set[n], target_round));
    check(ev_kind[GAGGED_NODE] == EV_LEAVE && ev_reason[GAGGED_NODE] == 8'd3,
          $sformatf("Test 13: the node a config excludes must report a LEAVE, reason 3 (got %0d / %0d)",
                    ev_kind[GAGGED_NODE], ev_reason[GAGGED_NODE]));
    wait_rounds(4);

    for (n = 0; n < GAGGED_NODE; n = n + 1) begin
        check(tx_run_id[n] == 32'h0000_0A07,
              $sformatf("node %0d run_id %08h, expected 00000a07 after reconfig",
                        n, tx_run_id[n]));
        check(node_sound_set[n] == AFTER_GAG,
              $sformatf("node %0d sound set %02h, expected %02h after reconfig",
                        n, node_sound_set[n], AFTER_GAG));
        check(!halt[n], $sformatf("node %0d halted across the reconfiguration", n));
    end

    // The node the new config drops must go quiet and say why - not halt, and
    // not silently look like it was never activated.
    check(!halt[GAGGED_NODE],
          $sformatf("node %0d should go idle, not halt, when dropped by a config", GAGGED_NODE));
    csr_read_node(REG_STATUS, GAGGED_NODE);
    check(csr_read_value[4] === 1'b1,
          $sformatf("node %0d STATUS.config_excludes_self not set (%08h)",
                    GAGGED_NODE, csr_read_value));

    // The surviving members must make progress under the new config.
    for (n = 0; n < GAGGED_NODE; n = n + 1) commits_before[n] = commit_count[n];
    wait_rounds(6);
    for (n = 0; n < GAGGED_NODE; n = n + 1) begin
        check(commit_count[n] - commits_before[n] >= 4,
              $sformatf("node %0d not committing after reconfig (%0d commits)",
                        n, commit_count[n] - commits_before[n]));
        check(last_commit_set[n] == AFTER_GAG,
              $sformatf("node %0d commit set %02h, expected %02h",
                        n, last_commit_set[n], AFTER_GAG));
    end

    // COMMIT_COUNT must track what the commit port actually emitted.
    csr_read_node(REG_COMMIT_COUNT_LOW, 0);
    check(csr_read_value == commit_count[0],
          $sformatf("COMMIT_COUNT %0d, testbench counted %0d", csr_read_value, commit_count[0]));

    // ====== Test 9: a config too small to hold a quorum ====================
    // Needs n >= 5. The quorum universe is the physical cluster size, so it does
    // NOT shrink with the membership. Proposing {n-2 .. n-1} therefore installs
    // fine and then simply cannot assemble a quorum - the pair that moved halts,
    // and the nodes the config drops go idle.
    //
    // Safe but stuck, and that is the whole cost of the fixed-universe
    // simplification: two groups can never both commit, but a cluster reduced
    // below its quorum can only be recovered by the control plane. The check
    // that matters is that nobody commits under the smaller config.
    if (NODE_COUNT >= 5) begin
        $display("[%0t] Test 9: a config below quorum cannot commit", $realtime);
        csr_write(REG_CONTROL, 32'h0000_0004);
        repeat (8) @(posedge clk);
        bring_up(32'h0000_0B08);
        for (n = 0; n < NODE_COUNT; n = n + 1)
            check(!halt[n], $sformatf("precondition: node %0d running", n));

        @(posedge round_start[0]);
        #0.1;
        target_round = round_id[0] + 64'd8;
        csr_write(REG_CONFIG_EFFECTIVE_ROUND_LOW,  target_round[31:0]);
        csr_write(REG_CONFIG_EFFECTIVE_ROUND_HIGH, target_round[63:32]);
        csr_write(REG_CONFIG_RUN_ID,     32'h0000_0BAD);
        csr_write(REG_CONFIG_MEMBERSHIP, {24'd0, TOO_SMALL});
        csr_write(REG_CONTROL, 32'h0000_0003);

        wait (round_id[0] >= target_round);
        for (n = 0; n < NODE_COUNT; n = n + 1) commits_before[n] = commit_count[n];
        wait_rounds(6);

        // The two that moved must halt rather than commit with a minority.
        for (n = NODE_COUNT-2; n < NODE_COUNT; n = n + 1)
            check(halt[n],
                  $sformatf("node %0d committed under a below-quorum config instead of halting", n));
        // The ones the config dropped go idle and say why.
        for (n = 0; n < NODE_COUNT-2; n = n + 1) begin
            check(!halt[n], $sformatf("node %0d should go idle, not halt", n));
            csr_read_node(REG_STATUS, n);
            check(csr_read_value[4] === 1'b1,
                  $sformatf("node %0d STATUS.config_excludes_self not set (%08h)",
                            n, csr_read_value));
        end
        // Nobody may have committed anything under the new config.
        for (n = 0; n < NODE_COUNT; n = n + 1)
            check(commit_count[n] - commits_before[n] <= 1,
                  $sformatf("node %0d committed %0d rounds under a below-quorum config",
                            n, commit_count[n] - commits_before[n]));
    end

    // ====== Test 10: the stop takes effect at the next round boundary ======
    // Software clears one node's enable in the middle of a round. That round
    // must finish as usual - its evaluation included - and the node must be
    // silent from the boundary on, without halting; the others see no control
    // frame from it in the next round, drop it at that evaluation and go on
    // (synsus_core THE STOP).
    $display("[%0t] Test 10: a stop takes effect at the round boundary", $realtime);
    csr_write(REG_CONTROL, 32'h0000_0004);
    repeat (8) @(posedge clk);
    bring_up(32'h0000_0C10);
    wait_rounds(2);
    for (n = 0; n < NODE_COUNT; n = n + 1)
        check(!halt[n], $sformatf("precondition: node %0d running", n));

    @(posedge tx_start[GAGGED_NODE]);   // its control frame is out; the deadline is still ahead
    #0.1;
    stop_round = round_id[GAGGED_NODE];
    commits_before[GAGGED_NODE] = commit_count[GAGGED_NODE];
    node_enable_mask[GAGGED_NODE] = 1'b0;
    repeat (20) @(posedge clk);
    check(node_running[GAGGED_NODE] && node_core_running[GAGGED_NODE],
          "a node whose enable fell mid-round must stay in its run until the boundary");
    csr_read_node(REG_STATUS, GAGGED_NODE);
    check(csr_read_value[5] === 1'b1,
          $sformatf("STATUS.running must stay set until the boundary (%08h)", csr_read_value));

    wait (round_id[GAGGED_NODE] == stop_round + 64'd1);
    repeat (4) @(posedge clk);
    check(!node_running[GAGGED_NODE] && !node_core_running[GAGGED_NODE],
          "the boundary after the stop must end the run");
    check(!halt[GAGGED_NODE], "a stop is a clean leave, not a halt");
    check(ev_kind[GAGGED_NODE] == EV_LEAVE && ev_reason[GAGGED_NODE] == 8'd1 && ev_round[GAGGED_NODE] == stop_round + 64'd1,
          $sformatf("Test 13: the stop must report a LEAVE, reason 1, round %0d (got kind %0d reason %0d round %0d)",
                    stop_round + 64'd1, ev_kind[GAGGED_NODE], ev_reason[GAGGED_NODE], ev_round[GAGGED_NODE]));
    check(commit_count[GAGGED_NODE] == commits_before[GAGGED_NODE] + 1,
          $sformatf("the stopping round's evaluation must still run: %0d commits after the request",
                    commit_count[GAGGED_NODE] - commits_before[GAGGED_NODE]));
    csr_read_node(REG_STATUS, GAGGED_NODE);
    check(csr_read_value[5] === 1'b0,
          $sformatf("STATUS.running must clear at the boundary (%08h)", csr_read_value));

    tx_before = tx_start_count[GAGGED_NODE];
    for (n = 0; n < GAGGED_NODE; n = n + 1) commits_before[n] = commit_count[n];
    wait_rounds(4);
    check(tx_start_count[GAGGED_NODE] == tx_before,
          $sformatf("a stopped node sent %0d control frames", tx_start_count[GAGGED_NODE] - tx_before));
    for (n = 0; n < GAGGED_NODE; n = n + 1) begin
        check(!halt[n], $sformatf("node %0d must survive a peer's clean leave", n));
        check(node_sound_set[n] == AFTER_GAG,
              $sformatf("node %0d sound set %02h after the leave, expected %02h", n, node_sound_set[n], AFTER_GAG));
        check(commit_count[n] - commits_before[n] >= 3,
              $sformatf("node %0d stopped committing after the leave", n));
    end
    node_enable_mask = {NODE_COUNT{1'b1}};

    // ====== Test 11: the configuration stays locked until the run is over ===
    // Clearing CORE_CONTROL.enable mid-round: the 0x040 block must refuse
    // writes while the core still runs (STATUS.running), and take them once
    // the boundary has ended the run.
    $display("[%0t] Test 11: configuration locked until the stop has taken effect", $realtime);
    csr_write(REG_CONTROL, 32'h0000_0004);
    repeat (8) @(posedge clk);
    bring_up(32'h0000_0C11);
    wait_rounds(2);
    @(posedge tx_start[0]);
    #0.1;
    stop_round = round_id[0];
    csr_write(REG_CONTROL, 32'h0000_0000);
    csr_read_node(REG_STATUS, 0);
    check(csr_read_value[5] === 1'b1, "STATUS.running right after the enable is cleared");
    csr_write(REG_CFG_ROUND_NS, ROUND_LENGTH_NS + 32'd1000);
    csr_read_node(REG_CFG_ROUND_NS, 0);
    check(csr_read_value == ROUND_LENGTH_NS,
          $sformatf("CFG_ROUND_NS took a write while the core still ran (%0d)", csr_read_value));
    wait (round_id[0] == stop_round + 64'd1);
    repeat (4) @(posedge clk);
    csr_read_node(REG_STATUS, 0);
    check(csr_read_value[5] === 1'b0, "STATUS.running after the boundary");
    for (n = 0; n < NODE_COUNT; n = n + 1)
        check(!halt[n], $sformatf("node %0d: a cluster that stops at one boundary halts nobody", n));
    csr_write(REG_CFG_ROUND_NS, ROUND_LENGTH_NS + 32'd1000);
    csr_read_node(REG_CFG_ROUND_NS, 0);
    check(csr_read_value == ROUND_LENGTH_NS + 32'd1000, "CFG_ROUND_NS must take a write once the run is over");
    csr_write(REG_CFG_ROUND_NS, ROUND_LENGTH_NS);

    // ====== Test 12: the halt record keeps our own row ======================
    // HALT_SELF_ACK is the tracker's vector frozen at the evaluation that
    // halted: read in round HALT_ROUND + 1, about HALT_ROUND. The bench's
    // vector names the round it is read in.
    $display("[%0t] Test 12: the halt record carries our own ack vector", $realtime);
    bring_up(32'h0000_0C12);
    wait_rounds(2);
    link_enable_mask = AFTER_GAG[NODE_COUNT-1:0];
    wait_rounds(6);
    check(halt[GAGGED_NODE], "precondition: the gagged node halts");
    csr_read_node(REG_HALT_ROUND_LOW, GAGGED_NODE);
    halt_round_read = {32'd0, csr_read_value};
    csr_read_node(REG_HALT_SELF_ACK_LOW, GAGGED_NODE);
    self_ack_read[31:0] = csr_read_value;
    csr_read_node(REG_HALT_SELF_ACK_HIGH, GAGGED_NODE);
    self_ack_read[63:32] = csr_read_value;
    check(self_ack_read == self_ack_of(GAGGED_NODE, halt_round_read + 64'd1),
          $sformatf("HALT_SELF_ACK %016h, expected %016h (frozen at the evaluation of round %0d)",
                    self_ack_read, self_ack_of(GAGGED_NODE, halt_round_read + 64'd1), halt_round_read));
    check(ev_kind[GAGGED_NODE] == EV_HALT && ev_reason[GAGGED_NODE] == {4'd0, HALT_NO_AGREED_ROW}
          && ev_round[GAGGED_NODE] == halt_round_read && ev_row[GAGGED_NODE] == self_ack_read,
          $sformatf("Test 13: the halt must report a HALT with the record's reason, round and row (got kind %0d reason %0d round %0d row %016h)",
                    ev_kind[GAGGED_NODE], ev_reason[GAGGED_NODE], ev_round[GAGGED_NODE], ev_row[GAGGED_NODE]));
    link_enable_mask = {NODE_COUNT{1'b1}};

    // ====== Test 14: the host watchdog ======================================
    // The watchdog in rounds; every node is kicked every two rounds except one.
    // That one leaves at a boundary (reason 2, STATUS bit 6) without halting,
    // the others drop it and go on; and nobody kicked in time leaves at all.
    $display("[%0t] Test 14: the host watchdog fences a node whose control plane stopped kicking", $realtime);
    csr_write(REG_CONTROL, 32'h0000_0004);
    repeat (8) @(posedge clk);
    csr_write(REG_WATCHDOG, 32'd6);
    bring_up(32'h0000_0C14);
    kick_mask = {NODE_COUNT{1'b1}};
    for (n = 0; n < 8; n = n + 1) begin
        csr_write(REG_KICK, 32'd1);
        wait_rounds(2);
    end
    for (n = 0; n < NODE_COUNT; n = n + 1)
        check(node_running[n], $sformatf("Test 14: node %0d, kicked in time, must keep running", n));
    kick_mask[GAGGED_NODE] = 1'b0;
    for (n = 0; n < 6; n = n + 1) begin
        csr_write(REG_KICK, 32'd1);
        wait_rounds(2);
    end
    check(!node_running[GAGGED_NODE] && !halt[GAGGED_NODE], "Test 14: the unkicked node must have left, not halted");
    check(ev_kind[GAGGED_NODE] == EV_LEAVE && ev_reason[GAGGED_NODE] == 8'd2,
          $sformatf("Test 14: its last event must be a LEAVE, reason 2 (got %0d / %0d)", ev_kind[GAGGED_NODE], ev_reason[GAGGED_NODE]));
    csr_read_node(REG_STATUS, GAGGED_NODE);
    check(csr_read_value[6] === 1'b1, $sformatf("Test 14: STATUS.watchdog_fired (%08h)", csr_read_value));
    for (n = 0; n < GAGGED_NODE; n = n + 1) begin
        check(node_running[n] && !halt[n], $sformatf("Test 14: node %0d must go on without the fenced one", n));
        check(node_sound_set[n] == AFTER_GAG, $sformatf("Test 14: node %0d sound set %02h", n, node_sound_set[n]));
    end
    csr_write(REG_WATCHDOG, 32'd0);
    kick_mask = {NODE_COUNT{1'b1}};

    // ====== Test 16: the pipeline, D = 2 and D = 3 ============================
    // Round R is decided at R+D's control deadline. The
    // commit monitor checks the lag (D) and the gap at a new run (D+1) on every
    // commit; here a run at each depth must commit every round, and a one-way
    // loss in round X must halt its victim on round X - at X+D, not earlier,
    // and with X in the halt record - while the others drop it and go on.
    for (pipe_d = 2; pipe_d <= 3; pipe_d = pipe_d + 1) begin
        $display("[%0t] Test 16: the pipeline at D = %0d", $realtime, pipe_d);
        link_enable_mask = {NODE_COUNT{1'b1}};
        csr_write(REG_CONTROL, 32'h0000_0004);       // reboot
        repeat (8) @(posedge clk);
        tb_pipe_depth = pipe_d[1:0];
        bring_up(32'h0000_00E0 + pipe_d);
        wait_rounds(pipe_d);                         // the priming rounds
        for (n = 0; n < NODE_COUNT; n = n + 1) commits_before[n] = commit_count[n];
        wait_rounds(10);
        for (n = 0; n < NODE_COUNT; n = n + 1) begin
            check(!halt[n], $sformatf("Test 16 D=%0d: node %0d halted in a healthy run", pipe_d, n));
            check(commit_count[n] - commits_before[n] >= 9,
                  $sformatf("Test 16 D=%0d: node %0d made %0d commits in 10 rounds", pipe_d, n, commit_count[n] - commits_before[n]));
        end
        @(posedge round_start[0]); #0.1;
        drop_round = round_id[0];
        asym_drop_src   = DROP_SRC[7:0];
        asym_drop_dst   = DROP_VICTIM[7:0];
        asym_drop_round = drop_round;
        wait_rounds(1);
        asym_drop_round = {64{1'b1}};
        // decided at drop_round + D: not before
        while (round_id[0] < drop_round + pipe_d) @(posedge clk);
        check(!halt[DROP_VICTIM], $sformatf("Test 16 D=%0d: the victim must not halt before round X+D", pipe_d));
        wait_rounds(2);
        check(halt[DROP_VICTIM], $sformatf("Test 16 D=%0d: the victim must halt at X+D", pipe_d));
        csr_read_node(REG_HALT_ROUND_LOW, DROP_VICTIM);
        check(csr_read_value == drop_round[31:0],
              $sformatf("Test 16 D=%0d: HALT_ROUND %0d, expected the round of the loss %0d", pipe_d, csr_read_value, drop_round[31:0]));
        for (n = 0; n < NODE_COUNT; n = n + 1)
            if (n != DROP_VICTIM) begin
                check(!halt[n], $sformatf("Test 16 D=%0d: node %0d must survive", pipe_d, n));
                check(node_sound_set[n] == AFTER_DROP,
                      $sformatf("Test 16 D=%0d: node %0d sound set %02h, expected %02h", pipe_d, n, node_sound_set[n], AFTER_DROP));
            end
        for (n = 0; n < NODE_COUNT; n = n + 1) commits_before[n] = commit_count[n];
        wait_rounds(5);
        for (n = 0; n < NODE_COUNT; n = n + 1)
            if (n != DROP_VICTIM)
                check(commit_count[n] - commits_before[n] >= 4,
                      $sformatf("Test 16 D=%0d: node %0d stopped committing", pipe_d, n));
    end
    csr_write(REG_CONTROL, 32'h0000_0004);
    repeat (8) @(posedge clk);
    tb_pipe_depth = 2'd1;

    // ---------------------------- summary --------------------------------
    $display("--------------------------------------------------");
    for (n = 0; n < NODE_COUNT; n = n + 1)
        $display("node %0d: commits=%0d  halted=%0b", n, commit_count[n], halt[n]);
    $display("checks : %0d", check_count);
    $display("errors : %0d", error_count);
    $display("--------------------------------------------------");
    if (error_count == 0) $display("[%0t] ALL TESTS PASSED", $realtime);
    else                  $display("[%0t] %0d FAILURES", $realtime, error_count);
    $finish;
end

initial begin
    #20_000_000;
    $display("[%0t] TIMEOUT", $realtime);
    $finish;
end

endmodule

`resetall
