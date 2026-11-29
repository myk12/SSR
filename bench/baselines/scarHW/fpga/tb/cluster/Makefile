# Three scarHW replicas, host DMA and the switch in Python (test_scar_cluster.py).
TOPLEVEL_LANG = verilog
SIM ?= icarus
# N=5: five replicas (scar_cluster5.v, test_scar_cluster5.py)
N ?= 3
ifeq ($(N),5)
TOPLEVEL = scar_cluster5
MODULE = test_scar_cluster5
else
TOPLEVEL = scar_cluster
MODULE = test_scar_cluster
endif

RTL := $(abspath ../../rtl)
SYNSUS_RTL := $(abspath ../../../../../../fpga/rtl)
CORUNDUM := $(abspath ../../../../../../fpga/corundum/fpga)

VERILOG_SOURCES = $(abspath $(TOPLEVEL).v) \
	$(RTL)/scar_dataplane.v $(RTL)/scar_csr.v $(RTL)/scar_engine.v $(RTL)/scar_tx.v $(RTL)/scar_s2mm.v $(RTL)/scar_pipe.v \
	$(RTL)/scar_proposal_dma_reader.v $(RTL)/scar_req_buffer.v $(RTL)/scar_rx_demux.v \
	$(RTL)/synsus_tx_mux.v \
	$(CORUNDUM)/lib/pcie/rtl/dma_psdpram.v \
	$(CORUNDUM)/lib/axis/rtl/axis_fifo.v
COMPILE_ARGS += -I$(RTL)

# products in bench/build/scarHW/ (sim_build, results.xml), no bytecode next to the test
SIM_BUILD ?= $(abspath ../../../../../build/scarHW/sim_build$(if $(filter 5,$(N)),5))
export COCOTB_RESULTS_FILE ?= $(SIM_BUILD)/results.xml
export PYTHONDONTWRITEBYTECODE := 1

include $(shell cocotb-config --makefiles)/Makefile.sim
