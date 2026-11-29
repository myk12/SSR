# ==============================================================================
# Synsus dataplane - simulation benches (Icarus Verilog)
# ==============================================================================
#
# NAMING
#   Every Synsus RTL file and module is synsus_<name>, one module per file, file name
#   = module name (Corundum has its own tx_engine, rx_engine, ...; the prefix is
#   what keeps the two apart in one file list). A bench is tb_synsus_<unit>, and
#   its make target is its own name:
#
#       make tb_synsus_tx_engine          one bench
#       make regress                   everything, ~3 min

CORUNDUM_DIR = ../../corundum
RTL_DIR      = ../../rtl
TB_DIR       = .
# products out of the source tree, in build/ at the top of the repository
BUILD_DIR    = $(abspath ../../../build/fpga/tb_synsus_dataplane)

PSDPRAM      = $(CORUNDUM_DIR)/fpga/lib/pcie/rtl/dma_psdpram.v

# -g2012: SystemVerilog constructs the benches use; -I: synsus_packet.vh, synsus_verdict.vh
IV_FLAGS = -g2012 -Wall -I $(RTL_DIR)
# the benches write their waveforms into BUILD_DIR (their $dumpfile takes SYNSUS_TB_BUILD), not next to the sources
IV_FLAGS += -DSYNSUS_TB_BUILD='"$(BUILD_DIR)"'

# ==============================================================================
# Unit benches: one module (or one pair) each, driven by hand. Each has
# <bench>_SRC, the RTL it compiles against; the rule is shared.
# ==============================================================================

# synsus_core: the PTP round generator (section 2), through its registers in synsus_csr.
tb_synsus_core_timing_SRC = $(RTL_DIR)/synsus_core.v $(RTL_DIR)/synsus_csr.v

# synsus_dma_tag_pool: outstanding-descriptor tracking with a per-unit fence. A
# fence that is subtly wrong produces a bug that only appears under load and
# looks like a peer problem, so it is tested on its own.
tb_synsus_dma_tag_pool_SRC = $(RTL_DIR)/synsus_dma_tag_pool.v

# synsus_fragment_stage: the landing ring for peer payload on its way to host
# memory. Driven by hand because the cases it exists to survive - the ring
# filling because PCIe fell behind the wire, a frame declared bad after its
# beats are written - cannot be produced on demand by a three-node loop.
tb_synsus_fragment_stage_SRC = $(RTL_DIR)/synsus_fragment_stage.v $(PSDPRAM)

# synsus_fragment_dma_writer: the stage's head becomes a DMA write descriptor, and
# the completion becomes the slot release. A small tag pool makes starvation,
# out-of-order completion and a DMA error all reachable.
tb_synsus_fragment_dma_writer_SRC = $(RTL_DIR)/synsus_fragment_dma_writer.v $(RTL_DIR)/synsus_dma_tag_pool.v

# synsus_presence_tracker: which nodes delivered every fragment they announced.
# The row synsus_core broadcasts comes out of here, so a count that is off by one
# is a protocol bug; announcements, fragments, evictions and DMA errors are
# driven by hand, including in the same cycle.
tb_synsus_presence_tracker_SRC = $(RTL_DIR)/synsus_presence_tracker.v

# synsus_verdict_dma_writer: the 64-byte record that tells the host a round is
# decided, written only after every page of that round has landed. The fence,
# the ring wrap and the queue overflow are all driven by hand.
tb_synsus_verdict_dma_writer_SRC = $(RTL_DIR)/synsus_verdict_dma_writer.v

# synsus_tx_engine's per-round frame sequence: the one start pulse, control frame
# first, then paced fragments, nothing when there is nothing to propose. The
# timing against the real core is tb_synsus_dataplane's.
tb_synsus_tx_engine_SRC = $(RTL_DIR)/synsus_tx_engine.v

# synsus_rx_engine's header ladder, driven directly off the bus so it can be given
# frames a real transmitter would never send. Against real peers: group E of
# tb_synsus_dataplane.
tb_synsus_rx_engine_SRC = $(RTL_DIR)/synsus_rx_engine.v

