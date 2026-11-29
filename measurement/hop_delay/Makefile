# hop_delay: the sender and receiver of the hop-delay measurement (README.md).
# Products in the repository's build/hop_delay/.
CC     := gcc
CFLAGS := -D_GNU_SOURCE -O2 -g -Wall -Wextra -pthread
B      := $(abspath ../../build/hop_delay)
HDRS   := hopvar_hdr.h hopvar_hdr_user.h flow_hdr.h flow_hdr_user.h

all: $(B)/hopvar_sender $(B)/hopvar_receiver

$(B)/%: %.c $(HDRS)
	@mkdir -p $(B)
	$(CC) $(CFLAGS) $< -o $@

clean:
	rm -rf $(B)

.PHONY: all clean
