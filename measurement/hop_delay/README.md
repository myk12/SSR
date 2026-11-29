# hop_delay

The switch's delay across hops without congestion (the paper's Fig. 5). A sender on one server
sends UDP frames that carry a hop header (`hopvar_hdr.h`); the switch program
(`../switch/hybrid_arch.p4`) writes its ingress MAC timestamp into the next of the header's ten
slots every time the frame enters the switch (ts0 at the first ingress), and the switch's
forwarding sends the frame through a chosen number of hops (leaf and spine switches emulated on
one Tofino 2, linked by cables between its ports) before it reaches the receiver. All stamps come
from the switch's one clock, so no clock offset enters.

Delay at hop k = ts_k - ts0; its deviation is that delay minus the median of all frames' delay at
hop k. The paper's Fig. 5 and Table 1 cover paths of up to six hops; the program has slots for
eight traversals (ts0..ts7).

| File | What |
|---|---|
| `hopvar_sender.c` | sends `--count` frames of `--payload-len` B every `--interval-us` (`--mode packet`), or flows (`--mode flow`) |
| `hopvar_receiver.c` | receives them (UDP port 1999, the port the switch parses as the hop header) and writes one CSV row a frame: its id and every valid stamp |
| `hopvar_hdr.h`, `hopvar_hdr_user.h` | the hop header and its packing |
| `flow_hdr.h`, `flow_hdr_user.h` | the flow header of `--mode flow` |

```
make -C measurement/hop_delay                    # build/hop_delay/{hopvar_sender,hopvar_receiver}
build/hop_delay/hopvar_receiver --mode packet --bind-ip 0.0.0.0 --listen-port 1999 --csv hop.csv --packet-count 1000000
build/hop_delay/hopvar_sender --mode packet --dst-ip RECEIVER --dst-port 1999 --payload-len 1024 --count 1000000 --interval-us 1
```
