# swsynsus/Makefile - sw-synsus and selfint into bench/bin (B), object files into
# bench/build/swsynsus (O): every product of bench/ lives in its first-level bin/ and build/.
#
# Needs libibverbs (rdma-core / MLNX OFED: S4, S3, the GPU servers have it)
# and the clock of ../../../control/synsus_clock.c. No gRPC, no driver ABI.

CONTROL := ../../../control
B       ?= ../../bin
O       ?= ../../build/swsynsus

CFLAGS := -O2 -g -Wall -Wextra -I$(CONTROL)

all: $(B)/sw-synsus $(B)/selfint

$(B) $(O):
	mkdir -p $@

$(O)/swsynsus.o: swsynsus.c $(CONTROL)/synsus_clock.h | $(O)
	$(CC) $(CFLAGS) -c -o $@ $<

$(O)/synsus_clock.o: $(CONTROL)/synsus_clock.c $(CONTROL)/synsus_clock.h | $(O)
	$(CC) $(CFLAGS) -c -o $@ $<

$(B)/sw-synsus: $(O)/swsynsus.o $(O)/synsus_clock.o | $(B)
	$(CC) -o $@ $^ -libverbs -lpthread -lm

$(O)/selfint.o: selfint.c $(CONTROL)/synsus_clock.h | $(O)
	$(CC) $(CFLAGS) -c -o $@ $<

$(B)/selfint: $(O)/selfint.o $(O)/synsus_clock.o | $(B)
	$(CC) -o $@ $^ -libverbs -lmlx5 -lpthread -lm

clean:
	rm -f $(B)/sw-synsus $(B)/selfint; rm -rf $(O)

.PHONY: all clean
