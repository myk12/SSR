# bench/Makefile - the benchmark programs: ssr-bench and the FPGA baselines' scar-bench
# and wvr-bench, into bin/ (object files into build/). Every product of bench/ lives in
# its first-level bin/ and build/; baselines/ holds code and documents only.
#
# A benchmark is an application: it needs only its device library (../control/ssr_dev.c,
# baselines/X/X_dev.c) and the driver's ABI headers, no gRPC. SW-SSR's programs are
# built by baselines/swssr/Makefile, into the same bin/.

CONTROL := ../control
KERNEL  := ../kernel
SCAR    := baselines/scarHW
WVR     := baselines/waverunner
# Host-local, like control/: the tree is shared over NFS.
B       ?= bin
O       ?= build/obj

CFLAGS := -O2 -g -Wall -Wextra
UAPI   := $(CONTROL)/ssr_dev.h $(CONTROL)/ssr_clock.h $(KERNEL)/ssr_uapi.h $(KERNEL)/ssr_regs.h

all: $(B)/ssr-bench $(B)/scar-bench $(B)/wvr-bench

$(B) $(O):
	mkdir -p $@

$(O)/ssr_bench.o: ssr_bench.c $(UAPI) | $(O)
	$(CC) $(CFLAGS) -I$(CONTROL) -I$(KERNEL) -c -o $@ $<

$(O)/ssr_dev.o: $(CONTROL)/ssr_dev.c $(UAPI) | $(O)
	$(CC) $(CFLAGS) -I$(CONTROL) -I$(KERNEL) -c -o $@ $<

$(O)/ssr_clock.o: $(CONTROL)/ssr_clock.c $(CONTROL)/ssr_clock.h | $(O)
	$(CC) $(CFLAGS) -I$(CONTROL) -c -o $@ $<

$(B)/ssr-bench: $(O)/ssr_bench.o $(O)/ssr_dev.o $(O)/ssr_clock.o | $(B)
	$(CC) -o $@ $^ -lpthread -lm

$(B)/scar-bench: scar_bench.c $(SCAR)/scar_dev.c $(SCAR)/scar_dev.h $(SCAR)/kernel/scar_regs.h $(SCAR)/kernel/scar_uapi.h | $(B)
	$(CC) $(CFLAGS) -I$(SCAR) -I$(SCAR)/kernel -o $@ scar_bench.c $(SCAR)/scar_dev.c -lpthread -lm -lnuma

$(B)/wvr-bench: wvr_bench.c $(WVR)/wvr_dev.c $(WVR)/wvr_dev.h $(WVR)/kernel/wvr_regs.h $(WVR)/kernel/wvr_uapi.h | $(B)
	$(CC) $(CFLAGS) -I$(WVR) -I$(WVR)/kernel -o $@ wvr_bench.c $(WVR)/wvr_dev.c -lpthread -lm -lnuma

clean:
	rm -rf $(B) build/obj

.PHONY: all clean
