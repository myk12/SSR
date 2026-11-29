# nicmeas's host tools (../METHOD.md): nicmeas (BAR 2 through sysfs, libc only) and nmhost
# (the measured flow through the kernel's UDP stack, SO_TIMESTAMPING; pthreads).
# The binaries go to the repository's build/nicmeas/bin.
B      := $(abspath ../../../build/nicmeas/bin)
CC     ?= cc
CFLAGS := -O2 -g -Wall -Wextra

.PHONY: all clean
all: $(B)/nicmeas $(B)/nmhost $(B)/memhog

$(B):
	mkdir -p $@

$(B)/nicmeas: nicmeas.c nm_regs.h | $(B)
	$(CC) $(CFLAGS) -o $@ nicmeas.c

$(B)/nmhost: nmhost.c nm_regs.h | $(B)
	$(CC) $(CFLAGS) -pthread -o $@ nmhost.c

# the busy host's memory-copying load (run_x.sh MEMHOG_TX / MEMHOG_RX)
$(B)/memhog: memhog.c | $(B)
	$(CC) $(CFLAGS) -pthread -o $@ memhog.c

clean:
	rm -f $(B)/nicmeas $(B)/nmhost $(B)/memhog