# synsus_rx_demux: the receive counterpart of synsus_tx_mux.
AXIS_FIFO    = $(CORUNDUM_DIR)/fpga/lib/axis/rtl/axis_fifo.v
tb_synsus_rx_demux_SRC = $(RTL_DIR)/synsus_rx_demux.v $(AXIS_FIFO)

# The proposal path: synsus_proposal_dma_reader + synsus_proposal_buffer against a
# host ring and a read engine that completes out of order.
tb_synsus_proposal_ring_SRC = $(RTL_DIR)/synsus_proposal_dma_reader.v $(RTL_DIR)/synsus_csr.v $(RTL_DIR)/synsus_proposal_buffer.v $(PSDPRAM)

# synsus_own_log: which proposal-ring entries each round sent (local delivery,
# docs/local_delivery.md): own_first per round and the event's counts, every
# event kind and pipeline depth, against sums the bench computes.
tb_synsus_own_log_SRC = $(RTL_DIR)/synsus_own_log.v

UNIT_BENCHES = tb_synsus_own_log tb_synsus_core_timing tb_synsus_dma_tag_pool tb_synsus_fragment_stage \
               tb_synsus_fragment_dma_writer tb_synsus_presence_tracker \
               tb_synsus_verdict_dma_writer tb_synsus_tx_engine tb_synsus_rx_engine \
               tb_synsus_rx_demux tb_synsus_proposal_ring

# synsus_core's consensus pipeline and FSM (section 3), at 3 and 5 nodes: several
# protocol properties are vacuous at 3 (a 3-member quorum is 2 and cannot
# shrink below 2).
tb_synsus_core_protocol_SRC   = $(RTL_DIR)/synsus_core.v $(RTL_DIR)/synsus_csr.v
CORE_PROTOCOL_NODE_COUNTS = 3 5

# ==============================================================================
# The wrapper: synsus_dataplane with every module it instantiates. This is also
# the file list `make elab` compiles, so it is the one place that says what
# synsus_dataplane is made of.
# ==============================================================================
SYNSUS_DATAPLANE_SRC = $(RTL_DIR)/synsus_dataplane.v \
                    $(RTL_DIR)/synsus_csr.v \
                    $(RTL_DIR)/synsus_core.v \
                    $(RTL_DIR)/synsus_tx_engine.v \
                    $(RTL_DIR)/synsus_rx_engine.v \
                    $(RTL_DIR)/synsus_tx_mux.v \
                    $(RTL_DIR)/synsus_rx_demux.v $(CORUNDUM_DIR)/fpga/lib/axis/rtl/axis_fifo.v \
                    $(RTL_DIR)/synsus_proposal_dma_reader.v \
                    $(RTL_DIR)/synsus_proposal_buffer.v \
                    $(RTL_DIR)/synsus_own_log.v \
                    $(RTL_DIR)/synsus_fragment_stage.v \
                    $(RTL_DIR)/synsus_fragment_dma_writer.v \
                    $(RTL_DIR)/synsus_dma_tag_pool.v \
                    $(RTL_DIR)/synsus_presence_tracker.v \
                    $(RTL_DIR)/synsus_probe.v \
                    $(RTL_DIR)/synsus_verdict_dma_writer.v \
                    $(PSDPRAM)
SYNSUS_DATAPLANE_TB  = $(TB_DIR)/tb_synsus_dataplane.v

# mqnic_app_block as the AU200 build compiles it: the wrapper above plus
# Corundum's AXI-Lite register interface. `make elab` elaborates it on its own
# defaults, which are the AU200's.
APP_BLOCK_SRC = $(RTL_DIR)/mqnic_app_block_synsus_dataplane.v $(SYNSUS_DATAPLANE_SRC) \
                $(CORUNDUM_DIR)/fpga/lib/axi/rtl/axil_reg_if.v \
                $(CORUNDUM_DIR)/fpga/lib/axi/rtl/axil_reg_if_rd.v \
                $(CORUNDUM_DIR)/fpga/lib/axi/rtl/axil_reg_if_wr.v

# ==============================================================================
# Targets
# ==============================================================================

.PHONY: all regress clean elab $(UNIT_BENCHES) tb_synsus_core_protocol \
        tb_synsus_dataplane tb_synsus_dataplane_wave tb_synsus_dataplane_fst

all: regress

