# Three Waverunner replicas, host DMA and the switch in Python (test_wvr_cluster.py).
TOPLEVEL_LANG = verilog
SIM ?= icarus
TOPLEVEL = wvr_cluster
MODULE = test_wvr_cluster

RTL := $(abspath ../../rtl)
SYNSUS_RTL := $(abspath ../../../../../../fpga/rtl)
CORUNDUM := $(abspath ../../../../../../fpga/corundum/fpga)

VERILOG_SOURCES = $(abspath wvr_cluster.v) \
	$(RTL)/wvr_dataplane.v $(RTL)/wvr_csr.v $(RTL)/wvr_leader.v $(RTL)/wvr_proposal_dma_reader.v \
	$(RTL)/wvr_req_buffer.v $(RTL)/wvr_retx_ring.v $(RTL)/wvr_tx_engine.v $(RTL)/wvr_rx_engine.v \
	$(RTL)/wvr_rx_demux.v $(RTL)/wvr_mcdma.v \
	$(RTL)/synsus_tx_mux.v \
	$(CORUNDUM)/lib/pcie/rtl/dma_psdpram.v
COMPILE_ARGS += -I$(RTL)
# RETX_KB=4096: the bigger retransmission buffer's build (fpga/Makefile RETX_KB)
ifneq ($(RETX_KB),)
COMPILE_ARGS += -DWVR_RETX_KB=$(RETX_KB)
endif

# products in bench/build/waverunner/ (sim_build, results.xml), no bytecode next to the test
SIM_BUILD ?= $(abspath ../../../../../build/waverunner/sim_build)
export COCOTB_RESULTS_FILE ?= $(SIM_BUILD)/results.xml
export PYTHONDONTWRITEBYTECODE := 1

include $(shell cocotb-config --makefiles)/Makefile.sim
