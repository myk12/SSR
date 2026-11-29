# SPDX-License-Identifier: BSD-2-Clause-Views
# mqnic_app_wvr.ko, built per kernel release into bench/build/waverunner/kernel/<release>/ (the tree is
# shared over NFS by hosts with different kernels, as Synsus's kernel/ is), against
# the patched mqnic that Synsus's kernel build keeps for the same release:
#   make -C ../../../../kernel mqnic      (once per host kernel)
#   make
ifneq ($(KERNELRELEASE),)

ccflags-y += -I$(MQNIC_DIR) -I$(src)
KBUILD_EXTRA_SYMBOLS := $(MQNIC_DIR)/Module.symvers
obj-m += mqnic_app_wvr.o
mqnic_app_wvr-y := wvr_main.o

else

KDIR ?= /lib/modules/$(shell uname -r)/build
KREL := $(shell uname -r)
BUILD_DIR := $(abspath ../../../build/waverunner/kernel/$(KREL))
MQNIC_DIR ?= $(abspath ../../../../build/kernel/$(KREL)/mqnic)

.PHONY: all clean

all:
	@test -f $(MQNIC_DIR)/Module.symvers || { echo "no mqnic build in $(MQNIC_DIR): make -C ../../../../kernel mqnic"; exit 1; }
	mkdir -p $(BUILD_DIR)
	for f in wvr_main.c wvr_regs.h wvr_uapi.h; do ln -sf $(abspath $$f) $(BUILD_DIR)/$$f; done
	printf 'obj-m += mqnic_app_wvr.o\nmqnic_app_wvr-y := wvr_main.o\nccflags-y += -I$(MQNIC_DIR) -I$$(src)\nKBUILD_EXTRA_SYMBOLS := $(MQNIC_DIR)/Module.symvers\n' > $(BUILD_DIR)/Kbuild
	$(MAKE) -C $(KDIR) M=$(BUILD_DIR) modules

clean:
	rm -rf $(BUILD_DIR)

endif
