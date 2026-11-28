# nicmeas's host tools (../DESIGN.md sections 6 and 11): nicmeas (BAR 2 through sysfs, libc only) and nmhost
# (the measured flow through the kernel's UDP stack, SO_TIMESTAMPING; pthreads).
# The binary goes to the repository's build/nicmeas/bin.
B      := $(abspath ../../build/nicmeas/bin)
CC     ?= cc
CFLAGS := -O2 -g -Wall -Wextra

.PHONY: all clean
all: $(B)/nicmeas $(B)/nmhost

$(B):
	mkdir -p $@

$(B)/nicmeas: nicmeas.c nm_regs.h | $(B)
	$(CC) $(CFLAGS) -o $@ nicmeas.c

$(B)/nmhost: nmhost.c nm_regs.h | $(B)
	$(CC) $(CFLAGS) -pthread -o $@ nmhost.c

clean:
	rm -f $(B)/nicmeas $(B)/nmhost
