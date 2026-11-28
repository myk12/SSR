# bench/Makefile - the benchmark programs: ssr-bench, the FPGA baselines' scar-bench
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

all: $(B)/ssr-bench $(B)/ssr-kv $(B)/scar-bench $(B)/wvr-bench $(B)/wvr-raft $(B)/xburst $(B)/ssr-noise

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

# the replicated key-value store on SSR's zero-copy path (docs/kvstore.md); kv.c is the store, the same on the baselines
$(O)/kv.o: kv.c kv.h | $(O)
	$(CC) $(CFLAGS) -c -o $@ $<

$(B)/ssr-kv: ssr_kv.c kv.h $(O)/kv.o $(O)/ssr_dev.o $(UAPI) | $(B)
	$(CC) $(CFLAGS) -I$(CONTROL) -I$(KERNEL) -o $@ ssr_kv.c $(O)/kv.o $(O)/ssr_dev.o -lpthread -lm

# ssr-noise: controlled CPU / memory interference for the noise experiment, needs nothing but libc
$(B)/ssr-noise: noise.c | $(B)
	$(CC) $(CFLAGS) -o $@ $< -lpthread -lm

$(B)/scar-bench: scar_bench.c $(SCAR)/scar_dev.c $(SCAR)/scar_dev.h $(SCAR)/kernel/scar_regs.h $(SCAR)/kernel/scar_uapi.h | $(B)
	$(CC) $(CFLAGS) -I$(SCAR) -I$(SCAR)/kernel -o $@ scar_bench.c $(SCAR)/scar_dev.c -lpthread -lm -lnuma

$(B)/wvr-bench: wvr_bench.c $(WVR)/wvr_dev.c $(WVR)/wvr_dev.h $(WVR)/kernel/wvr_regs.h $(WVR)/kernel/wvr_uapi.h $(O)/ssr_clock.o | $(B)
	$(CC) $(CFLAGS) -I$(WVR) -I$(WVR)/kernel -I$(CONTROL) -o $@ wvr_bench.c $(WVR)/wvr_dev.c $(O)/ssr_clock.o -lpthread -lm -lnuma

# Waverunner's control plane (software Raft around the hardware, the paper's section 5) with its measuring application
$(B)/wvr-raft: wvr_raft.c kv.h $(O)/kv.o $(WVR)/wvr_dev.c $(WVR)/wvr_dev.h $(WVR)/kernel/wvr_regs.h $(WVR)/kernel/wvr_uapi.h $(O)/ssr_clock.o | $(B)
	$(CC) $(CFLAGS) -I$(WVR) -I$(WVR)/kernel -I$(CONTROL) -o $@ wvr_raft.c $(WVR)/wvr_dev.c $(O)/ssr_clock.o $(O)/kv.o -lpthread -lm -lnuma

# bursty cross traffic from a ConnectX port (docs/xtraffic.md)
$(B)/xburst: xburst.c $(O)/ssr_clock.o | $(B)
	$(CC) $(CFLAGS) -I$(CONTROL) -o $@ xburst.c $(O)/ssr_clock.o -libverbs -lpthread -lm

clean:
	rm -rf $(B) build/obj

.PHONY: all clean
