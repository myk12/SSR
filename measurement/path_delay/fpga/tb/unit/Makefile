# nicmeas - Icarus benches. Products in build/nicmeas/tb (the repository's build/).
#   make            the regression: the app block elaborated + tb_nm_path + tb_nm_clean_now
RTL_DIR   = ../../rtl
CORUNDUM  = ../../../../../fpga/corundum/fpga/lib
BUILD_DIR = $(abspath ../../../../../build/nicmeas/tb)
IV_FLAGS  = -g2012 -Wall -I $(RTL_DIR)

NM_SRC  = $(RTL_DIR)/nm_gen.v $(RTL_DIR)/nm_tx_mux.v $(RTL_DIR)/nm_stamp.v $(RTL_DIR)/nm_cpl_split.v \
          $(RTL_DIR)/nm_rx_sink.v $(RTL_DIR)/nm_csr.v
APP_SRC = $(RTL_DIR)/mqnic_app_block_nicmeas.v $(NM_SRC) $(RTL_DIR)/nm_clean_now.v $(CORUNDUM)/eth/rtl/ptp_td_leaf.v \
          $(CORUNDUM)/axi/rtl/axil_reg_if.v $(CORUNDUM)/axi/rtl/axil_reg_if_rd.v $(CORUNDUM)/axi/rtl/axil_reg_if_wr.v

.PHONY: all regress elab tb_nm_path tb_nm_clean_now clean
all: regress
regress: elab tb_nm_path tb_nm_clean_now

$(BUILD_DIR):
	mkdir -p $@

elab: | $(BUILD_DIR)
	@printf '`timescale 1ns/1ps\nmodule elab_top; initial begin #1; $$display("  mqnic_app_block (nicmeas): ELABORATED OK"); $$finish; end endmodule\n' > $(BUILD_DIR)/elab_top.v
	iverilog $(IV_FLAGS) -s mqnic_app_block -s elab_top -o $(BUILD_DIR)/elab.out $(APP_SRC) $(BUILD_DIR)/elab_top.v
	vvp $(BUILD_DIR)/elab.out | grep -q "ELABORATED OK"
	@echo "  elab: OK"

# fails unless the bench prints its pass line
tb_nm_path: | $(BUILD_DIR)
	iverilog $(IV_FLAGS) -o $(BUILD_DIR)/$@.out tb_nm_path.v $(NM_SRC)
	vvp $(BUILD_DIR)/$@.out | tee $(BUILD_DIR)/$@.log | grep -v "^VCD"
	grep -q "ALL TESTS PASSED" $(BUILD_DIR)/$@.log

# the core-clock time without spread spectrum (METHOD.md): the clean clock at twice the PHC (port 0) and
# 100 ppm off it either way; Corundum's PHC and leaves as on the card
CLEAN_SRC = tb_nm_clean_now.v $(RTL_DIR)/nm_clean_now.v $(CORUNDUM)/eth/rtl/ptp_td_phc.v $(CORUNDUM)/eth/rtl/ptp_td_leaf.v
tb_nm_clean_now: | $(BUILD_DIR)
	@: > $(BUILD_DIR)/$@.log
	@for ppm in 0.0 100.0 -100.0; do \
	    iverilog -g2012 -I $(RTL_DIR) -P tb_nm_clean_now.CLEAN_PPM=$$ppm -o $(BUILD_DIR)/$@.out $(CLEAN_SRC) || exit 1; \
	    vvp $(BUILD_DIR)/$@.out | grep -v "^VCD" | tee -a $(BUILD_DIR)/$@.log; \
	done
	test $$(grep -c "ALL TESTS PASSED" $(BUILD_DIR)/$@.log) -eq 3

clean:
	rm -rf $(BUILD_DIR)