# WAVEFORMS FROM tb_synsus_dataplane. Running the bench on its own writes
# build/fpga/tb_synsus_dataplane/tb_synsus_dataplane.vcd; the regression does not (a full dump is large).
#
#   make tb_synsus_dataplane                        full hierarchy, whole run
#   make tb_synsus_dataplane SYNSUS_WAVE=+dump_edge    DUT boundary only
#   make tb_synsus_dataplane SYNSUS_WAVE=              no waveform at all
#   make tb_synsus_dataplane_wave FROM=176 FOR=14   one test, see below
#   make tb_synsus_dataplane_fst                    whole run as FST, for Surfer
SYNSUS_WAVE ?= +dump

regress: SYNSUS_WAVE :=
regress: elab tb_synsus_core_timing tb_synsus_core_protocol tb_synsus_dma_tag_pool \
         tb_synsus_fragment_stage tb_synsus_fragment_dma_writer tb_synsus_presence_tracker \
         tb_synsus_verdict_dma_writer tb_synsus_tx_engine tb_synsus_rx_demux tb_synsus_rx_engine \
         tb_synsus_proposal_ring tb_synsus_own_log tb_synsus_dataplane tb_synsus_dataplane_node1
	@echo "=================================================="
	@echo "🟢 regression suite complete"
	@echo "=================================================="

# Elaborate synsus_dataplane with every module it instantiates, and run its
# parameter checks. No stimulus: this catches a port that has no driver, a
# parameter that no longer fits, or a module missing from the list, all of
# which the unit benches cannot see because they never build the wrapper.
# Then the same for mqnic_app_block, on its (AU200) defaults.
elab: | $(BUILD_DIR)
	@echo "------------------------------------------------"
	@echo "Elaborating synsus_dataplane and mqnic_app_block..."
	@echo "------------------------------------------------"
	@printf '`timescale 1ns/1ps\nmodule elab_top; initial begin #1; $$display("  synsus_dataplane: ELABORATED OK"); $$finish; end endmodule\n' > $(BUILD_DIR)/elab_top.v
	iverilog $(IV_FLAGS) -s synsus_dataplane -s elab_top -o $(BUILD_DIR)/elab.out $(SYNSUS_DATAPLANE_SRC) $(BUILD_DIR)/elab_top.v
	@$(VVP) $(BUILD_DIR)/elab.out
	@printf '`timescale 1ns/1ps\nmodule elab_app_top; initial begin #1; $$display("  mqnic_app_block (AU200 defaults): ELABORATED OK"); $$finish; end endmodule\n' > $(BUILD_DIR)/elab_app_top.v
	iverilog $(IV_FLAGS) -s mqnic_app_block -s elab_app_top -o $(BUILD_DIR)/elab_app.out $(APP_BLOCK_SRC) $(BUILD_DIR)/elab_app_top.v
	@$(VVP) $(BUILD_DIR)/elab_app.out

# One rule for every unit bench: compile <bench>.v against <bench>_SRC, run it.
$(UNIT_BENCHES): %: | $(BUILD_DIR)
	@echo "------------------------------------------------"
	@echo "Running $@ ..."
	@echo "------------------------------------------------"
	iverilog $(IV_FLAGS) -o $(BUILD_DIR)/$@.out $($@_SRC) $(TB_DIR)/$@.v
	@$(VVP) $(BUILD_DIR)/$@.out

tb_synsus_core_protocol: | $(BUILD_DIR)
	@for n in $(CORE_PROTOCOL_NODE_COUNTS); do \
		echo "------------------------------------------------"; \
		echo "Running $@, NODE_COUNT=$$n"; \
		echo "------------------------------------------------"; \
		iverilog $(IV_FLAGS) -DSYNSUS_TB_NODE_COUNT=$$n -o $(BUILD_DIR)/$@_$$n.out \
			$($@_SRC) $(TB_DIR)/$@.v || exit 1; \
		$(VVP) $(BUILD_DIR)/$@_$$n.out || exit 1; \
	done

tb_synsus_dataplane: | $(BUILD_DIR)
	@echo "------------------------------------------------"
	@echo "Running tb_synsus_dataplane (the wrapper, ~1.5 min) ..."
	@echo "------------------------------------------------"
	iverilog $(IV_FLAGS) -o $(BUILD_DIR)/$@.out $(SYNSUS_DATAPLANE_TB) $(SYNSUS_DATAPLANE_SRC)
	@$(VVP) $(BUILD_DIR)/$@.out $(SYNSUS_WAVE)

