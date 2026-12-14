`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * synsus_core - time, the round pipeline (D+1 rounds), the evaluation and the halt.
 *
 * It never sees a count. synsus_rx_engine tells it, per peer per round, only
 * whether that peer is TRUSTED - its control frame cleared every rung,
 * including "its ack vector equals ours". The core counts
 * those against a quorum; the vectors themselves live in synsus_presence_tracker.
 *
 * It has no register bus. The control plane's settings arrive on the i_cfg_*
 * / i_enable / i_reboot / i_activate_pending ports and everything software may
 * read leaves on o_* ports; synsus_csr holds the registers and the map
 * (CFG_* at 0x040, CORE_* at 0x100, HALT_* at 0x140, the round / commit /
 * halt counters at 0x400).
 *
 * NOTHING ABOUT THE CLUSTER OR THE ROUND IS A PARAMETER HERE. Node id, node
 * count, quorum, round length, round offset, pipeline depth and the instants
 * of a round (control frame out, control deadline, payload cutoff, pre-window
 * end) arrive on i_cfg_* ports from synsus_csr's 0x040 block, final numbers
 * the control plane derived and checked. The FPGA derives nothing and checks
 * nothing about them. They must be still while the core is enabled or
 * running - synsus_csr refuses writes then - because the timing below reads
 * them every cycle.
 */

module synsus_core #(
    // Round cur - D's counts freeze this long before our control frame leaves
    // (o_ack_open), so the ack it carries is final.
    parameter integer P_ACK_FREEZE_NS = 32,
    // The most nodes this build serves (synsus_dataplane P_NODE_MAX, LIMITS2[31:24]):
    // the member mask never names one past it, so everything per node above it
    // folds away. The control plane keeps CFG_NODE's count within it.
    parameter integer P_NODE_MAX  = 8
) (
    input wire                              clk,
    input wire                              rst,
    // ---- the control plane (synsus_csr) -----------------------------------
    // i_enable is a level: low stops the clock work and the protocol - at the
    // next round boundary if the node is running (see THE STOP below), at once
    // otherwise. Reboot stops at once and forgets the halt and the installed run. An activation is requested by
    // holding i_activate_pending; the core takes it at the first round start at
    // or past i_cfg_effective_round and says so on o_activate_taken. synsus_csr
    // keeps the i_cfg_* values still while the request is pending.
    input wire                              i_enable,
    input wire                              i_reboot,
    input wire                              i_activate_pending,
    output wire                             o_activate_taken,
    input wire [31:0]                       i_cfg_run_id,
    input wire [7:0]                        i_cfg_membership,
    input wire [63:0]                       i_cfg_effective_round,

    // ---- the cluster and the round (synsus_csr 0x040) ----------------------
    input wire [7:0]                        i_cfg_node_id,
    input wire [7:0]                        i_cfg_node_count,
    input wire [3:0]                        i_cfg_quorum,
    input wire [31:0]                       i_cfg_round_ns,
    input wire [31:0]                       i_cfg_rounds_per_sec,   // 1e9 / i_cfg_round_ns
    input wire [31:0]                       i_cfg_tx_start_ns,      // control frame out: x, any offset
    input wire [31:0]                       i_cfg_ctrl_deadline_ns, // control frames in by; evaluate
    input wire [31:0]                       i_cfg_pay_cutoff_ns,    // no fragment starts after
    input wire [31:0]                       i_cfg_pay_pre_end_ns,   // fragments before the control frame until; 0 = none
    input wire [31:0]                       i_cfg_pay_start_ns,     // fragments after the control frame from
    // O, added to every round id (synsus_csr CFG_ROUND_OFFSET):
    // round_id = PHC ns / round_ns + O. 0 is the absolute mapping.
    input wire [63:0]                       i_cfg_round_offset,
    // D, the pipeline depth (synsus_csr CFG_PIPE_DEPTH, 1..3): round R is decided
    // at round R+D's control deadline. 1 is the round without a pipeline.
    input wire [1:0]                        i_cfg_pipe_depth,

    // ---- the host watchdog (synsus_csr 0x12C, 0x130) ------------------------
    // Rounds without a kick after which a running node leaves at the next
    // boundary, as if its enable had been cleared (0 = off). The control plane
    // kicks; a node whose control plane is gone fences itself, and its peers
    // see a clean leave.
    input wire [23:0]                       i_cfg_watchdog_rounds,
    input wire                              i_watchdog_kick,
    output wire                             o_watchdog_fired,      // sticky until a reboot or an activation

    // PTP timestamp interface
    input wire [47:0]                       i_ptp_tod_sec,
    input wire [31:0]                       i_ptp_tod_ns,
    input wire                              i_ptp_time_valid,
    input wire                              i_ptp_step,

    // Timing signals
    output wire [63:0]                      o_round_id,
    output wire                             o_round_start_pulse,

    // One window and one enable, selected by the frame's own KIND field in
    // synsus_rx_engine. The control frame has a deadline; payload does not.
    output wire                             o_rx_ctrl_window,
    output wire                             o_rx_pay_enable,

    // The round in progress and the run: round_id_reg and current_run_id_reg
    // themselves. synsus_tx_engine samples them when it admits a frame (only
    // while a transmit window is high, so from the cycle after the boundary on),
    // the verdict writer at a commit.
    output wire [63:0]                      o_tx_round_id,
    output wire [31:0]                      o_tx_run_id,
    // THE TRANSMIT SCHEDULE, two levels; synsus_tx_engine decides nothing about
    // time. o_tx_ctrl_window is high from x (CFG_TX_START_NS) to the end of the
    // round: our control frame goes out once while it is. o_tx_pay_window is
    // high while a fragment may start: [16 ns, CFG_PAY_PRE_END_NS), before the
    // control frame (the control frame mid-round; none with PRE_END 0), and
    // [CFG_PAY_START_NS, CFG_PAY_CUTOFF_NS) after it. Both gated like every
    // protocol output; the payload window is also shut in the quiet rounds
    // before an activation.
    output wire                             o_tx_ctrl_window,
    output wire                             o_tx_pay_window,
    // High while round cur - D's counts are still open: from the boundary until
    // x - ack_freeze (x = CFG_TX_START_NS). synsus_rx_engine takes, and
    // synsus_presence_tracker counts, a fragment D rounds old only while it is. With
    // x = ack_freeze (the control frame at the round's start) it is never high, and a
    // round's counts close at the boundary into R+D. Pure timing.
    output wire                             o_ack_open,

    // ---- the receive filter's state, exported for synsus_rx_engine --------------
    // The receive filter lives in synsus_rx_engine, in one place: asking the core
    //   for a verdict per header would cost a cycle of receive bandwidth and put a
    //   combinational round trip between modules in the frame path. These two
    //   outputs plus o_round_id, the receive windows and o_ack_open are the
    //   core's part of the state the filter needs. They are the registers
    //   themselves, not a copy, so nothing can drift out of step with them.
    //
    //   The run id changes only at a round boundary (an activation), the sound
    //   set only at the evaluation, after the control deadline (a peer dropped
    //   there has the rest of its fragments refused, RX_SOUND_DROP).
    //   synsus_rx_engine consumes them combinationally - a pipeline register on
    //   this path would judge a frame under the old value for a cycle after
    //   either change.
    output wire [31:0]                      o_rx_run_id,     // the run frames must claim
    output wire [7:0]                       o_rx_sound_set,  // whose control frames are still believed

    // ---- our ack vector about round cur - D, in plain counts (synsus_presence_tracker's
    // o_self_row: the counts, 0 outside current_sound_set_reg; the wire
    // carries the same vector with count + 1 for the members) ----------------
    // Read only to freeze it into the halt record: the control plane's recovery
    // needs the halting node's row for the round it halted on, and the tracker
    // forgets it four rounds later.
    input wire [63:0]                       i_self_ack,

    // ---- trusted peers, from synsus_rx_engine ---------------------------------
    // One pulse per peer control frame that cleared every rung, the last of
    // which is "its ack vector equals ours". That makes the peer a WITNESS for
    // the round being decided; nothing else about the frame reaches this module.
    input wire                              i_rx_valid,
    input wire [7:0]                        i_rx_node_id,

    // The decision. o_commit_set is the SOUND SET it leaves in force - who is
    // still in. What was committed of each node is our own ack vector for that
    // round, which synsus_verdict_dma_writer reads from synsus_presence_tracker.
    output reg                              o_commit_valid,
    output reg [63:0]                       o_commit_round_id,
    output reg [7:0]                        o_commit_set,
    // The sound set the evaluation compared under - the one in force before
    // this decision. What was committed of node k is our count for it if k is
    // in this set and nothing otherwise: a node outside it was dropped earlier,
    // our ack vector said bottom for it, and the commit says 0
    // (synsus_verdict_dma_writer zeroes the record's counts with it): what is
    // committed is the vector we sent, in plain counts.
    output reg [7:0]                        o_commit_used_set,
    // last_ctrl_ts for the verdict record: when the latest control frame that
    // made a witness for the committed round was taken (4-byte stamp,
    // synsus_packet.vh), 0 if only we were. Its margin to the control deadline is
    // the margin ctrl_prop leaves.
    output reg [31:0]                       o_commit_last_ctrl_ts = 32'd0,

    // ---- the core's other state changes, for the verdict ring -------------
    // One pulse per event, never on the cycle of a commit: a halt (an
    // evaluation's or a time fault's), a leave (the stop or the watchdog at a
    // boundary, or an activation that excludes us) and a join (an activation
    // taking effect). The host - application and control plane alike - reads
    // them in the same ordered stream as the commits (synsus_verdict.vh, KIND).
    output reg                              o_event_valid = 1'b0,
    output reg [1:0]                        o_event_kind = 2'd0,      // SYNSUSV_KIND_HALT / _LEAVE / _JOIN
    output reg [7:0]                        o_event_reason = 8'd0,    // HALT_* or SYNSUSV_LEAVE_*
    output reg [63:0]                       o_event_round_id = 64'd0,
    output reg [31:0]                       o_event_run_id = 32'd0,
    output reg [7:0]                        o_event_set = 8'd0,       // halt: set produced; leave: set in force; join: membership
    output reg [7:0]                        o_event_witness = 8'd0,   // halt: who agreed with us
    output reg [7:0]                        o_event_used_set = 8'd0,  // halt: the set compared under
    output reg [63:0]                       o_event_row = 64'd0,      // halt: our ack vector

    output wire                             o_halt,

    // ---- for the registers (synsus_csr) -----------------------------------
    output wire                             o_timing_armed,
    output wire                             o_config_excludes_self,
    output wire [7:0]                       o_cur_membership,
    // The halt record: captured at the decision, cleared only by a reboot.
    output wire [3:0]                       o_halt_reason,
    output wire [63:0]                      o_halt_round_id,
    output wire [7:0]                       o_halt_witness,
    output wire [7:0]                       o_halt_membership,
    output wire [7:0]                       o_halt_sound_set,
    output wire [7:0]                       o_halt_prev_sound_set,
    // Our ack vector at the halt: about HALT_ROUND for an evaluation's halt
    // (reasons 1-5), about HALT_ROUND - D for a time fault (6),
    // which halts in the middle of the open round.
    output wire [63:0]                      o_halt_self_ack,
    // In S_RUN: on the wire. Stays high after i_enable falls until the round
    // boundary that ends the run; synsus_csr keeps the configuration still until
    // it drops.
    output wire                             o_running,
    output wire [63:0]                      o_round_count,
    output wire [63:0]                      o_commit_count,
    output wire [31:0]                      o_halt_count,
    output wire [31:0]                      o_time_fault_count
);

// THE EVALUATION INSTANT
//   Every ack vector about round R is on the wire in round R+D's control
//   period (D = i_cfg_pipe_depth; 1 without a pipeline) and
//   nothing admitted after the control deadline can add a witness -
//   synsus_rx_engine drops a late control frame outright. So the witnesses for R
//   are complete at the control deadline of R+D, and that is where R is decided
//   (for D = 1):
//
//     latency = Tc + Tp + Tc = 2*Tc + Tp
//
//   rather than at the boundary into R+2, which would add the whole payload
//   period for nothing. The pulse is the deadline plus a few cycles: the last
//   header beat is judged against a one-cycle-delayed window, synsus_rx_engine
//   registers its pulse, and this module sets the bit on the next edge, so the
//   last witness lands on the edge after the deadline's falling edge is seen:
//   a settle of 1 misses it, 2 catches it, 8 leaves a margin of six cycles.
//   synsus_csr publishes it in BUILD so the control plane can keep the deadline
//   clear of the boundary.
localparam integer CTRL_END_SETTLE_CYCLES = 8;

// ================================================================
//              SECTION 1:  State published to the registers
// ================================================================
// SECTION 3 state
reg [31:0]  current_run_id_reg     = 32'd0;
reg [7:0]   current_sound_set_reg  = 8'd0;
reg [7:0]   installed_membership_reg = 8'd0;

// SECTION 3 takes the activation request once round_id reaches the effective
// round; synsus_csr drops the request when it sees this.
wire        protocol_activate_consumed;

// SECTION 4 halt record
reg [3:0]   halt_reason_reg          = 4'd0;
reg [63:0]  halt_round_id_reg        = 64'd0;
reg [7:0]   halt_witness_reg         = 8'd0;
reg [7:0]   halt_membership_reg      = 8'd0;
reg [7:0]   halt_sound_set_reg       = 8'd0;
reg [7:0]   halt_previous_sound_set_reg  = 8'd0;
reg [63:0]  halt_self_ack_reg        = 64'd0;
reg [63:0]  commit_count_reg         = 64'd0;
// the host watchdog: rounds since the last kick while running
reg [23:0]  wd_count_reg             = 24'd0;
reg         wd_fired_reg             = 1'b0;
// a time fault's halt event, sent the cycle after (it may land on a commit's)
reg         tf_event_pending_reg     = 1'b0;
reg [31:0]  halt_count_reg           = 32'd0;
// Set when an activation was consumed but the named config did not include this
// node. Without it that path is silent and looks identical to "never activated".
reg         config_excludes_self_reg = 1'b0;

assign o_activate_taken       = protocol_activate_consumed;
assign o_config_excludes_self = config_excludes_self_reg;
assign o_cur_membership       = installed_membership_reg;
assign o_halt_reason          = halt_reason_reg;
assign o_halt_round_id        = halt_round_id_reg;
assign o_halt_witness         = halt_witness_reg;
assign o_halt_membership      = halt_membership_reg;
assign o_halt_sound_set       = halt_sound_set_reg;
assign o_halt_prev_sound_set  = halt_previous_sound_set_reg;
assign o_halt_self_ack        = halt_self_ack_reg;
assign o_watchdog_fired       = wd_fired_reg;
assign o_commit_count         = commit_count_reg;
assign o_halt_count           = halt_count_reg;

// ================================================================
//          SECTION 2: Timing and Round Generation
// ================================================================
//
//  round_id = sec * ROUNDS_PER_SECOND + ns / ROUND_LENGTH_NS + O
//
//  (O = CFG_ROUND_OFFSET, constant within a log.) round_id is a pure function
//  of absolute PTP time, therefore:
//    - every node agrees by construction, regardless of when it was enabled
//    - it is recomputed from the clock at every boundary, so it cannot drift
//      and PTP frequency adjustment (slew) is absorbed automatically
//    - a node that halts and reboots re-derives it without any resync protocol
//
//  ROUND_LENGTH_NS must divide 1e9 so that the second rollover coincides exactly
//  with a round boundary; otherwise every second would end with a short round.
//
//  A PTP step, a loss of lock, or time moving backwards is treated as a fault:
//  the scheduler disarms and the FSM halts (SECTION 3). Recovery
//  is deliberately NOT automatic - the control plane must re-activate with a
//  fresh run_id, otherwise the node would rejoin reusing round_ids it has
//  already spoken for.
// ================================================================
reg [47:0]      previous_second_reg = 48'd0;
// previous_second_reg + 1, registered with it: keeps the 48-bit add off the
// second_jumped -> time_fault -> halt record path; nothing needs it sooner.
reg [47:0]      previous_second_inc_reg = 48'd1;
reg             second_valid_reg = 1'b0;
reg             timing_armed_reg = 1'b0;
reg [63:0]      round_id_reg = 64'd0;
reg [31:0]      next_boundary_ns_reg = 32'd0;
reg [31:0]      round_base_ns_reg = 32'd0;
reg             round_start_pulse_reg = 1'b0;
reg [31:0]      time_fault_count_reg = 32'd0;
reg             time_fault_previous_reg = 1'b0;
reg [63:0]      round_count_reg = 64'd0;

// THE STOP. Software clearing i_enable while the node is running ends the run
// at the next round boundary, not on the spot: the round in progress keeps its
// control frame, its payload up to the cutoff and its evaluation, and from the
// boundary B on the node is silent. Every fragment it started was therefore
// whole at every peer, and the peers see a node whose control frame of round B
// never comes: they agree on its counts, commit round B-D with them (its last
// round for D = 1) and drop it at that evaluation - a clean leave, never a half
// round (the control plane fences a node this way). Until the boundary the
// clock must keep running, so the enable the timing sees is held high while the
// run lasts. Reboot is the immediate stop.
wire state_running;                         // state_reg == S_RUN, below
wire core_enable    = i_enable || (state_running && !i_reboot);
wire timing_running = core_enable && i_ptp_time_valid;

// second counter: normal increment vs jump
wire second_changed     = second_valid_reg && (i_ptp_tod_sec != previous_second_reg);
wire second_advanced    = timing_running && second_changed && (i_ptp_tod_sec == previous_second_inc_reg);
wire second_jumped      = timing_running && second_changed && (i_ptp_tod_sec != previous_second_inc_reg);

// round boundary detection
wire round_boundary_hit = timing_running && timing_armed_reg && (i_ptp_tod_ns >= next_boundary_ns_reg);

// Time faults. i_ptp_step is Corundum's own "the timestamp was stepped" flag;
// the backward check is a belt-and-braces fallback.
wire time_moved_backward = timing_running && timing_armed_reg && (i_ptp_tod_ns < round_base_ns_reg) && !second_changed;
wire time_fault  = timing_running && (i_ptp_step || second_jumped || time_moved_backward);

// ---- Second base and position in the second: two small sequential units ----
//
//  round_id = sec * ROUNDS_PER_SECOND + ns / ROUND_LENGTH_NS (+ O, below)
//
// Written combinationally, the multiply is a 48 x 18-bit constant product and
// the divide a 32-bit division by a constant that is not a power of two: a
// compressor tree and a restoring divider, both deep, both on the arming
// path, both feeding registers the timing engine sees as ordinary 4 ns paths.
// Neither value is needed more than once per second (the product) or once
// per activation (the quotient), so both are computed bit-serially instead:
// one adder each, 34 cycles per result, running continuously. Each result is
// tagged with the seconds value it was computed from; the consumers check the
// tag, so a result that straddled a rollover is simply not used.
//
// The product: shift-and-add over the bits of i_cfg_rounds_per_sec. Bits
// shifted past 64 fall off: round ids are mod 2^64.
localparam integer SEQ_STEPS = 32;
//
// The two run in lockstep off one step counter, from the same sample of the
// PHC, so one seconds tag and one valid bit serve both results.
//
// The divider brings the numerator down MSB first and shifts the quotient bit
// in at the bottom of the same register, so after 32 steps div_n_reg IS the
// quotient.

reg [5:0]  seq_step_reg = 6'd0;
reg [47:0] seq_sec_reg = 48'd0;         // the sec both results are for
reg [63:0] mul_a_reg = 64'd0;           // sec, shifted left one bit per step
reg [31:0] mul_b_reg = 32'd0;           // rounds per second, shifted right
reg [63:0] mul_acc_reg = 64'd0;
reg [31:0] div_ns_reg = 32'd0;          // the ns sampled for this division
reg [31:0] div_n_reg = 32'd0;           // numerator bits out at the top, quotient bits in at the bottom
reg [32:0] div_r_reg = 33'd0;

reg [63:0] second_base_reg = 64'd0;     // the last complete product
reg [31:0] pos_q_reg = 32'd0;           // the last quotient: ns / round length
reg [31:0] pos_base_reg = 32'd0;        // the round's first ns
reg [47:0] second_base_sec_reg = 48'd0; // and the sec both belong to
reg        second_base_valid_reg = 1'b0;
reg [63:0] next_second_base_reg = 64'd0;

wire [32:0] div_r_next = {div_r_reg[31:0], div_n_reg[31]};
wire        div_q_bit  = (div_r_next >= {1'b0, i_cfg_round_ns});

always @(posedge clk) begin
    if (seq_step_reg == 6'd0) begin
        seq_sec_reg  <= i_ptp_tod_sec;
        mul_a_reg    <= {16'd0, i_ptp_tod_sec};
        mul_b_reg    <= i_cfg_rounds_per_sec;
        mul_acc_reg  <= 64'd0;
        div_ns_reg   <= i_ptp_tod_ns;
        div_n_reg    <= i_ptp_tod_ns;
        div_r_reg    <= 33'd0;
        seq_step_reg <= 6'd1;
    end else if (seq_step_reg <= SEQ_STEPS) begin
        if (mul_b_reg[0]) mul_acc_reg <= mul_acc_reg + mul_a_reg;
        mul_a_reg    <= mul_a_reg << 1;
        mul_b_reg    <= mul_b_reg >> 1;
        div_r_reg    <= div_q_bit ? div_r_next - {1'b0, i_cfg_round_ns} : div_r_next;
        div_n_reg    <= {div_n_reg[30:0], div_q_bit};
        seq_step_reg <= seq_step_reg + 6'd1;
    end else begin
        // O goes in here, once per product: every round id is derived from
        // second_base_reg (arming, the second rollover, +1 at a boundary), and
        // this keeps the add off the tod -> round_id_reg path.
        second_base_reg       <= mul_acc_reg + i_cfg_round_offset;
        pos_q_reg             <= div_n_reg;
        pos_base_reg          <= div_ns_reg - div_r_reg[31:0];
        second_base_sec_reg   <= seq_sec_reg;
        second_base_valid_reg <= 1'b1;
        seq_step_reg          <= 6'd0;
    end
    next_second_base_reg <= second_base_reg + {32'd0, i_cfg_rounds_per_sec};
    if (rst) begin
        seq_step_reg          <= 6'd0;
        second_base_valid_reg <= 1'b0;
    end
end

// A position is usable for arming when both results belong to the second we
// are in now and the round it names has not ended yet (the division is up to
// 34 cycles old; if a boundary passed meanwhile, the next result is used).
wire position_ready = second_base_valid_reg
                   && (second_base_sec_reg == i_ptp_tod_sec)
                   && (i_ptp_tod_ns >= pos_base_reg)
                   && (i_ptp_tod_ns < pos_base_reg + i_cfg_round_ns);

always @(posedge clk) begin
    previous_second_reg     <= i_ptp_tod_sec;
    previous_second_inc_reg <= i_ptp_tod_sec + 48'd1;
    second_valid_reg        <= 1'b1;
    round_start_pulse_reg   <= 1'b0;
    time_fault_previous_reg <= time_fault;

    if (rst) begin
        previous_second_reg     <= 48'd0;
        previous_second_inc_reg <= 48'd1;
        second_valid_reg    <= 1'b0;
        timing_armed_reg    <= 1'b0;
        round_id_reg        <= 64'd0;
        next_boundary_ns_reg    <= 32'd0;
        round_base_ns_reg       <= 32'd0;
        time_fault_count_reg    <= 32'd0;
        round_count_reg         <= 64'd0;
        time_fault_previous_reg <= 1'b0;
    end
    else if (!timing_running) begin
        timing_armed_reg    <= 1'b0;
        round_id_reg        <= 64'd0;
        next_boundary_ns_reg   <= 32'd0;
        round_base_ns_reg      <= 32'd0;
    end
    else if (time_fault) begin
        // Give up the current alignment. Count only the rising edge so a
        // sustained fault (e.g. loss of lock) does not inflate the counter.
        timing_armed_reg <= 1'b0;
        if (!time_fault_previous_reg) time_fault_count_reg <= time_fault_count_reg + 32'd1;
    end
    else if (!timing_armed_reg && !second_changed && position_ready) begin
        // Align to absolute time. The round we land in is a partial one, so no
        // round_start is emitted for it; the first pulse comes from the next
        // natural boundary. position_ready guarantees the product and the
        // quotient were both computed from the second we are in and that the
        // round they name is still in progress - arming takes up to ~70 cycles
        // after enable, never a wrong value.
        timing_armed_reg     <= 1'b1;
        round_id_reg         <= second_base_reg + {32'd0, pos_q_reg};
        round_base_ns_reg    <= pos_base_reg;
        next_boundary_ns_reg <= pos_base_reg + i_cfg_round_ns;
    end
    else if (second_advanced) begin
        // Second rollover. Because the round length divides 1e9 (synsusd checks) this
        // is also a round boundary, so realigning here costs nothing and cancels any drift. The
        // realignment uses the product of the second just ended, which has been
        // stable for a whole second; if the multiplier happens to be mid-way
        // through a fresh one, round_id + 1 is the same number.
        round_id_reg        <= (second_base_sec_reg == previous_second_reg)
                             ? next_second_base_reg : round_id_reg + 64'd1;
        round_base_ns_reg   <= 32'd0;
        next_boundary_ns_reg    <= i_cfg_round_ns;
        round_start_pulse_reg   <= 1'b1;
        round_count_reg     <= round_count_reg + 64'd1;
    end
    else if (round_boundary_hit) begin
        round_id_reg            <= round_id_reg + 64'd1;
        round_base_ns_reg       <= next_boundary_ns_reg;
        next_boundary_ns_reg    <= next_boundary_ns_reg + i_cfg_round_ns;
        round_start_pulse_reg   <= 1'b1;
        round_count_reg         <= round_count_reg + 64'd1;
    end
end

// ---------------- windows: offset -> level -> edge pulse ----------------
wire [31:0] round_offset_ns = i_ptp_tod_ns - round_base_ns_reg;

// A round starts in two ways - the offset reaching the next boundary, or the
// second advancing (the ns field wraps; round_id_reg moves on either). On that
// cycle the offset still reads the old round's end, but the level registered
// there is the one the new round's first cycle sees - with the round id already
// moved on - so that cycle counts as offset 0.
wire round_starts       = round_boundary_hit || second_advanced;
// The control deadline. No lower bound: a peer whose clock runs slightly ahead
// may send early. The round_id in the header says which round a frame belongs
// to; the deadline only says whether it is still in time.
wire rx_ctrl_window_active = timing_armed_reg && (round_offset_ns < i_cfg_ctrl_deadline_ns);
// Our control frame's window: from x (CFG_TX_START_NS) to the end of the
// round. It is closed on the cycle a round starts (offset 0 there, below x), so
// it falls with the round id's move: a control frame taken while it is high
// carries the round it was due in.
wire tx_ctrl_window_active = timing_armed_reg && !round_starts && (round_offset_ns >= i_cfg_tx_start_ns);
// The payload window, two spans. Before our control frame: from 16 ns, by when
// synsus_tx_engine reads this round's id (from the cycle after the boundary),
// to CFG_PAY_PRE_END_NS, which the control plane ends (prop - ctrl_prop) before
// our control frame, so no fragment of ours meets the round's control frames at
// a receiver's switch egress (the same band the cutoff keeps before the NEXT
// round's control frame). After it: from CFG_PAY_START_NS = x plus the skew
// gap (2 guard + a control frame's wire time: every peer's control frame of
// the round has left by then, so none can queue behind a fragment of ours at a
// switch egress) to the cutoff, the last instant a fragment of this round may
// start.
wire tx_pay_window_active  = timing_armed_reg &&
                             (((round_offset_ns >= 32'd16) && (round_offset_ns < i_cfg_pay_pre_end_ns)) ||
                              ((round_offset_ns >= i_cfg_pay_start_ns) && (round_offset_ns < i_cfg_pay_cutoff_ns)));
// Round cur - D's counts stay open until x - ack_freeze: the ack about it
// leaves at x. A round's first cycle counts as offset 0 (above); otherwise a
// fragment of the previous round landing on it would be dropped. With x at the
// ack freeze the level is never high.
wire ack_open_active       = timing_armed_reg && (round_starts ? (P_ACK_FREEZE_NS < i_cfg_tx_start_ns)
                                                               : (round_offset_ns + P_ACK_FREEZE_NS < i_cfg_tx_start_ns));

reg rx_ctrl_window_previous_reg = 1'b0;
// The deadline's falling edge, then a short shift register to let the last
// admitted witness land before the mask is read.
// One bit wider than the evaluation settle so the shift is well formed at 1.
reg  [CTRL_END_SETTLE_CYCLES:0] ctrl_end_shift_reg = {(CTRL_END_SETTLE_CYCLES+1){1'b0}};
wire ctrl_end_edge      = rx_ctrl_window_previous_reg && !rx_ctrl_window_active;
wire ctrl_end_pulse_reg = ctrl_end_shift_reg[CTRL_END_SETTLE_CYCLES-1];

always @(posedge clk) begin
    if (rst || !timing_running) begin
        rx_ctrl_window_previous_reg <= 1'b0;
        ctrl_end_shift_reg          <= {(CTRL_END_SETTLE_CYCLES+1){1'b0}};
    end else begin
        rx_ctrl_window_previous_reg <= rx_ctrl_window_active;
        ctrl_end_shift_reg <= {ctrl_end_shift_reg[CTRL_END_SETTLE_CYCLES-1:0], ctrl_end_edge};
    end
end

// Driven by the SECTION 3 FSM. Gates every protocol-visible output, so a halted
// or not-yet-activated node stays silent on the wire.
wire protocol_active;

assign o_round_id             = round_id_reg;
assign o_timing_armed         = timing_armed_reg;
assign o_round_count          = round_count_reg;
assign o_round_start_pulse    = round_start_pulse_reg;
// The control deadline, gated the same way.
assign o_rx_ctrl_window     = rx_ctrl_window_previous_reg && protocol_active;
// Payload has no deadline. This is not a window - it is "the protocol is
// running", and synsus_rx_engine admits a payload frame on that plus the round_id in
// its header. Naming it a window would invite someone to put a time bound back
// into it, which is exactly what the rate cap made unnecessary.
assign o_rx_pay_enable      = protocol_active;
// THE D ROUNDS BEFORE A RECONFIGURATION CARRY NO PAYLOAD. An activation at
// round E resets the pipeline, so rounds E-D..E-1 are never evaluated: whatever
// was sent in them would never be committed - proposals taken from the ring and
// lost. With an activation pending for E, the payload window stays shut from
// round E-D on; the proposals wait in the ring and go out in E, under the new
// run. Registered: a 64-bit compare does not
// belong on the tx engine's path, and a cycle's delay at a boundary is inside
// the dead time before the first fragment anyway.
// The value for the round about to open is computed a round ahead and taken on
// the edge that opens it, so the window is shut from that round's first cycle.
//
// One subtractor answers this and the activation (activation_due, below):
// d = round - E, signed. round >= E is d >= 0, round + D >= E is d >= -D, and
// round + D + 1 >= E is d >= -D-1.
// d >= -m for m <= 4 is d >= 0, or d in [-8, -1] (bits 64..3 all ones) with
// its low three bits, read as 8 + d, at least 8 - m: a 62-input AND and a
// 4-bit compare, not a 65-bit one.
wire [64:0] act_d    = {1'b0, round_id_reg} - {1'b0, i_cfg_effective_round};
wire        act_due  = !act_d[64];
wire        act_near = &act_d[64:3];
wire [3:0]  act_low  = {1'b0, act_d[2:0]};
wire        act_ge_mD  = act_due || (act_near && act_low >= 4'd8 - {2'd0, i_cfg_pipe_depth});
wire        act_ge_mD1 = act_due || (act_near && act_low >= 4'd7 - {2'd0, i_cfg_pipe_depth});
reg reconfig_quiet_reg = 1'b0;
reg reconfig_quiet_next_reg = 1'b0;     // the same, for the round after this one
always @(posedge clk) begin
    reconfig_quiet_next_reg <= i_activate_pending && act_ge_mD1;
    if (round_boundary_hit || second_advanced)          // round_id_reg moves on this edge
        reconfig_quiet_reg <= reconfig_quiet_next_reg;
    else
        reconfig_quiet_reg <= i_activate_pending && act_ge_mD;
end
// Registered: keeps the PHC -> round offset -> compare chain off
// synsus_tx_engine's admission path. A window one cycle late is inside every
// margin the control plane keeps. The transmit windows are gated like every
// protocol output, so a halted or not-yet-activated node stays silent on the
// wire.
reg tx_ctrl_window_reg = 1'b0;
reg tx_pay_window_reg  = 1'b0;
reg ack_open_reg = 1'b0;
always @(posedge clk) begin
    tx_ctrl_window_reg <= tx_ctrl_window_active;
    tx_pay_window_reg  <= tx_pay_window_active;
    ack_open_reg       <= ack_open_active;
end
assign o_tx_ctrl_window = tx_ctrl_window_reg && protocol_active;
assign o_tx_pay_window  = tx_pay_window_reg && protocol_active && !reconfig_quiet_reg;
assign o_ack_open           = ack_open_reg;
assign o_time_fault_count   = time_fault_count_reg;

// ================================================================
//              SECTION 3:  Consensus Logic
// ================================================================
//
//  A round is judged D rounds after it starts (D = i_cfg_pipe_depth; D = 1
//  without a pipeline):
//
//    round N .. N+D-1         fragments of N are counted (synsus_presence_tracker),
//                             the last ones arriving up to the boundary into N+D -
//                             or, with the control frame at offset x, up to x -
//                             ack_freeze into N+D (o_ack_open); then the counts are
//                             our ack vector for N
//    round N+D   as JUDGED    collects WITNESSES for round N: peers whose round
//                             N+D control frame carried a vector equal to the
//                             one we sent (count + 1 for the sender's sound
//                             set's members, 0 outside)
//    deadline of N+D          judged: commits or halts
//
//  Only the round being judged needs state here: it is round_id - D, and it
//  exists once the run has lasted D rounds (eval_from_round_reg). The rounds
//  in between are only counts, which live in synsus_presence_tracker.
//
//  Two rounds (D = 1) is the floor, not a tuning constant: a node cannot know whom it
//  heard in round N until N is over, and its peers cannot learn that until N+1.
//  The judgement itself is one cycle of combinational logic and lands a few
//  cycles after the control deadline, inside the round, so it costs no round.
//  After activation this shows up as D boundaries (E .. E+D-1) that shift and
//  skip before the first real evaluation, in E+D.
//
//  What travels in a round N+D control frame is the RAW OBSERVATION of round N -
//  how many fragments of each node the sender actually holds - not anything the
//  evaluation derived. That is the whole safety argument: two nodes whose
//  vectors are equal hold identical fragments, so quorum intersection pins what
//  is committed. Broadcasting a derived value
//  instead would make every node emit the same thing even when their receptions
//  differed, which hides asymmetric loss from everyone except its victim.
//
//  At every round boundary the pipeline shifts one place, and at every control
//  deadline exactly one evaluation runs. That single evaluation feeds the halt
//  decision, the sound-set update and the commit output.
//
//  Bitmaps are 8 bits wide throughout to match the ports; only the low
//  i_cfg_node_count bits are ever populated.
// ================================================================

// Naming rule in this module: "current_" is what the wire and the evaluation
// use now (current_run_id, current_sound_set); what only records the control
// plane's configuration carries "installed_" or "config_".
localparam [7:0] NODE_MAX_MASK = (1 << P_NODE_MAX) - 1;
wire [7:0] MEMBER_MASK = ((8'd1 << i_cfg_node_count[3:0]) - 8'd1) & NODE_MAX_MASK;
wire [2:0] SELF        = i_cfg_node_id[2:0];

localparam [3:0] HALT_NONE              = 4'd0;
localparam [3:0] HALT_NO_AGREED_ROW     = 4'd1;
// 2..5 are reserved (see the evaluation)
localparam [3:0] HALT_TIME_FAULT        = 4'd6;

// event kinds and leave reasons: synsus_verdict.vh's SYNSUSV_KIND_* / SYNSUSV_LEAVE_*
localparam [1:0] EV_HALT  = 2'd1;
localparam [1:0] EV_LEAVE = 2'd2;
localparam [1:0] EV_JOIN  = 2'd3;
localparam [7:0] LEAVE_STOP     = 8'd1;     // software cleared the enable
localparam [7:0] LEAVE_WATCHDOG = 8'd2;     // no kick for i_cfg_watchdog_rounds
localparam [7:0] LEAVE_EXCLUDED = 8'd3;     // an activation named a membership without us

wire wd_expired = (i_cfg_watchdog_rounds != 24'd0) && (wd_count_reg >= i_cfg_watchdog_rounds);

localparam [1:0] S_IDLE = 2'd0;   // disabled, stopped, or waiting for an activation
localparam [1:0] S_RUN  = 2'd1;   // participating
localparam [1:0] S_HALT = 2'd2;   // ambiguity or a timing loss; silent until rebooted

reg [1:0] state_reg = S_IDLE;

// ------------------ the judged round ------------------

reg        judged_valid_reg = 1'b0;
// The round being judged is round_id - D: it is read only at the control deadline
// in S_RUN, and the round does not move between its boundary and its deadline
// (the control plane keeps the deadline plus the evaluation settle inside the
// round).
wire [63:0] judged_round_id = round_id_reg - {62'd0, i_cfg_pipe_depth};
// The first round in which a judgement runs: the activation round + D. Set at
// the activation, so the boundary needs a compare, not an add.
reg [63:0] eval_from_round_reg = 64'd0;

// Who has been a witness for the judged round so far: ourselves, set at the
// boundary, and every peer synsus_rx_engine has trusted since.
reg [7:0]  judged_witness_reg = 8'd0;

// When the judged round's latest witness came (for last_ctrl_ts).
reg [29:0] judged_last_ns_reg  = 30'd0;
reg        judged_last_any_reg = 1'b0;

// ------------------ the evaluation ------------------
// Combinational, evaluated continuously; sampled once per round, at the
// control deadline (ctrl_end_pulse_reg), which is when the judged round's
// witnesses are complete. Nothing else reads it for the rest of the round, so
// there is no reason to pipeline this.
//
// current_sound_set_reg decides WHOSE TRUST COUNTS here: a witness outside it
// is masked off, so the witness set is contained in the current sound set by
// construction rather than by an argument about what the receive path does. It
// must never decide how many witnesses are needed - that is QUORUM.
wire [7:0] eval_witness_mask  = judged_witness_reg & current_sound_set_reg & MEMBER_MASK;

function [3:0] popcount8(input [7:0] v);
    integer k;
begin
    popcount8 = 4'd0;
    for (k = 0; k < 8; k = k + 1) popcount8 = popcount8 + {3'd0, v[k]};
end
endfunction
wire [3:0] eval_witness_count = popcount8(eval_witness_mask);

// Our own vector is agreed once a quorum of members - ourselves included -
// broadcast one identical to it. We must still believe ourselves: a node the
// last evaluation dropped from its own sound set has nothing to agree on.
// The quorum is the control plane's number (N/2+1 of the physical cluster,
// synsusd); this module only compares against it.
wire       eval_agreed_row_valid = current_sound_set_reg[SELF]
                                && (eval_witness_count >= i_cfg_quorum);

// The witnesses ARE the sound set: both are "members whose vector equals
// ours", so popcount(sound_set) == witness_count >= quorum by construction.
wire [7:0] eval_sound_set = eval_witness_mask;

// The sound set may shrink but never grow: that monotonicity is what keeps two
// partitions from both believing they hold the agreement. eval_sound_set is
// the witness mask, ANDed with current_sound_set_reg (the set derived at the
// previous boundary), so it holds by construction.

// ------------------------------------------------------------- activation
// Cold start and reconfiguration are the same event: wait until absolute time
// reaches the round the control plane named, then install and go. S_RUN takes
// one too: a running node must be able to take a new membership at the round
// the control plane picked, without being stopped first. Requiring a stop
// would mean the cluster has to halt in order to reconfigure.
//
// S_HALT does not. A halted node has to be rebooted before it can rejoin;
// letting an activation lift it straight out of S_HALT would be the automatic
// recovery this design rules out everywhere else.
wire activation_due = (state_reg != S_HALT)
                   && i_activate_pending
                   && act_due;                          // round >= E

// A config that does not name this node is not something to activate into; the
// node would have to halt on its first evaluation anyway.
wire activation_includes_self = i_cfg_membership[SELF];

// No cross-config overlap rule is needed: with a fixed quorum universe, a group
// that splits off under a new config and the group that stays under the old one
// draw their quorums from the same set, so at most one of them can ever reach
// quorum. A config too small to hold a quorum simply halts its own members.
wire activation_fires = activation_due && activation_includes_self;

// Taken at the boundary whether it was installed, refused (it excludes us), or
// overtaken by a stop or the watchdog at the same boundary; in the last case
// the control plane sees a node that is not running and activates again.
assign protocol_activate_consumed = round_start_pulse_reg && activation_due;

// -------------------------------------------------------------- timing loss
// A step, a backward jump or a lost lock all mean the same thing: this node can
// no longer say which round it is in. Recovery is never automatic - the control
// plane must reactivate with a fresh run_id, otherwise the node rejoins reusing
// round_ids it has already spoken for.
wire timing_lost = time_fault || !i_ptp_time_valid;

// Software deliberately stopping us is a clean shutdown to S_IDLE. Note this is
// NOT !timing_running: that also covers !i_ptp_time_valid, which is a fault and
// must reach S_HALT instead. Folding the two together would turn every PTP
// unlock into a silent, auto-recovering restart.
wire protocol_stop = i_reboot || !core_enable;

// ---------------------------------------------------------------- receive
// The receive rule - sender inside the current sound set, matching run,
// matching round, protocol running, and an ack vector equal to the one we
// sent - is applied by synsus_rx_engine. It is NOT repeated here: two copies of a dynamic
// rule that must agree is precisely the failure this arrangement avoids.
//
// What survives here is a bounds check on this module's own storage: the
// witness mask is indexed by the node id, and a pulse naming ourselves would
// count us twice. It is a comparison against two registers, so it costs
// nothing and cannot drift.
wire        rx_node_in_range = (i_rx_node_id < i_cfg_node_count) && (i_rx_node_id != i_cfg_node_id);
wire [2:0]  rx_index         = i_rx_node_id[2:0];
wire        rx_accept        = i_rx_valid && rx_node_in_range;

// ----------------------------------------------------------------- events
// Everything below changes on these, decoded once. A round has two instants -
// its boundary (round_start_pulse_reg) and its control deadline
// (ctrl_end_pulse_reg), which never share a cycle - and a timing loss may come
// on any cycle.
//
// At a boundary, at most one of leave, join and exclude, in that order:
//   leave    software cleared the enable, or the watchdog expired: THE STOP
//            (SECTION 2) takes effect here, this boundary ends the run, nothing
//            of the round now opening goes out and nothing gathered so far is
//            evaluated any more
//   join     an activation is due and names us: install it
//   exclude  an activation is due and does not name us: go quiet rather than
//            activate into a certain halt
//   shift    none of these, running: the judged round moves on one
// Activation is ahead of the shift: evidence gathered under the outgoing
// config must not be judged under the incoming one.
//
// At the control deadline, the judged round is judged: it commits, or it
// halts. It halts for one reason only, no agreed row; nothing else can fail
// once eval_agreed_row_valid holds:
//   - what is committed is our own vector, which we hold by definition;
//   - our own bit is in the new set: we set it at the boundary,
//     eval_agreed_row_valid needs current[SELF], and the node id is below the
//     node count (MEMBER_MASK);
//   - the new set is contained in the old: the witness mask is ANDed with
//     current_sound_set_reg.
wire at_boundary = round_start_pulse_reg;
wire ev_leave    = at_boundary && state_running && (!i_enable || wd_expired);
wire ev_join     = at_boundary && !ev_leave && activation_fires;
wire ev_exclude  = at_boundary && !ev_leave && activation_due && !activation_includes_self;
wire ev_shift    = at_boundary && state_running && !ev_leave && !activation_due;
wire ev_judge    = ctrl_end_pulse_reg && state_running && judged_valid_reg;
wire ev_commit   = ev_judge && eval_agreed_row_valid;
wire ev_halt     = ev_judge && !eval_agreed_row_valid;
wire ev_tfault   = state_running && timing_lost;

// ------------------------------------------------------------- the state
// A halt wins over anything a boundary does on the same cycle; a stop or a
// reboot wins over everything, the halt included.
always @(posedge clk) begin
    if (ev_halt || ev_tfault)         state_reg <= S_HALT;
    else if (ev_join)                 state_reg <= S_RUN;
    else if (ev_leave || ev_exclude)  state_reg <= S_IDLE;
    if (protocol_stop || rst)         state_reg <= S_IDLE;
end

// ------------------------------------------------------- the judged round
always @(posedge clk) begin
    // A round-N control frame carries the sender's vector about round N-D, so
    // its trust lands in the judged round, which is evaluated at this round's
    // control deadline, once no more of them can arrive. Getting this split
    // wrong shifts the whole protocol by a round.
    if (rx_accept) begin
        judged_witness_reg[rx_index] <= 1'b1;
        judged_last_ns_reg           <= i_ptp_tod_ns[29:0];
        judged_last_any_reg          <= 1'b1;
    end
    // The boundary only SHIFTS. The round judged until here was judged at this
    // round's control deadline; if it was not - it was never valid, or the
    // deadline was lost to a re-arm - it is simply overwritten. The round judged
    // from here starts with one witness: us. Our vector about it is
    // synsus_presence_tracker's and goes out in our control frame without
    // passing through here. Written after the receive above on purpose: a frame
    // landing on the boundary cycle is ambiguous about its round, so it is
    // dropped; none does, the control deadline closes well before the boundary.
    if (ev_shift) begin
        judged_valid_reg    <= (round_id_reg >= eval_from_round_reg);
        judged_witness_reg  <= (8'd1 << SELF);
        judged_last_any_reg <= 1'b0;
    end
    // Nothing from before this config may be judged under it. The first round
    // judged is E itself, in round E+D: D priming rounds.
    if (ev_join) begin
        judged_valid_reg    <= 1'b0;
        eval_from_round_reg <= round_id_reg + {62'd0, i_cfg_pipe_depth};
        judged_witness_reg  <= 8'd0;
    end
    // Once judged the round is spent; the next boundary overwrites it.
    if (ev_leave || ev_judge || protocol_stop)
        judged_valid_reg <= 1'b0;
    if (rst) begin
        judged_valid_reg    <= 1'b0;
        eval_from_round_reg <= 64'd0;
        judged_witness_reg  <= 8'd0;
    end
end

// ------------------------------------------------------------ the config
// The run and the sound set are installed at a join and cleared by a reboot.
// The sound set derived at a commit is in force from that cycle: a peer that
// just left it has the rest of its fragments for the round in progress refused
// by synsus_rx_engine (RX_SOUND_DROP), which is right - it is out.
always @(posedge clk) begin
    if (ev_join) begin
        current_run_id_reg       <= i_cfg_run_id;
        installed_membership_reg <= i_cfg_membership[7:0] & MEMBER_MASK;
        current_sound_set_reg    <= i_cfg_membership[7:0] & MEMBER_MASK;
    end
    if (ev_commit)
        current_sound_set_reg    <= eval_sound_set;
    if (i_reboot || rst) begin
        current_run_id_reg       <= 32'd0;
        current_sound_set_reg    <= 8'd0;
        installed_membership_reg <= 8'd0;
    end
end

// --------------------------------------------------------- the watchdog
// Rounds without a kick while running; wd_fired_reg says the last leave was
// the watchdog's. config_excludes_self_reg says the last activation named a
// membership without us. Both last until the next join or a reboot.
always @(posedge clk) begin
    if (i_watchdog_kick || ev_join)
        wd_count_reg <= 24'd0;
    else if (at_boundary && state_running && !wd_expired)
        wd_count_reg <= wd_count_reg + 24'd1;

    if (ev_leave && i_enable)  wd_fired_reg <= 1'b1;
    if (ev_exclude)            config_excludes_self_reg <= 1'b1;
    if (ev_join || i_reboot || rst) begin
        wd_fired_reg             <= 1'b0;
        config_excludes_self_reg <= 1'b0;
    end
    if (rst) wd_count_reg <= 24'd0;
end

// ------------------------------------------------------------ the commit
always @(posedge clk) begin
    o_commit_valid <= ev_commit && !protocol_stop;
    if (ev_commit) begin
        commit_count_reg      <= commit_count_reg + 64'd1;
        o_commit_round_id     <= judged_round_id;
        o_commit_set          <= eval_sound_set;
        o_commit_used_set     <= current_sound_set_reg;
        o_commit_last_ctrl_ts <= judged_last_any_reg ? {2'b10, judged_last_ns_reg} : 32'd0;
    end
    if (rst) begin
        o_commit_valid    <= 1'b0;
        o_commit_round_id <= 64'd0;
        o_commit_set      <= 8'd0;
        o_commit_used_set <= 8'd0;
        commit_count_reg  <= 64'd0;
    end
end

// ------------------------------------------------------- the event stream
// One record per event. A time fault's comes the cycle after it, from the
// halt record just frozen (SECTION 4): that cycle may already carry a commit.
// Fields an event does not name are 0, except that every event names the run
// and the sound set in force.
wire ev_any = ev_leave || ev_join || ev_exclude || ev_halt || tf_event_pending_reg;

always @(posedge clk) begin
    o_event_valid <= ev_any && !rst;
    if (ev_any) begin
        o_event_round_id <= round_id_reg;
        o_event_run_id   <= current_run_id_reg;
        o_event_set      <= current_sound_set_reg;
        o_event_witness  <= 8'd0;
        o_event_used_set <= current_sound_set_reg;
        o_event_row      <= 64'd0;
        if (tf_event_pending_reg) begin
            o_event_kind     <= EV_HALT;
            o_event_reason   <= {4'd0, HALT_TIME_FAULT};
            o_event_round_id <= halt_round_id_reg;
            o_event_set      <= halt_sound_set_reg;
            o_event_used_set <= halt_previous_sound_set_reg;
            o_event_row      <= halt_self_ack_reg;
        end else if (ev_halt) begin
            o_event_kind     <= EV_HALT;
            o_event_reason   <= {4'd0, HALT_NO_AGREED_ROW};
            o_event_round_id <= judged_round_id;
            o_event_set      <= eval_sound_set;
            o_event_witness  <= judged_witness_reg;
            o_event_row      <= i_self_ack;
        end else if (ev_leave) begin
            o_event_kind     <= EV_LEAVE;           // round: the first it is silent in
            o_event_reason   <= i_enable ? LEAVE_WATCHDOG : LEAVE_STOP;
        end else if (ev_join) begin
            o_event_kind     <= EV_JOIN;            // round: E, the first of the new run
            o_event_reason   <= 8'd0;
            o_event_run_id   <= i_cfg_run_id;
            o_event_set      <= i_cfg_membership[7:0] & MEMBER_MASK;
            o_event_used_set <= i_cfg_membership[7:0] & MEMBER_MASK;
        end else begin
            o_event_kind     <= EV_LEAVE;
            o_event_reason   <= LEAVE_EXCLUDED;
            o_event_set      <= i_cfg_membership[7:0] & MEMBER_MASK;
        end
    end
end

assign o_rx_run_id     = current_run_id_reg;
assign o_rx_sound_set  = current_sound_set_reg;
assign protocol_active = (state_reg == S_RUN);
assign o_tx_round_id   = round_id_reg;
assign o_tx_run_id     = current_run_id_reg;
assign state_running   = (state_reg == S_RUN);
assign o_running       = state_running;
assign o_halt          = (state_reg == S_HALT);

// ================================================================
//  SECTION 4:           The Halt Record
// ================================================================
// Captured at the moment of the halt - by the time software gets round to
// reading it, the pipeline that produced it has already shifted away. It is
// published read-only (synsus_csr, HALT_* at 0x140); the reason is cleared by a
// reboot, the rest by the next halt.
//
// The record carries the witness mask (HALT_WITNESS): which peers agreed with
// us in the round that failed, ourselves included, and our own vector for that
// round with the sound set it was compared under (HALT_SELF_ACK, HALT_SOUND_SET
// [15:8]): the row the control plane's recovery rule reads from every halted
// node. It does not say what the others disagreed about - their vectors never
// reach this module.
//
// A time fault halts in the middle of the open round: its record names that
// round, no witnesses, and the sound set in force as both sets. Should it land
// on a judgement's cycle, it is the one recorded.
always @(posedge clk) begin
    if (ev_halt) begin
        halt_reason_reg             <= HALT_NO_AGREED_ROW;
        halt_round_id_reg           <= judged_round_id;
        halt_witness_reg            <= judged_witness_reg;
        halt_sound_set_reg          <= eval_sound_set;
    end
    if (ev_tfault) begin
        halt_reason_reg             <= HALT_TIME_FAULT;
        halt_round_id_reg           <= round_id_reg;
        halt_witness_reg            <= 8'd0;
        halt_sound_set_reg          <= current_sound_set_reg;
    end
    if (ev_halt || ev_tfault) begin
        halt_count_reg              <= halt_count_reg + 32'd1;
        halt_membership_reg         <= installed_membership_reg;
        halt_previous_sound_set_reg <= current_sound_set_reg;
        halt_self_ack_reg           <= i_self_ack;
    end
    tf_event_pending_reg <= ev_tfault;

    if (i_reboot) halt_reason_reg <= HALT_NONE;
    if (rst) begin
        halt_reason_reg             <= HALT_NONE;
        halt_round_id_reg           <= 64'd0;
        halt_witness_reg            <= 8'd0;
        halt_membership_reg         <= 8'd0;
        halt_sound_set_reg          <= 8'd0;
        halt_previous_sound_set_reg <= 8'd0;
        halt_self_ack_reg           <= 64'd0;
        halt_count_reg              <= 32'd0;
        tf_event_pending_reg        <= 1'b0;
    end
end

endmodule

`resetall
