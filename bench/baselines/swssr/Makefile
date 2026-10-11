# swssr/Makefile - sw-ssr and selfint into bench/bin (B), object files into
# bench/build/swssr (O): every product of bench/ lives in its first-level bin/ and build/.
#
# Needs libibverbs (rdma-core / MLNX OFED: -14, -13, the GPU servers have it)
# and the clock of ../../../control/ssr_clock.c. No gRPC, no driver ABI.

CONTROL := ../../../control
B       ?= ../../bin
O       ?= ../../build/swssr

CFLAGS := -O2 -g -Wall -Wextra -I$(CONTROL)

all: $(B)/sw-ssr $(B)/selfint

$(B) $(O):
	mkdir -p $@

$(O)/swssr.o: swssr.c $(CONTROL)/ssr_clock.h | $(O)
	$(CC) $(CFLAGS) -c -o $@ $<

$(O)/ssr_clock.o: $(CONTROL)/ssr_clock.c $(CONTROL)/ssr_clock.h | $(O)
	$(CC) $(CFLAGS) -c -o $@ $<

$(B)/sw-ssr: $(O)/swssr.o $(O)/ssr_clock.o | $(B)
	$(CC) -o $@ $^ -libverbs -lpthread -lm

$(O)/selfint.o: selfint.c $(CONTROL)/ssr_clock.h | $(O)
	$(CC) $(CFLAGS) -c -o $@ $<

$(B)/selfint: $(O)/selfint.o $(O)/ssr_clock.o | $(B)
	$(CC) -o $@ $^ -libverbs -lmlx5 -lpthread -lm

clean:
	rm -f $(B)/sw-ssr $(B)/selfint; rm -rf $(O)

.PHONY: all clean