# The same bench with the RTL playing node 1 (or 2) instead of node 0. The
# host address has a node term, the record a self_index, our own region is the
# one never written and synsus_rx_engine refuses our own id: a node-0 build cannot
# tell any of those apart from a constant. node1 is in the regression. The soak
# (I1) runs short in the rotated builds - SOAK_ROUNDS=280 to run it whole.
# The rotated builds also put Synsus on the second interface (SYNSUS_IF=1), so the
# regression runs both lane placements.
SOAK_ROUNDS ?= 12
SYNSUS_IF      ?= 1
tb_synsus_dataplane_node%: | $(BUILD_DIR)
	@echo "------------------------------------------------"
	@echo "Running tb_synsus_dataplane as node $*, Synsus on interface $(SYNSUS_IF) ..."
	@echo "------------------------------------------------"
	iverilog $(IV_FLAGS) -DSYNSUS_TB_NODE_ID=$* -DSYNSUS_TB_IF=$(SYNSUS_IF) -DSYNSUS_TB_SOAK_ROUNDS=$(SOAK_ROUNDS) -o $(BUILD_DIR)/tb_synsus_dataplane_node$*.out $(SYNSUS_DATAPLANE_TB) $(SYNSUS_DATAPLANE_SRC)
	@$(VVP) $(BUILD_DIR)/tb_synsus_dataplane_node$*.out $(SYNSUS_WAVE)

# A VCD of part of the run. DUMP picks what to record (dump = everything,
# dump_edge = the DUT boundary) and FROM/FOR (microseconds) pick when; each
# test prints its start time in its banner, in picoseconds.
DUMP ?= dump_edge
FROM ?=
FOR  ?=
tb_synsus_dataplane_wave: | $(BUILD_DIR)
	iverilog $(IV_FLAGS) -o $(BUILD_DIR)/tb_synsus_dataplane.out $(SYNSUS_DATAPLANE_TB) $(SYNSUS_DATAPLANE_SRC)
	vvp $(BUILD_DIR)/tb_synsus_dataplane.out +$(DUMP) \
	    $(if $(FROM),+dump_after=$(FROM),) $(if $(FOR),+dump_for=$(FOR),)
	@ls -lh $(BUILD_DIR)/tb_synsus_dataplane.vcd

# The whole run, every signal, as one FST file for Surfer or GTKWave.
#   make tb_synsus_dataplane_fst [NODE_ID=1]  ->  build/fpga/tb_synsus_dataplane/tb_synsus_dataplane.fst
NODE_ID ?= 0
tb_synsus_dataplane_fst: | $(BUILD_DIR)
	iverilog $(IV_FLAGS) -DSYNSUS_TB_NODE_ID=$(NODE_ID) -o $(BUILD_DIR)/tb_synsus_dataplane_fst.out $(SYNSUS_DATAPLANE_TB) $(SYNSUS_DATAPLANE_SRC)
	vvp $(BUILD_DIR)/tb_synsus_dataplane_fst.out -fst +dump +fst
	@ls -lh $(BUILD_DIR)/tb_synsus_dataplane.fst

# Every bench runs through VVP: it fails unless the bench printed its pass line
# (PASS, ALL TESTS PASSED, RESULT: PASS, or ELABORATED OK for the elaboration) and
# no FAIL / ERROR. A bench that does not run at all (a dump file it cannot open, a
# vvp error) prints no pass line, and the exit code of vvp alone says nothing about
# the checks: before this, such a bench went through the regression green.
VVP = sh -c 'echo "vvp $$*"; log=$$(mktemp); vvp "$$@" 2>&1 | tee "$$log"; r=0; \
	grep -qE "PASS|ELABORATED OK" "$$log" || { echo "REGRESS: $$1 printed no pass line"; r=1; }; \
	grep -qE "FAIL|ERROR" "$$log" && { echo "REGRESS: $$1 reported a failure"; r=1; }; \
	rm -f "$$log"; exit $$r' vvp

$(BUILD_DIR):
	@mkdir -p $(BUILD_DIR)

clean:
	rm -rf $(BUILD_DIR)
