# nicmeas: design

2026-11-14. The author's plan for Section 2's congestion measurement, and the app as built the same
day: RTL, Icarus and cocotb benches, host tool, run script, switch manifest (sections 5-8). Not yet
synthesised or run on the board. nicmeas is its own artifact, next to `fpga/` and `control/`, not a
baseline.

## 1. What it measures, and why a new app

Section 2 asks, for each of the synchronous model's three conditions, at which layer and under which
condition it holds, with numbers. For message delay it splits a 1 KiB packet's path into four parts:
host software, PCIe/DMA, the NIC pipelines and the switch fabric, each at idle and under congestion.
The host and PCIe/DMA parts come from the existing bulk runs (`$SYNSUS_RESULTS/e15_selfint/`, Synsus's own
stamps with and without 35 Gb/s of TCP through the NIC's second port). nicmeas measures the other two:
the NIC pipelines and the switch, at idle and with one port's egress queue held full by three senders.

The vartest MEAS data of the APSys paper cannot be reused for this: its NIC stamps came from the FPGA
simulation. nicprobe (`bench/baselines/nicprobe`) measured the idle case on the board, but it cannot
measure congestion:

- **Its taps and its sink recognise a probe by ethertype alone.** Load frames sent by other cards in
  nicprobe's format would all be taken as probes at the receiver, flooding the 1024-entry record FIFO
  with frames whose transmit stamps are on other cards' clocks.
- **It counts nothing per sender.** Under congestion the switch drops frames, and the loss of every
  flow is half of the result.

nicmeas keeps nicprobe's taps, clock leaves, completion split and record path, and changes three
things: every packet carries the measurement header, load and measured alike; the frames are UDP;
and the receiver counts every flow.

## 2. Decisions and the alternatives rejected

| Question | Choice | Why not the alternative |
|---|---|---|
| Transport | **UDP**, open loop | TCP's congestion control would set the queue, so the result would describe cubic or DCTCP rather than the switch. TCP is also host-only: TSO cuts one 64 KB segment into many packets with one header, so "a header in every packet" is impossible, and a retransmission is a second packet for one sequence number. With UDP the offered load is ours, and loss is a gap in a flow's sequence numbers. |
| Which packets carry the header | **Every packet**, load and measured | With header-less load the receiver could not tell the switch's drops from the NIC's or count each sender's loss. |
| UDP checksum | **0** (allowed for IPv4) | The taps write stamps into the payload on the way, so any checksum would be wrong at the receiver. The IPv4 header checksum is computed once by the host tool and never changes. |
| Load flows' latency | **Not measured**, loss only (the author's call) | Measuring it would need PTP across four cards, and the result would carry their ~25 ns offsets. The measured flow is sent and received by one card on one clock, so it needs no PTP. |
| Congestion pattern | **Steady overload**, no trace replay (the author's call) | The point is to show what a full queue does to a packet's delay. |
| Statistics | **Per-packet records** for the measured flow; **counters** for every flow | On-chip latency histograms would cover every packet, but the measured flow at one packet per 10 us gives ~6 M samples a minute, enough for a CCDF to 1e-6. Histograms stay an extension if a tail needs more samples. |
| Stamp width | **48-bit slots**, as hopvar's; the NIC writes the relative PTP clock's 32-bit ns, zero-extended | Keeps hopvar's slot format, so a switch stamp (48-bit ns on the Tofino) fits the same slot. Corundum's relative clock in this build is 32 bits of ns plus 16 fractional bits; differences are taken mod 2^32 (4.29 s wrap). |

## 3. Topology and switch

```
fpga4 (replica-s4) p1 --- measured flow --->|        |
fpga1 (S2) p1 ---------- load --------------->| Tofino |---> fpga4 p2  (the congested egress queue)
fpga2 (S1) p1 ---------- load --------------->|        |
fpga3 (S3) p1 ---------- load --------------->|        |
```

- The measured flow goes from fpga4's p1 to fpga4's p2, so both ends are stamped by one card's
  PHC, as in nicprobe's loop.
- fpga1/2/3 each send line-rate load from their p1 to fpga4 p2's MAC: 3 x 100 Gb/s into one 100 Gb/s
  port, plus the measured flow.
- `manifest.yaml` (here) puts fpga4:p1, fpga4:p2 and fpga1/2/3:p1 into one unicast domain
  that forwards by destination MAC. Applying a manifest replaces the whole forwarding table, and Synsus's
  data domain uses fpga1/2/3:p1, so Synsus is down during the measurement.
- **Switch program**: fabric_qos_tc with `QOS_MODE=shared,deliver,tc`, the setting of every experiment
  since 2026-10-30. In shared mode every frame goes into queue 0 of its egress port, and queue 0 is
  capped at 2 MB (11364 cells of 176 B). A 1 KiB frame takes 6 cells, so the queue holds about 1894
  frames, and at 83.84 ns per frame on the wire the longest wait should be about **159 us**. That is
  the number the congested case should show.
- **UDP destination port**: a fixed port (`NM_UDP_PORT`, 6070). It must not be 9 (apply_qos's
  XDROP_PORT) and must not be listed in a `udp=` word, so that measured and load frames share queue 0.
- **PTP**: not needed. The transparent clock stays on, as usual.

## 4. The packet

A UDP/IPv4 frame. The measurement header is hopvar's `hopvar_hdr_v1`
(`~/testbed-fabric/experiments/vartest/sources/hopvar_hdr.h`) with three changes:

- `ts_count` (2 B) becomes `flow_id`. The switch appended hopvar's stamps at `ts_count`; nicmeas's
  points each have a fixed slot instead.
- 2 B of padding, so that the slots start at byte 64, the second 512-bit beat. A tap learns that a
  frame is ours at its first beat and writes one beat later from a register, as nicprobe's `np_stamp`
  does. hopvar's slots started at byte 62 and straddled the beat boundary.
- `reserved` (4 B) is dropped, so the header ends at byte 127 and the shortest frame is 128 B.

Offsets in the frame (all fields big-endian):

| Bytes | Field | Written by |
|---|---|---|
| 0-13 | Ethernet: dst MAC, src MAC, ethertype 0x0800 | generator, from the template |
| 14-33 | IPv4 header (total length and checksum precomputed) | generator, from the template |
| 34-41 | UDP: src port, dst port `NM_UDP_PORT`, length, checksum 0 | generator, from the template |
| 42-45 | magic `0x4E4D4531` ("NME1") | generator |
| 46-47 | ver (1) | generator |
| 48-49 | hdr_len (86) | generator |
| 50-57 | seq: per flow, from 0 | generator |
| 58-59 | flags: bit 0 = measured flow (records are filed); bits 3:1 = transmitting port | generator |
| 60-61 | flow_id: 0..15, assigned by the host tool, unique among all senders | generator |
| 62-63 | pad | generator |
| 64-123 | ten 48-bit stamp slots (below) | taps |
| 124-127 | valid_bitmap: bit k = slot k written | taps (each sets its bit) |
| 128- | payload filler, up to the frame length | generator |

The default frame is 1024 B, the size of Synsus's fragments since rev106.

A frame is ours if, at its first beat, the ethertype is 0x0800, the IP protocol is 17, the UDP
destination port is `NM_UDP_PORT` and the magic matches. All four fields lie in the first beat.

### The measurement points

| Slot | Point | Clock | Notes |
|---|---|---|---|
| 0 | t_gen: generator's first beat accepted | sender core | |
| 1 | t_sync_tx: sync tap, transmit | sender core | |
| 2 | t_direct_tx: direct tap, transmit (the last point before the MAC) | sender tx MAC | |
| 3 | switch ingress MAC stamp | Tofino | **reserved**: fabric_qos_tc writes nothing |
| 4 | switch egress / dequeue time | Tofino | **reserved** |
| 5 | t_mac_rx: CMAC receive timestamp (from tuser) | receiver rx MAC | written by the sink into the record only, not into the frame |
| 6 | t_direct_rx: direct tap, receive (the first point after the MAC) | receiver rx MAC | |
| 7 | t_sync_rx: sync tap, receive | receiver core | |
| 8 | t_if_rx: if tap, where the frame leaves Corundum for the app | receiver core | record only |
| 9 | spare | | |

**The CMAC's transmit timestamp cannot be in the frame.** It exists only after the frame has left. As
in nicprobe, it arrives with the transmit completion. The completion is tagged `{01, seq[13:0]}`,
split off (`nm_cpl_split`) and kept in a table indexed by seq, and the sink adds it to the measured
flow's record. Only the measured flow needs it, because its sender and receiver are the same card.

Every stamp is the relative PTP clock as seen in its own clock domain: the core clock's copy from
`ptp_sync_ts_rel`, and one `ptp_td_leaf` per port and direction for the MAC clocks. So no stamp crosses
a clock domain, as in nicprobe.

Segments, as in nicprobe's README:
- NIC transmit: t_gen to t_mac_tx;
- switch: t_mac_tx to t_mac_rx (serialisation, RS-FEC, cables, switch pipeline and queue);
- NIC receive: t_mac_rx to t_if_rx.

As nicprobe found, segments that pair a core stamp with a MAC stamp carry the core clock's
spread-spectrum error (+-25..30 ns). MAC-to-MAC segments do not.

## 5. RTL

One bitstream for all four cards; registers choose the role. Modules (`fpga/rtl/`, prefix `nm_`;
the register map is `nm_csr.v`'s header, mirrored by `host/nm_regs.h`):

| Module | From | What changes |
|---|---|---|
| `mqnic_app_block_nicmeas.v` | nicprobe's app block | the wiring below; APP_ID `0x4E4D4501`. The generator joins at a port's sync tap only: nicprobe's if-tap injection is gone (nicmeas measures the NIC from below the interface), so the if transmit path passes untouched. |
| `nm_packet.vh` | new | section 4's offsets |
| `nm_gen.v` | `np_gen.v` | Copies a 42-byte header template from registers (MACs, IPs, ports, IPv4 checksum) and writes magic, seq (64-bit field; it counts 32 bits, the upper half is 0), flags, flow_id. Line rate: period 0 means back to back, and the sync tap's 512 bits at 250 MHz (128 Gb/s) exceed the port, so the MAC's backpressure sets the rate. Period, jitter, burst and count as in nicprobe, for lower rates and for the measured flow. |
| `nm_tx_mux.v` | `np_tx_mux.v` | unchanged (the generator joins at the sync tap, host frames first) |
| `nm_stamp.v` | `np_stamp.v` | Recognises section 4's match; writes 48 bits at the slot and sets the slot's valid bit. A registered pulse with the frame's flow_id[3:0] for every frame of ours: the sync receive tap counts arrivals with it. |
| `nm_cpl_split.v` | `np_cpl_split.v` | unchanged |
| `nm_rx_sink.v` | `np_rx_sink.v` | At the if tap: takes every frame of ours off the stream, so none goes to the host. Per flow: frames received, the next expected seq, the sum of seq gaps (lost), seq below expected (reordered). Measured-flow frames (flags bit 0) become records as in nicprobe, with t_mac_tx joined from the table. |
| `nm_csr.v` | `np_csr.v` | Template registers; the arrival counters (16 flows a port, from the sync receive tap); reads of the sinks' flow tables; the record FIFO (1024) and the tx-stamp table, as before. |

**Arrivals are counted at the sync receive tap, not the direct one** (as planned first). The direct tap
is on the MAC clock, so 16 counters there would need a clock crossing to be read. Between the two taps
lies only Corundum's receive async FIFO, whose core side (512 bits at 250 MHz) outruns the port, so
nothing is lost there that the direct tap would have caught.

**Loss is split by where it happens**:
- in the switch: the sender's SENT minus the receiver's ARRIVED;
- in the receiving NIC: ARRIVED minus the sink's RECEIVED.

LOST (the sum of the receiver's seq gaps) misses frames lost after the last one received; SENT minus
RECEIVED does not, so the run script reads the counters only after every sender has stopped.

The second should stay 0, because the sink always accepts and Corundum's receive path carries 100 Gb/s
of 1 KiB frames. If it is not 0, that is a finding in itself.

**Rates.** At 3:1 overload the p2 receive path takes line rate, about 11.9 M frames/s of 1 KiB, one
every ~21 core cycles. The per-flow counters update once per frame, which is easy at that spacing.
Records are filed only for the measured flow. At one frame per 10 us with jitter, it stays below the
~100 k records/s the host drains through BAR 2 even at idle, and at 3:1 about two thirds of it is
dropped in the switch. The sample mask stays for higher rates.

## 6. Host tool and analysis

- **`host/nicmeas.c`** (`make -C nicmeas/host`, binary in `build/nicmeas/bin`; BAR 2 through sysfs
  `resource2`, no kernel module, as nicprobe):
  - `--role meas|load` and the frame fields; the tool computes the IPv4 checksum and writes the
    template. `--gbps G` sets a load card's rate of wire (100 or more = back to back).
  - The measuring card clears its counters and prints READY; the load cards must start after that
    (`--delay-s` gives them the time), or their first frames would count as lost; after its own flow
    stops it waits `--drain-ms` for the load cards to have stopped too, then reads every counter.
  - Output: a CSV of the measured flow's records (nicprobe's columns), a report a second (segments,
    flows), `SUMMARY` and one `FLOW port= flow= arrived= received= lost= late=` line a flow seen;
    a load card prints `SUMMARY role=load flow= sent=`.
- **`run.sh TAG SECONDS [LOAD_GBPS]`**: one run from S4, the load cards by ssh, in that order, into
  `$SYNSUS_RESULTS/nicmeas/<stamp>_<TAG>/` (meta.txt, meas.log, meas.csv, load_<host>.log).
- **`host/nm_parts.py`**: segments from the CSV, as `np_parts.py`.
- **`motiv_breakdown.py`** gets the nicmeas runs for the NIC and switch rows (idle and congested),
  next to the e15 host rows.

**Runs, 60 s each, 1 KiB frames:**
- idle: the measured flow only;
- congested: the three load cards at line rate.

A sweep of the offered load (for example 0.5, 0.9, 1.0, 1.5 and 3 times the port) is cheap once the
setup stands, and shows where the queue starts to build. Whether it goes into the paper is for later.

## 7. Verification, before the board

- **Icarus** (`make -C nicmeas/fpga/tb/unit`, ~1 min): the app block elaborated, and `tb_nm_path`
  (nicprobe's path bench with nicmeas's frame), P1-P8: records in order with every stamp in path order
  and the CMAC's own stamp; every frame's template, header, slots and valid bits on the way in; host
  frames and completions untouched; SENT = CPL = RX = REC and the flow counters; sampling and CLEAR;
  bursts and COUNT; back to back at one frame's beats apart; a model switch dropping every 5th frame
  (LOST and ARRIVED right); gaps, reordering and duplicates on a sink fed directly. 2649 checks, all
  X-safe. **Every check bites**: seven mutations of the RTL (no valid bit, no LOST, no LATE, a cycle's
  gap in back-to-back, no arrivals, nonzero slot tops, records for load frames) each fail the bench.
- **cocotb in the Corundum core** (`make -C nicmeas/fpga/tb/mqnic_core_pcie_us`, `run_test_nicmeas`
  ~2 min): the two ports cabled to each other; the measured flow port 0 -> 1 (12 records, every stamp
  in path order, counters [12, 12, 0, 0]); a load flow back to back port 1 -> 0 (40 frames counted, no
  record); host frames both ways intact. Seq 0's segments in the model: async FIFO 95 / 40 ns,
  interface receive 104 ns, as nicprobe's.
- **Vivado**: the AU200 build of nicprobe. Check the timing summary before flashing. nicprobe needed
  an ExtraTimingOpt re-place to close by 12 ps.

## 8. On the testbed (each step only with the author's go)

1. Stop Synsus (`synsustb stop --bench`).
2. Flash the nicmeas bitstream on fpga4, fpga1, fpga2 and fpga3 (`ops.fpga_flash`, about 23 min, cards
   in parallel).
3. Apply `manifest.yaml`. Keep the qos setting `shared,deliver,tc`.
4. Run idle, then congested: `nicmeas/run.sh idle 60`, then `nicmeas/run.sh congested 60 100`.
5. Restore:
   - flash rev110p back on fpga1/2/3 (fpga4 is not a Synsus node);
   - apply `testbed/manifest.yaml`;
   - `synsustb deploy`, then `synsustb up`;
   - check that no nicmeas process is left on any host.

## 9. On the board, 2026-11-14

Bitstream `build/nicmeas/fpga/build/rev/nicmeas_rev100.bit` (md5 63e3e69d..., build date 2026-11-14
12:11:28 UTC, git 131b7e84 + the uncommitted nicmeas tree), WNS +0.044 / WHS +0.010 ns, the default
build closed (no re-place); `nicmeas_rev100_timing_summary_routed.rpt` next to it. Flashed on fpga4,
fpga1, fpga2, fpga3 with `ops.fpga_flash --fpgas ... --topo synsus-topo.yaml` (the manifest form refuses:
its rdma domain is not FPGAs): app 0x4E4D4501, Gen3 x16, no lane errors, BAR 2 16 MiB on all four.
fpga4 keeps it (it replaces nicprobe there); fpga1/2/3 went back to rev110p the same afternoon
(`testbed/manifest.yaml` names `fabric_basic`: applied from a copy with `p4: fabric_qos_tc`).

Runs in `$SYNSUS_RESULTS/nicmeas/`, measured flow 1024 B every 10 us (+0..1 us), records 1 in 2
(`SAMPLE_LOG2=1`: at 1 in 1, ~95 k records/s through BAR 2 overflowed the FIFO by ~3 %; at 1 in 2
the FIFO drops 0-1048 of 1.4-2.8 M records, more with load, latency-independent). Every load card
sends back to back or at a fixed period (no jitter): the load is periodic, not bursty.

| run | load per card (Gb/s, wire) | port load | measured flow lost | load flows lost | switch p50 / p99 / max (ns) | NIC rx p50 / max |
|---|---|---|---|---|---|---|
| 145304_idle | 0 | 0.8 % | 0 | - | 1176 / 1190 / 1209 | 345 / 396 |
| _load10 | 9.91 | 30.6 % | 0 | 0 | 1179 / 1298 / 1431 | 345 / 394 |
| _load20 | 19.73 | 60.0 % | 0 | 0 | 1195 / 1337 / 1433 | 346 / 399 |
| _load30 | 29.46 | 89.2 % | 0 | 0 | 1237 / 1365 / 1434 | 346 / 393 |
| _load32 | 31.22 | 94.5 % | 0 | 0 | 1242 / 1368 / 1437 | 346 / 393 |
| _load33 | 32.18 | 97.4 % | 0 | 0 | 1245 / 1370 / 1437 | 346 / 397 |
| _load34 | 33.20 | 100.4 % | 0 | 0.35 % | 161300 / 161495 / 161562 | 346 / 396 |
| _load50 | 48.63 | 146.7 % | 35.1 % | 31.8 % | 161366 / 161574 / 161668 | 346 / 396 |
| 145414_congested | 100 | 300.8 % | 68.5 % | 66.8 % | 161374 / 161615 / 161755 | 346 / 395 |

Switch = mac_tx -> mac_rx (CMAC stamps, one PHC: sender MAC, cables, Tofino, receiver PHY);
NIC rx = mac_rx -> if_rx. Idle, the other segments: sync_tx -> direct_tx 99 (sd 13.3: the core
clock's time base, nicprobe's README), direct_tx -> mac_tx 99, mac_rx -> direct_rx 207, direct_rx ->
sync_rx 38, sync_rx -> if_rx 101; gen -> if_rx 1720 p50 / 1805 max.

What it shows:
- **The NIC never loses and never waits.** ARRIVED == RECEIVED for every flow in every run, also at
  300 % offered with 100 Gb/s arriving back to back; NIC rx is 346 ns p50 / <= 399 ns max at every
  load (the first open point of section 10 is answered: Corundum's receive path keeps up at line rate).
- **Below saturation the switch adds at most ~230 ns**: max 1209 ns idle, 1431-1437 ns from 30 % to
  97 % (about 2.7 frame times of 1048 B). With periodic load the queue never builds; bursty load
  (Poisson, incast) would have a longer tail: not measured here.
- **At or above 100 % the queue sits at its 2 MB cap**: 161.3-161.4 us p50 at 100.4, 147 and 301 %,
  sd ~110-125 ns, i.e. the delay is the cap (1894 frames of 6 cells x 83.84 ns = 158.8 us) plus the
  idle path, independent of how far above 100 % the offer is. At 100.4 % the queue was full 25 ms
  after the start and stayed full for the whole 30 s (1263 of 1.42 M records below 100 us, all in
  the first 2525 frames).
- **Open: who is dropped at slight overload.** At 100.4 % the three load flows lost 0.35 % and the
  measured flow (alone on its ingress port 4/0) none, although every one of its frames waited the
  full queue; at 147 % and 301 % it lost like the load. Likely Tofino's ingress accounting (per
  ingress port / PPG minimum) admitting the light port's frames; not checked.

## 11. Host frames: the whole path, application to application (version 2, 2026-11-14)

Why: Section 2 breaks a frame's latency into Host, PCIe/DMA, NIC and Switch (the APSys paper's 2 x 2 CCDF). The
generated flow never touches the host, so version 1 measured only NIC and Switch; the host's parts would have come
from another experiment (e15's Synsus stamps). Version 2 measures all four on one frame, in one run.

The frame: the measured frame's header, flags bit 4 (`NM_FLAG_HOST`), sent by an application (`host/nmhost.c`)
through the kernel's UDP stack, UDP checksum 0 (`SO_NO_CHECK`: the card writes stamps into the payload).

RTL (both taps on the core clock, no new clock crossing):
- **if tap, transmit**: an `nm_stamp` writes slot 9 (`NM_SLOT_IF_TX`) as a host frame leaves the interface's
  transmit path, i.e. after Corundum's DMA engine read it.
- **if tap, receive**: an `nm_stamp` writes slot 8 (`NM_SLOT_IF_RX`) into the frame (version 1 kept it in the
  record only), then `nm_rx_sink` counts the frame under its flow and passes it on to Corundum's DMA engine
  instead of taking it off. Generated frames (bit 4 clear) are taken and recorded as before.
- The sync and direct taps already stamp every frame of ours, host frames included. The CMAC transmit stamp of
  a host frame goes to Corundum's own completion path (not our table): the host gets it as the hardware
  transmit timestamp.
- `VERSION` 2.

Host (`nmhost`, one process, two namespaces): the sending socket in fpga4_p1's namespace, the receiving one in
fpga4_p2's, both with `SO_TIMESTAMPING`: software transmit (`skb_tx_timestamp` in mqnic's xmit, before the
doorbell; `OPT_TX_SWHW`, else the kernel suppresses it while the hardware stamp is pending), hardware transmit
and receive (Corundum's CMAC stamps on the PHC), software receive (`__netif_receive_skb`). The PHC is sampled
against CLOCK_REALTIME every 10 ms (`PTP_SYS_OFFSET_EXTENDED`). Per frame:

| stamp | where | clock |
|---|---|---|
| t_app | before `send()` | REALTIME |
| t_sw_tx | the driver, before the doorbell | REALTIME |
| if_tx | the frame left the interface (DMA read done) | card relative, 32 bit |
| sync_tx, direct_tx | the port's taps | card relative |
| t_hw_tx | CMAC transmit | PHC |
| t_hw_rx | CMAC receive | PHC |
| direct_rx, sync_rx | the port's taps | card relative |
| if_rx | the frame reached the DMA engine | card relative |
| t_sw_rx | the kernel's receive, after NAPI | REALTIME |
| t_app_rx | after `recvmsg()` | REALTIME |

Parts (`host/nm_host_parts.py`): Host = (t_sw_tx - t_app) + (t_app_rx - t_sw_rx); PCIe/DMA = (if_tx - t_sw_tx)
+ (t_sw_rx - if_rx); NIC = (t_hw_tx - if_tx) + (if_rx - t_hw_rx); Switch = t_hw_rx - t_hw_tx. Relative to PHC:
one offset a run, from the fixed CMAC pipelines measured in section 9 (direct_tx -> CMAC tx 99.0 ns, CMAC rx ->
direct_rx 206.5 ns, sd ~4), taken from the receive side; the transmit side's estimate is printed and agrees within
a few ns unless the host's own frames share the measured frame's transmit port. PHC to REALTIME:
the clock samples, a running median. Only PCIe/DMA depends on that mapping, its two halves in opposite
directions; Host, NIC and Switch are each on one clock.

`run_host.sh TAG SECONDS [LOAD_GBPS] [IPERF]`: idle; switch congestion (the load cards, as `run.sh`); the host's
own bulk traffic (iperf3, 8 TCP streams p1 -> p2 through the same card, on the NIC node's other cores).

Verification: Icarus P9 (host frames through the if tx stamp, the if rx stamp and a sink: passed whole, slots 9
and 8 with their valid bits, counted, not recorded; a generated frame on the same sink still taken; without the
pass-through five checks fail); cocotb `run_test_nicmeas_host` in the whole Corundum core (six host frames from
interface 0 to interface 1, back whole with the stamps in path order: if_tx -> sync_tx 84, sync_tx -> direct_tx
93, direct_tx -> direct_rx 97 (the cable model), direct_rx -> sync_rx 42, sync_rx -> if_rx 100 ns; a generated
measured flow alongside unaffected).

### 11.1 On the board, 2026-11-14 evening

Bitstream `build/nicmeas/fpga/build2/rev/nicmeas_rev101.bit` (VERSION 2, WNS +0.014). It was flashed on fpga4 and,
for the load runs, on fpga1/2/3 (rev110p again afterwards). The switch used `manifest.yaml` for the first three runs. For the UDP host loads, a copy of
`testbed/manifest.yaml` plus a domain of fpga4's two ports was used, so that Synsus ran alongside. Runs are in
`$SYNSUS_RESULTS/nicmeas/20261114_*`: 171815_idle, 171936_congested (3 x 100 Gb/s into p2) and 180318_hostload_udp20_rev
(the host load, below). Every run is 60 s, with 1 KiB every 20 us
(+0..2 us) and the first second dropped. In every run the tx and rx estimates of the relative clock agreed within
4-5 ns, and the parts summed to the end-to-end time within 1-4 ns. The PHC -> REALTIME residual sd was 27 ns.
Figure: `bench/scripts/motiv_host_ccdf.py` -> `$SYNSUS_RESULTS/motivation/m_host_ccdf` (paper
figures/motivation/m_host_ccdf.pdf). Since the second evening run (below) the figure's host load is the 512-B one
in the measured flow's own direction (194234_hostload_udp512_5_fwd); the table keeps the 1514-B load it replaced.

**The figure's host load (2026-11-14, ~19:40; the author asked for 512-B frames)**: iperf3 UDP, 470-B datagrams
= 512-B frames (`HL_LEN=512`), 8 processes, 5 Gb/s of frames in total (4.59 Gb/s of payload sent, 4.57
received), p1 -> p2, the measured flow's own direction: it shares the host, PCIe, the DMA engine, the measured
frame's transmit port and its receive port. 0 lost. NIC 631 / 659 / 688 / 716 and Switch 1176 / 1190 / 1197 /
1210 (p50 / p99 / p99.99 / max): the idle run's to the ns, both halves and every transmit segment (interface tx
FIFO 84 / 86 / 97, async FIFO 99 / 125 / 140, direct tap -> CMAC stamp 104 / 111 / 124, as idle). Host 9104 /
28011 / 1.60 ms / 3.53 ms, PCIe/DMA 7275 / 17384 / 116980 / 254232 (p99.9 64544): the medians drop (the cores
stay awake), the tails grow one to two decades. Runs `194111_hostload_udp512_5_rev`, `194234_..._5_fwd`,
`194358_..._10_rev`, `194524_..._10_fwd`: the NIC is the idle run's in all four. The kernel sends at most
~10.4 Gb/s of 512-B frames (2.5 Mpps); at 10 Gb/s nominal (9.0-9.1 sent, 7.5-7.9 received) the host's receive
path overflows (10_rev: Host p99 3.3 ms, max 92 ms; 10_fwd: the clock thread starved, 3824 of 6000 samples), so
5 Gb/s is the figure's.
Why 512-B frames leave the shared port clean while 1514-B ones did not: the measured frame (1 KiB) is stored
whole in the interface's tx FIFO (store-and-forward) before it moves on, which takes its own 64 ns at the bus's
128 Gb/s; a host frame just ahead of it holds the wire 43 ns at 512 B, done before the measured frame arrives,
but 123 ns at 1514 B, ~40 ns longer (the 1514-B fwd run: direct tap -> CMAC p50 104 -> 144). A host frame no
longer than the measured one cannot hold it back, unless a burst of them queues at the MAC; at 5-9 Gb/s none did.
Counting: the NIC part counts every queue between the DMA read done (if_tx) and the wire. Waiting for the wire
behind another frame is port contention, the same thing as a switch egress queue that the Switch part counts;
not counting it in the NIC would be defensible only if it were counted in the network part, not dropped.
**The author's partition (2026-11-14, ~20:10): the NIC's queueing is counted in PCIe/DMA.** NIC = the card's
processing; PCIe/DMA = moving the frame between host memory and the port, waiting for the port included.
`nm_host_parts.py --idle IDLE/host.csv --npz parts_qdma.npz`, `motiv_host_ccdf.py --npz parts_qdma.npz` (the
figure since then). A segment's queueing = its time beyond the idle run's maximum for that segment (transmit:
interface tx FIFO 97, async FIFO 139, direct -> CMAC 124; receive: direct -> sync 88, sync -> if 130 ns). A lower
bound: the idle run's own noise stays in the NIC. Moved: idle, congestion, the 512-B loads and the 1514-B rev load
nothing (max 1 ns), so the figure's curves are unchanged; the 1514-B fwd load (180444) 51.5 % of frames, up to
237 ns, NIC 662 / 714 / 769 (p50 / p99 / max; was 662 / 819 / 955, idle 631 / 659 / 717). What stays there is
each queued segment sitting at its idle maximum (97 + 139 + 124 = 360 ns of transmit against an idle transmit
maximum of 333): the cap per segment does not see that the segments' noise is not additive.


| part (ns) | idle p50 / p99 / p99.99 / max | switch congestion | host load (UDP 20 Gb/s, rev) |
|---|---|---|---|
| Host | 12098 / 16942 / 34079 / 788775 | 14839 / 21241 / 46122 / 2.1 ms | 10180 / 188016 / 1.89 ms / 4.07 ms |
| PCIe/DMA | 11562 / 22640 / 29691 / 175446 | 11191 / 25838 / 32329 / 144293 | 11564 / 27350 / 188740 / 349633 |
| NIC | 631 / 659 / 689 / 717 | 632 / 674 / 691 / 703 | 631 / 659 / 688 / 710 |
| Switch | 1176 / 1190 / 1197 / 1208 | 161374 / 161617 / 161726 / 161764 | 1176 / 1190 / 1197 / 1210 |

Halves at idle (p50): host tx 2.6 us, host rx 9.4 us (the receiving thread's wake-up), PCIe/DMA tx 3.6 us
(doorbell, descriptor and payload read), PCIe/DMA rx 7.9 us (DMA write, interrupt, NAPI), NIC tx 285 ns, NIC rx
346 ns.

- Switch congestion changes only the switch: the queue stays full at 161.4 us (sd 125 ns), the same as run.sh's
  `congested`. The measured flow lost 68 % of its frames there. That is the switch's tail drop of a full queue at
  300 % offered, in proportion to the offered rates; NIC loss is 0 (section 9). The CCDF uses the delivered frames.
  The NIC's sum is a little wider there (p99 674 vs 659, max lower: 703 vs 717). Each half is unchanged (tx 284 /
  313, rx 347 / 376 p50 / p99). The card's relative clock wanders +-30 ns at ~33 kHz (PCIe SSC, section 9). At idle,
  if_tx and if_rx are 1.2 us apart and their errors cancel in the sum. 161 us apart, they do not.
- The host load, as in the figure: iperf3 UDP, 1472-B datagrams, 8 processes at 20 Gb/s of frames in total
  (19.4 Gb/s of payload sent, 16.4 received: the host drops the rest), on the NIC node's cores other than
  nmhost's. Its direction is p2 -> p1 (HL_DIR=rev). It shares the host, its cores and interrupts, PCIe and the
  card's DMA engine with the measured flow. It shares none of the NIC's queues: the measured frame leaves through
  p1 and arrives through p2, while the load leaves through p2 and arrives through p1. That is Synsus's two-port
  rule (protocol frames on one port, the host's traffic on the other). Host and PCIe/DMA grow by one to two
  decades in the tail. NIC and Switch are the idle run's to the ns. The measured flow lost 0.
- The same load in the measured flow's own direction (p1 -> p2, run 180444_hostload_udp20_fwd) shares the
  measured frame's transmit path and port. The NIC's transmit half then grows: p50 287 -> 331, p99 316 -> 462,
  max 333 -> 597 ns. The receive half grows a little: max 392 -> 409. Below the port's line rate on average, the
  card still receives the host's frames in DMA bursts at its internal rate (512 bit x 250 MHz = 128 Gb/s). They
  wait in front of the 100 Gb/s MAC: in the interface's tx FIFO (128 KiB), in the port's one-frame async FIFO
  and in the CMAC. A measured frame behind them waits one frame time (~123 ns at 1514 B) for each. Bypassing
  Corundum's FIFOs, or making them shallow, would bound this wait but not remove it. Ethernet does not preempt,
  so a frame that shares the port waits for the frame on the wire. Only a separate port removes it.
- Rejected host loads: (1) iperf3 TCP, 8 streams (172100_hostload): fine as a load, but the author asked for UDP
  under the line rate. (2) UDP at 90 Gb/s nominal: the kernel offered only ~31 Gb/s and could not receive it.
  nmhost's receiver fell up to 2 s behind and 22 % of the measured flow was lost (175845_hostload_udp_rev), so
  the measured flow became a backlog meter. At 20 Gb/s nothing of the measured flow is lost. (3) In the first UDP
  runs the transmit error queue (default receive buffer) dropped 80 % of the transmit stamps: now 64 MiB. The
  relative -> PHC offset is now taken from the receive side only. With the load in the forward direction, the
  transmit side's estimate is 45-58 ns off: the CMAC holds the frame.

### 11.2 The host's load as measured frames (2026-11-14 night; the author: no iperf)

The load is nmhost's own traffic: `--threads K` senders (own socket, source port 5000 + k, seq = k << 28 | i,
absolute schedule, spinning below 50 us), K receiving sockets on one port (SO_REUSEPORT), K error-queue readers;
every frame carries the header and is measured. `run_host.sh` (iperf removed): THREADS, CPUS_TX / CPUS_RX /
CPUS_AUX (node 1, physical cores). 512-B frames, 30 s a run, partition with the NIC's queueing in PCIe/DMA
(`--idle` = the 512-B idle run):

| run | frames/s | lost | NIC p50 / p99 / p99.99 / max | Host p99 / p99.99 | PCIe/DMA p99 / p99.9 |
|---|---|---|---|---|---|
| 215531_s512_idle (1 sender) | 47.6 k | 0 | 526 / 552 / 582 / 604 | 15.6 / 44 us | 20.8 / 22.8 us |
| 215611_s512_t4_p24000 | 159 k | 0 | 526 / 553 / 582 / 608 | 15.9 / 149 us | 17.6 / 22.7 us |
| 215712_s512_t4_p12000 | 317 k | 0 | 526 / 553 / 583 / 620 | 13.4 / 66 us | 15.8 / 20.3 us |
| 215848_s512_t4_p8000 | 476 k (1.95 Gb/s) | 0 | 526 / 553 / 583 / 617 | 22.8 / 92 us | 23.5 / 47 us |

The NIC's queueing moved to PCIe/DMA: at most 0.02 % of frames, <= 18 ns. 476 k is the most these four senders
hold: 2.9 % of sends more than a period late, 0.03 % without transmit stamps; at 952 k nominal they reached ~680 k,
22 % without stamps (each frame costs a send, two error-queue reads and a receive). Figure candidate
`$SYNSUS_RESULTS/motivation/m_host_ccdf_512` (Idle, Host load). The 1 KiB switch-congestion run is not comparable at
512 B (the NIC's store-and-forward is size-dependent: 631 vs 526 ns); a 512-B congestion run needs the load cards
on the nicmeas bitstream.
NIC variance: same-clock segments sd 0.8-4 ns; the two core <-> MAC clock crossings sd 13.4 each, correlated
-0.79: the core clock's copy of the PTP time wanders +-30 ns (PCIe SSC, section 9), not the frames.

### 11.3 Switch congestion by iperf (2026-11-15; the author: the congestion's load may be iperf)

No load card is reflashed: the ConnectX ports of S5 / S6 (rdma3 / rdma4, `ens5f1np1`) are `senders` of the
nicmeas-host domain (one way, unicast into fpga4 p2; manifest copy beside Synsus's domains, Synsus running), and each runs
iperf2 UDP (`-P 20 -b 10G -l 1472`, 1514-B frames; iperf2 because a UDP client needs no server, copied from S4) to
177.0.4.99, a free address whose neighbour entry is fpga4 p2's MAC. ~70 Gb/s a host, ~140 Gb/s into the 100 Gb/s
port. `run_host.sh` with `IPERF_HOSTS="replica-s5 replica-s6" STEER=1`.

The frames that pass the queue (~100 Gb/s, ~8 Mpps) reach S4's kernel, which drops them (not a local address).
By default that load would share the measured flow's receive queue and run its softirqs on nmhost's cores (every
mqnic vector of the card is affine to node 1; 8+ ksoftirqd at 100 %). `STEER=1` (`host/nm_rss.py`): the measured
flow's RSS entry (Toeplitz, Corundum's fixed key: 177.0.4.1:5000 -> 177.0.4.2:6070 = entry 222 -> queue 30, vector
30, cpu 1, checked by its interrupt count) keeps its queue; every other entry goes to 16 load queues whose vectors
move to node 0. Under load node 1 then takes no NET_RX at all. The idle run it is compared with uses STEER=1 too.

512-B measured frames, 30 s each, NIC queueing in PCIe/DMA (`--idle` = 111748):

| part | idle 20261115_111748 p50 / p99 / p99.9 / max | congestion 111433 |
|---|---|---|
| Host (us) | 11.4 / 15.5 / 65.4 / 338 | 12.4 / 16.9 / 78.6 / 110 |
| PCIe/DMA (us) | 9.1 / 19.6 / 22.4 / 191 | 9.6 / 20.4 / 23.0 / 85 |
| NIC (ns) | 526 / 553 / 568 / 605 | 548 / 590 / 601 / 624 |
| Switch (us) | 1.169 / 1.184 / 1.187 / 1.199 | 157.9 / 158.1 / 158.2 / 158.3 |

- Switch: the queue sits full, 157.9 us (1514-B load frames fill the 2-MB queue's cells a little better than
  1 KiB ones: 161.4). The measured flow lost 21-34 % there (tail drop in proportion to the offered rates).
- NIC: the transmit half is idle's to the ns. The receive half's sync -> if segment (the interface's store-and-
  forward rx FIFO, both ends on the core clock) goes from 60 to 116 ns p50 (108-133): behind the congested port
  every measured frame arrives back to back after a 1514-B frame, which the FIFO starts to pass on only once
  stored and passes at 128 Gb/s in 95 ns, while the 512-B frame is stored ~43 ns after it: ~52 ns of waiting. That
  is queueing and moves to PCIe/DMA, but only beyond the segment's idle maximum (81 ns, the rule's lower bound), so
  the NIC keeps ~21 ns of it: congestion's NIC p50 548 vs 526.
- Host and PCIe/DMA: the same as idle within run-to-run noise. Rare host stalls of 1-6 ms come and go between
  identical runs: the first congestion run (111022) had 13 (host_rx p99.9 3.2 ms), the next two none; the first
  steered idle run (110931) had one (2.3 ms). A run with perf sched tracing on cores 1 and 5 (111332) carries
  the tracer's +2-3 us and is not used.
- Figure `$SYNSUS_RESULTS/motivation/m_host_ccdf_512` = Idle 111748, Switch congestion 111433, Host load 215848.

## 10. Open points

- ~~Whether Corundum's receive path loses frames at line rate before the if tap~~: it does not
  (section 9).
- Bursty load (Poisson gaps or on/off) for the tail below saturation; the generator has `--jitter-ns`
  and `--burst`.
- The slight-overload drop asymmetry (section 9).
- The 2 MB queue cap is apply_qos's choice, made to match IMC'24's simulated ToR. The congested
  latency is that cap divided by the port rate, and the paper should say so.
- Switch stamps would split the switch segment into the queue and the rest. That needs a P4 change to
  fabric_qos_tc (parse UDP `NM_UDP_PORT`, write `ingress_mac_tstamp` and the egress `global_tstamp`). Slots
  3 and 4, once reserved for them, carry the A/B stamps since version 3 (section 12).

## 12. A core-clock time without spread spectrum (version 3, 2026-11-16; the author: fix the stamp clock)

**Why.** Every stamp taken in the core clock (t_gen, sync_tx, sync_rx, if_tx, if_rx) came from mqnic's
copy of the PTP clock in that domain (`ptp_sync_ts_rel`, a `ptp_td_leaf`). The core clock is the PCIe
user clock, made from the slot's 100 MHz reference, and the host spreads that reference (down-spread up
to 0.5 %, a ~33 kHz triangle; our pace measurement saw the mean period 2500 ppm long). The leaf follows
the mean frequency but not the sweep, so its time is off by +-25..30 ns at ~33 kHz (nicprobe's README).
That error sat in every segment from a core stamp to a MAC stamp, i.e. in the NIC part of the host
frames: its 145-169 ns range in the 2026-11-14 runs was mostly the stamp clock, not Corundum. PTP
(ptp4l) cannot help: it aligns the PHC, which runs on the QSFP reference and does not spread; the error is
in the on-chip copy. Turning spread spectrum off is the host firmware's setting, not ours.

**What.** `rtl/nm_clean_now.v` gives the core clock a time that does not spread. It counts cycles of port
0's transmit MAC clock (322 MHz, from the same QSFP reference as the PHC, with its own leaf), hands the
count to the core clock in Gray code (two synchronising flip-flops; one bit changes a cycle, so the core
sees the old or the new count, never a mix), and every 256 MAC cycles also latches (count, the leaf's ns)
as a pair that crosses on a toggle. The core converts:
`now = ts_ref + (cnt - cnt_ref) x (ts_ref - ts_prev) / 256`, so the MAC clock's period is measured, not
assumed. Error: the count's quantisation (one MAC period, 3.1 ns) plus the synchroniser's choice (one
more). Pipeline 6 core cycles, fixed (its spread-spectrum variation ~0.1 ns). `LAG_PS` = 23.05 ns puts the
new clock's mean on the old copy's, so segments measured before stay comparable.
Every core-clock consumer now uses it (`now_core` in the app block); until two pairs have crossed it falls
back to the old copy. STATUS bit 1 says it has its clock; nicmeas refuses to measure without it.
**The A/B check**: slots 3 and 4 (reserved for the switch, never written) now carry if_tx / if_rx on the
old copy, so one host frame has both clocks' stamps of the same two events. nmhost's CSV has them as
`if_tx_old,if_rx_old`.

Rejected: carrying the 48-bit time across every cycle (multi-bit, unsafe while it changes; an async FIFO
adds a variable wait on each side); stamping each event in the MAC clock and sending the value back (~6
core cycles round trip, too late for nm_stamp, which writes into the next beat); a filter on the host
(needs a reference that the card does not have).

Constraints: `fpga/syn/nm_clean_now.tcl` (max delay / bus skew on the Gray count, the toggle and the pair,
in the style of Corundum's ptp_td_leaf.tcl; the two clocks are unrelated and would otherwise be timed as
synchronous).
The first build (`build3`, 2026-11-16) FAILED timing, WNS -2.42 ns, and was not flashed: synthesis merged
the period's subtraction into the multiplier's DSP, the constraint named registers that no longer existed,
and the path from the clean side's pair into the DSP was timed as synchronous (27 endpoints); Corundum's
iface[0] tx queue manager also missed by 0.29 ns. Since then the pair is first taken into registers of its
own (`cap_*_reg`, DONT_TOUCH), the constraint covers everything the pair's registers drive, and
`config.tcl` takes the implementation strategy from `NM_IMPL_STRATEGY` (builds `build4` = default,
`build5` = Performance_ExtraTimingOpt, side by side).

**Verification.**
- `tb_nm_clean_now` (Icarus, in `make -C fpga/tb/unit`): Corundum's PHC at 161.13 MHz, a leaf in a clean
  322 MHz clock and a leaf in a 250 MHz core clock down-spread 0.5 % at 32 kHz, as on the card; at every
  core edge both copies against the simulation's own time, 300 us after lock. Old copy: sd 12.6, -34.6 ..
  +33.0 ns (the bench reproduces the board's error). nm_clean_now: mean 0.00, sd 0.99, -2.75 .. +2.81 ns
  with the MAC clock at 2 x the PHC (port 0); with it 100 ppm off either way sd 1.4, 7.9-8.2 ns peak to
  peak, of which 4.1-4.4 is the clean leaf's own tracking (its own error at its edges). Pass: mean within
  +-1.5 ns, peak to peak at most 6.3 ns above the clean leaf's, and the old copy's above 20 ns. Two
  mutations fail it (no period conversion: mean -399 ns; no Gray decode: microseconds).
- cocotb `run_test_nicmeas_host`: the valid bitmap includes slots 3 and 4; the model's core clock does not
  spread, so old and new must agree within 12 ns on both if stamps.

### 12.x On the board (2026-11-16, rev102)

build4 / build5 failed on one endpoint each (-1.8 ns): the top Gray bit equals the top count bit, synthesis merged
the two registers, the placer replicated the result as `c_cnt_reg_reg[11]_replica`, and the Gray crossing's
constraint missed that name. Fix: DONT_TOUCH on the four crossing source registers. build6 (default) WNS +0.060,
build7 (ExtraTimingOpt) +0.107, all constraints met, the Gray bus skew 1.55 of 3.10 ns over 12 endpoints.
`build/nicmeas/fpga/build7/rev/nicmeas_rev102.bit` is on fpga4 (flashed 14:17).

Runs `$SYNSUS_RESULTS/nicmeas/20261116_14*_v3_*`, 1 KiB, 60 s each: normal (`STEER=1`), busy host (`THREADS=4
PERIOD_NS=8000 JITTER_NS=800`, 476 k frames/s), congested (`IPERF_HOSTS` = the GPU servers, `STEER=1`).
- A/B on the same 2.86 M frames: old copy - new clock sd 13.4 ns, -48..+48 ns, at both if taps.
- NIC part: normal 609-659 ns (sd 6; was 553-717 on rev101), busy host 607-671, congested 623-678 (median +14 ns:
  frames behind 1514-B iperf frames in the receive FIFO, section 11.3). Switch 1150-1207 ns idle, 157.8 us congested.
- Draft figure `$SYNSUS_RESULTS/motivation/m_host_ccdf_v3` (not in the paper: the busy-host load is nmhost's own
  frames, not the paper figure's iperf3 512-B load, and the congestion comes from iperf, not the load cards).
- Longer reruns the same afternoon (the author: 60 s is too short for the host's tail, one stall a minute):
  `20261116_161142_v3_normal_300`, `_161806_v3_congested_300`, `_162413_v3_busy_120` (120 s: 12 GB of CSV). Host > 1 ms
  in 4 events (normal) and 10 (congested, up to 15.5 ms); NIC 608-660 / 607-672 / 623-678 ns with the queueing rule.
  Congested: 10 of 9.83 M frames wait 150-950 ns more in the interface's receive FIFO (sync_rx -> if_rx 257-1061 ns
  against 115; the old stamp agrees within 25 ns): frames behind the iperf flood that the host takes from the same
  FIFO; counted in PCIe/DMA by the rule (max 942 ns). Paper Fig. 3 = these three runs.
- **Unmeasured load flows (the author, 2026-11-16).** With `--threads 4` every flow is measured, so a stall of one
  receiver shows in a quarter of the frames only and the busy host's extreme tail lay BELOW the idle run's (4 stalls
  > 1 ms in 300 s idle against 2 in 120 s busy, the same rate; 1.3e-5 against 1.0e-6 of the frames). `nmhost
  --load-threads L --load-period-ns P` adds L flows p1 -> p2 on UDP port NM_UDP_PORT + 1 with a sender and a receiver
  each, plain frames of the measured length, no stamps, no record (`run_host.sh LOAD_THREADS / LOAD_PERIOD_NS`). The
  busy host = `THREADS=1 LOAD_THREADS=3 LOAD_PERIOD_NS=7000` (408 k load frames/s + the idle run's 47.6 k measured
  ones): the measured flow is the idle run's own. Runs `20261116_17*_v3_{normal,busy,congested}_600`, 10 min each.
- The raw per-frame data of every earlier run was deleted the same day (43 GB; `$SYNSUS_RESULTS/nicmeas/
  README_raw_removed.txt`); meta, logs and parts.txt remain.
- **Paper Fig. 3, final runs (2026-11-16 evening)**: `171302_v3_normal_600`, `175107_v3_busy_steer_600` (STEER=1
  THREADS=1 LOAD_THREADS=3 LOAD_PERIOD_NS=7000), `180402_v3_congested_600_t1`: 600 s each, one measured flow, the same
  receive steering in all three. Host p99.9 22 / 47 / 85 us; stalls > 1 ms: 2 / 2 / 1 events in 10 min at every
  condition (max 3.0 / 1.8 / 1.3 ms): the far tail (< 1e-4) is the host's own rare stalls, not the load. Two runs were
  discarded: the busy host WITHOUT steering (another receive core than the idle run's: not comparable) and a congested
  run with PCIe/DMA p50 10 ms and 60 % loss from its first second (taken for an iperf flow hashing into the measured
  flow's RSS entry; iperf's source ports change per run; run_host.sh does not check this: look at PCIe/DMA p50).


**Busy host, final (2026-11-16 21:53, `20261116_215325_v3_busy_shared_600`)**: the earlier busy run (175107) put its three
load flows on other cores and their IRQs on node 0, so the measured flow saw a warmer, not a busier, host (its p99.9 below
Normal's far tail). Now the load shares the measured flow's cores: `STEER=1 THREADS=1 LOAD_THREADS=3 LOAD_PERIOD_NS=20000
CPUS_TX=13,13,13,13 CPUS_RX=5,5,5,5 NODE0_CPUS=1,...` (every load queue's IRQ on cpu 1, the measured queue's). 0 lost.
Host p50 / p99.9 / max 56 us / 671 us / 28 ms; PCIe/DMA 103 us / 2.6 ms / 7.4 ms; NIC and Switch identical to Normal.
Figure 3 (motiv_host_ccdf.py, `--lost-part Host` default) counts the congested run's 26.5 % lost frames as infinitely
late in the Host panel (s1_selfint_plot.py's "lost" column).

**Busy host, level 3 = paper Figure 3 (2026-11-16 23:25, `20261116_232526_v3_busy_l3_600`)**: the author found the
NIC curves of normal and busy (215325) too alike to believe and asked for a busier host. Level 2 (60 s, 231652):
load frames 4x faster (LOAD_PERIOD_NS=5000). Level 3 (60 s 231818, then 600 s 232526): level 2 plus `host/memhog`
(`gcc -O2 -pthread memhog.c -o memhog`; one thread a cpu, memcpy between two 128 MiB buffers) on every node-1 cpu but
the clock thread's 21, the measured flow's 13 / 5 / 1 included. 600 s: 0 lost, load flows 164 k pps (the hogs slow
them). Host p50 / p99.9 / max 70.6 us / 2.3 ms / 19.6 ms; PCIe/DMA 1.58 ms / 9.0 ms / 33 ms; NIC p99.99 651 / max
663 ns (normal 651 / 661), Switch identical to the ns. NIC curves also checked on 1 M and 10 k random samples of
each run (the same within sampling noise). 215325's raw data deleted.

## 13. Across two servers (2026-11-24; the author: the paper's Fig. 2 has the sender and the receiver on two servers)

**Why.** Sections 11-12 sent and received on one card's two ports, so every stamp came from one PHC. The paper's
Section 2 measures a message between two servers whose NICs PTP synchronises; Fig. 4 is remeasured that way.

**Path.** nmhost on replica-s4 sends out of fpga4 p1 (nicmeas rev102), the switch (domain `nicmeas-x`, unicast:
fpga4:p1, fpga5:p1; senders rdma1:p2, rdma4:p2 for congestion) takes the frames to fpga5 p1 on replica-s5
(nicmeas rev102, flashed 2026-11-24 over rev109p). The card stamps are as before, only now the transmit taps are
fpga4's and the receive taps fpga5's.

**Clocks.** fpga4:p2 and fpga5:p2 join `synsus-ctl`; a slave-only ptp4l on each (`-H -2 -s --logSyncInterval=-7
--step_threshold=0.0000005 --uds_address=/var/run/ptp4l-nm`, started by hand in netns fpgaN_p2) follows Synsus's
grandmaster fpga2:p2 through the switch's transparent clock. Host, PCIe/DMA and NIC halves each stay on one host
and one card; only Switch = t_hw_rx (fpga5's PHC) - t_hw_tx (fpga4's PHC) spans two clocks, so it carries the PTP
error (the paper's point, Fig. 3).

**Tools.** `nmhost --mode tx | rx` runs one end each (section header of nmhost.c); `run_x.sh` starts the receiver
over ssh (writing to /var/tmp: root cannot write the NFS tree), the congestion and the sender, copies the receiver's
files back, then `host/nm_join.py` joins tx.csv and rx.csv by seq into host.csv (plus a SUMMARY with sent / lost in
host.log). `nm_host_parts.py` recognises a cross-host run by tx_clk.csv: each card's relative -> PHC offset from its
own side (the sender's from the transmit side, its p10 printed as a check), each host's PHC -> REALTIME map from
its own clock samples; total = the parts' sum (the two hosts' REALTIME clocks are not synchronised). The
single-host path gives the 2026-11-16 numbers unchanged. STEER on the receiver: S5 is one NUMA node (EPYC
16C/32T): the measured queue's interrupt on RX_IRQ_CPU, the load queues' on LOAD_IRQ_CPUS.

**On the board, 2026-11-24.** 600 s each, 1 KiB every 20 us; runs in `$SYNSUS_RESULTS/nicmeas/20261124_*_x_*` (the
large ones are symlinks into a local disk: the root file system filled up during the runs, ~13 GB a run).
Both PHCs locked to fpga2 within rms 6-7 ns, path delay ~395 ns (transparent clock on).
- Host unloaded (`020003_x_unloaded2_600`, STEER=1): 0 lost; Host p50 / p99.9 / max 13.0 / 21.3 / 390 us, PCIe/DMA
  9.9 / 18.1 / 251 us, NIC 626 (602..661) ns, Switch 1172 (sd 7) ns = the single-host 1174 (sd 6): PTP adds a few ns.
  The first unloaded run (`001643`) had two receive stalls on S5 at 228 s (~100 ms and ~30 ms, 3207 frames > 1 ms,
  434 lost; no clock step in the samples), another user's VS Code / Claude on S5: not used.
- Switch congested (`003302_x_congested_600`, iperf2 from S3 rdma1 and S6 rdma4, 70-82 Gb/s each): 39.2 %
  lost in the full queue (single host 26 %), Switch 157.9 us, NIC +15 ns.
- Host busy, level 3 (`013053_x_busy_l3m_600`: 3 load flows every 5 us, measured and load on the same cores, load IRQs on
  the measured one's; memhog on S4's node-1 cpus but 21 and on S5's 8-12,14-31): 79 lost; the sender ran 1069 s
  (every frame late); Host p99.9 1.05 ms, PCIe/DMA p50 / p99.9 209 us / 2.85 ms (single host 2.3 ms / 1.58 / 9.0 ms);
  NIC and Switch = unloaded. Without memhog (`004710_x_busy_l3_600`) the receiver alone took 4x the single host's load
  (the sender no longer shares its host) and dropped 15 % of it.
- Figure `$SYNSUS_RESULTS/motivation/m_host_ccdf` (the single-host version kept in `motivation/singlehost_20261116/`).

Pitfalls: (1) a receiver that listened a fixed time stopped before a late sender (now `--listen-s` and SIGINT from
run_x.sh); (2) run_x.sh cleans up by process name (pkill nmhost / memhog on S5): never run two at once, a finishing
run killed the next one's receiver (`*_INVALID_*`); (3) an interrupted run can leave S5's mqnic IRQs pinned
(the default is 0-31).

**nmhost's own stall, found and fixed 2026-11-25.** Every run above (and the single-host runs of sections 11-12) carries
a stall of nmhost's receiving thread: its records (calloc'd, 80 B each) were faulted in during the run, and every
2016 pages (8 MB = ~103k records, every 2.17 s at 47.6k frames/s) the thread refilled its per-cpu page list from the
zone in one go under the zone lock (ftrace on S5: 2016 x `mm_page_alloc_zone_locked percpu_refill=1` by nmhost
on cpu 11, 860 us with tracing on). The frames waiting meanwhile read 150-400 us of Host, ~13 frames a stall: it set
Host's p99.99 (160-210 us) and part of the maximum. Evidence before the trace: the period scaled with the frames
received, not with time (2.17 s unloaded, 3.6 s at the congested run's 61 % delivery); a spinning probe on idle
S5 cores showed no 2.17-s period. nmhost now writes one byte a page of both record arrays before READY
(`prefault`; a memset does not do it: GCC folds malloc + memset(0) into calloc). Test runs: 20261125_165348
(memset, folded: period still there), 20261125_170039 (60 s with the trace), 20261125_170320 (prefault): Host
p99.99 35.7 us, max 139 us, 5 stalls > 100 us in 200 s, no period. Fig. 4 is remeasured with it
(`20261125_*_x_pf_*`). Separately, the first ~2 s of a run carry a start-up transient in PCIe/DMA (receive side,
up to 0.5 ms; RSS / IRQ affinity just set): nm_host_parts.py `--skip-s` (default 1) should be 10 for the figure.

**Fig. 4 remeasured with the fix (2026-11-25).** Three unloaded, two congested, one busy run, 600 s each, 5-min quiet
gaps, busy last; `nm_host_parts.py --skip-s 10`. Unloaded (r1 / r2 / r3): Host p99.99 106 / 49 / 50 us, max 386 /
5536 (one sender-side stall on S4) / 221 us; PCIe/DMA p99.99 24.2 / 21.8 / 22.0 us, max 207 / 464 / 378 us (the
maxima are single rare events: skipping 60 or 120 s changes nothing). r1's higher Host p99.99 is S5's own 10.24-s
periodic stall (~320 us; also seen on an idle core with nothing of ours running). Congested (r1 / r2): 40.5 / 39.4 %
lost, Host p99.99 29 / 28 us, PCIe/DMA p99.99 32.9 / 23.9 us (r1 has a cluster of receive stalls in its last minute).
Busy: 0 lost; Host p99.9 1.59 ms, PCIe/DMA p50 / p99.9 174 us / 3.0 ms. The figure uses the run with the median tails
of each condition: `20261125_175152_x_pf_unloaded_r3_600`, `183210_x_pf_congested_r2_600`, `185115_x_pf_busy_l3m_r1_600`,
NIC queueing by `--idle` r3 (`parts_qdma.npz`), `motiv_host_ccdf.py ... --colors 0 1 3 --xlabels --on-top 0`. The
2026-11-24 version is kept in `$SYNSUS_RESULTS/motivation/crosshost_20261124/`.

**Fig. 4 on two Xeons, S4 -> S2 (2026-11-25 evening; the author: no GPU server; THE PAPER'S FIG. 4 SINCE).** On S5
the congested run's tails stayed below the unloaded run's (S5's idle-time periodic interrupts set the unloaded
tail; the congested receiver is busier and sleeps less). The receiver moved to fpga1 on S2 (Xeon Gold 5317, like
the sender): fpga1 flashed with nicmeas rev102 for the runs and back to rev110p after; `run_x.sh RX=fpga1` (receive
cores 15/17/19/21, aux 23, the measured flow's IRQ 13, load IRQs on 25..39; iperf destination `${RX_IP%.1}.99`);
switch `manifest_nmx11` (nicmeas-x = fpga4:p1 + fpga1:p1, senders rdma1:p2 + fpga2:p1), fpga4:p2 PTP grandmaster for
fpga1:p2. One 200-s run a condition (`--skip-s 10`): `20261125_204158_x_x11_unloaded_200`, `204849_x_x11_congested_200`,
`205453_x_x11_busy_l3m_200`. Unloaded: Host p50 / p99.9 / p99.99 / max 11.7 / 82.7 / 105.6 us / 2.67 ms, PCIe/DMA 10.3 /
26.7 / 54.7 / 220 us. Congested: 49.6 % lost, Host p99.9 / p99.99 170 / 187 us, PCIe/DMA p99.99 90 us, Switch 157.9 us,
NIC +16 ns. Busy: 0.04 % lost, Host p99.9 549 us, PCIe/DMA p50 / p99.9 / max 1.88 / 15.4 / 24 ms (memhog saturates the
receiver's NUMA node, where the NIC's DMA writes go). NIC 625 ns (602-659) unloaded and busy; Switch 1171 ns. The
unloaded Host tail has a ~80-us step at ~1e-3, probably C6 wake-up (S2's C6 exit latency 170 us, heavily used;
S5's receive cores only reach C1): not verified. Figure: `motiv_host_ccdf.py ... --exp motivation_x11` (same
options as above); the S5 version stays in `$SYNSUS_RESULTS/motivation/`.

**Busy host at line rate and at high load (2026-11-26 night; the author: the paper's setup has Server 1 sending at line
rate).** fpga1 back on nicmeas rev102 (23:43-00:07), switch `manifest_nmx11`, ptp4l by hand as before. Rate check
first (fpga1 on rev110p, iperf2 UDP 1472 B, one thread a flow, fpga4:p1 -> fpga1:p1): the sender reaches the wire's
line rate with 16 threads (97.8 Gb/s on the wire, ~0.6 Mpps a thread), S2's kernel takes at most ~51 Gb/s (from
~30 Gb/s on, frames drop in the card's receive queues before the host: few softirq cores, every mqnic vector on
NUMA node 1's 24 cores). The busy runs: the l3m busy run's settings (3 nmhost load flows, measured and load on one
core each side, memhog on the receiver's node-1 cores) plus `IPERF_HOSTS=replica-s4:enp202s0np0:fpga4_p1` (run_x.sh
now runs a host that is this host locally, `IPERF_CPUS` pins the clients) to S2's port (.99, dropped at IP), but
memhog OFF on the sender (with it 16 flows gave 74 Gb/s and 24 flows 76 Gb/s while S2's receive collapsed: 68 %
of the measured frames lost) and S2's load interrupts on 25..39 (on the measured flow's core 13, 65 % lost).
Runs: `20261126_001610_x_x11_busy_line_200` (16 x iperf, 90.6 Gb/s payload median = ~95 on the wire + nmhost's
load = the line rate; 801 measured frames lost of 9.52 M) and `20261126_002318_x_x11_busy_high_200` (4 x 7.5G =
28.0 Gb/s; 3016 lost). Parts (`--skip-s 10 --idle` the unloaded run): line rate Host p50 / p99.9 / max 40 us / 4.5 ms /
30 ms, PCIe/DMA p50 / p99.9 1.13 / 4.47 ms; NIC 667 (608-693): the measured frame waits inside the sender's NIC
behind host frames in 99.9 % of frames (p50 777, max 1472 ns, moved to PCIe/DMA), the receiver's +15 ns as in the
congested run; Switch +22 ns (1193). High load: Host 52 us / 2.5 ms, PCIe/DMA 1.95 / 5.06 ms, NIC queueing in 61 %
(max 261 ns), NIC 650 (602-689). **Fix found on the way**: a cross-host run took the sender card's relative -> PHC
offset from its own transmit side (median of CMAC tx - direct tap - C_TX), which holds only while nothing queues
inside the CMAC; at line rate it moved by 115 ns and every NIC transmit read 115 ns short (1.3 % below the idle
minimum). nm_host_parts.py now takes the idle run's sender offset when `--idle` is given (the offset is the same to
the ns across runs and hours: -702294714 on fpga4 on 11-25 and 11-26). Figures `$SYNSUS_RESULTS/motivation_x11_line/`
and `motivation_x11_high/` (same options as above); not in the paper yet.

Since 2026-11-26 the paper's Fig. 4 busy curve is the line-rate run (20261126_001610_x_x11_busy_line_200; figure from ~/synsus-results/motivation_x11_line).

**1024-B load frames (2026-11-26 morning; the 15 ns of the receive FIFO checked)**: the interface's rx FIFO is store-and-
forward (`rx_fifo`, FRAME_FIFO 1) and passes a stored frame on at 128 Gb/s; a frame arriving back to back behind a
longer one is stored before the longer one has left (1514 B out in 96 ns, a 1 KiB frame in in 84 ns) and waits the
difference (~12 ns + cycles). With load frames of the measured length the wait must vanish. Runs (S4 -> S2, as the
1514-B ones, iperf2 `IPERF_LEN=982` = 1024-B frames): congested 20261126_103203_x_x11_congested_1k_200 (38 % of the
measured flow lost, switch 161.3 us): rx sync -> if 101 p50 (1514-B load 115, idle 100), NIC 627 (idle 625, 1514-B load
641), nic_rx 344 = idle. Busy 103820_x_x11_busy_line_1k_200: the kernel reaches only ~63 Gb/s of 982-B datagrams with 16
threads (packet rate), so it is NOT at line rate: transmit queueing in 48 % of frames (max 202 ns), nic_rx 344 = idle,
NIC 641. Followed by the all-MTU set (measured frames 1514 B too): x11_{unloaded,congested,busy_line}_mtu_200.
All-MTU set (2026-11-26 late morning; measured frames 1514 B, load 1514 B; parts with --idle = the MTU unloaded run):
unloaded 20261126_104540_x_x11_unloaded_mtu_200: NIC 730 (709-762), Switch 1171, Host 11.8 / p99.9 20 us, PCIe/DMA
10.5 / 27.5 us. Congested 110902_x_x11_congested_mtu_b_200: NIC 732 (+2; nic_rx 385 vs 383: equal frame lengths, no
wait in the rx FIFO), Switch 157.9 us, 51.6 % lost. The first congested attempt (105232) had the receiver's PCIe/DMA at
p50 28 us / p99 1.7 ms for the whole run (a backlog on S2's measured queue, cause not found; the repeat 5 min later is
normal: 9.7 / 30 us): not used. Busy at line rate 105835_x_x11_busy_line_mtu_200 (iperf 88.3 Gb/s payload + nmhost's
load): NIC 756 (nic_tx pinned at the idle segment maxima 371 vs 347 median = the rule's lower bound; nic_rx 385 +2),
transmit queueing in 99.9 % (max 1430 ns, in PCIe/DMA), Switch 1195 (+24), PCIe/DMA p50 764 us / p99.9 4.0 ms. Figure
$SYNSUS_RESULTS/../motivation_x11_mtu/m_host_ccdf (~/synsus-results/motivation_x11_mtu).

Since 2026-11-26 (noon) the paper's Fig. 4 = the all-MTU set (unloaded 104540, congested 110902, busy 105835; figure ~/synsus-results/motivation_x11_mtu); Fig. 5 / Table 1 = hopvar 1400 B.
Busy at ~90 % of line rate (2026-11-26 noon, the author: approach the line rate, do not exceed it): MTU set, iperf2 16 x
4.5G (77.3 Gb/s payload = 80.8 on the wire) + nmhost's 3 load flows 7.4 + the measured 0.6 = ~89 Gb/s on fpga4 p1;
run 20261126_113508_x_x11_busy90_mtu_200: transmit queueing in 76 % of frames (p50 60 ns, p99 890, max 1427 ns, in
PCIe/DMA), NIC 751 (710-787; nic_tx 366, nic_rx 385), Switch 1175 (+4), Host p50 75 us / p99.9 5.9 ms, PCIe/DMA p50
1.13 ms / p99.9 4.5 ms; 0.18 % of the measured flow lost. Figure ~/synsus-results/motivation_x11_mtu90. (16 x 4.9G gave
84.1 Gb/s payload = ~96 %.)
**The median rule (2026-11-26, the author)**: `nm_host_parts.py --keep median` (now the default): a NIC segment that took
longer than its idle maximum queued; it keeps the idle MEDIAN of that segment in the NIC and the rest goes to PCIe/DMA
(the 2026-11-14 rule, `--keep max`, kept the idle maximum, so every queued stage sat at its upper end and the busy host's
NIC read ~20 ns high: 751 vs 730). npz `parts_qmed.npz`. Paper Fig. 4 since then = unloaded 104540, congested 110902,
busy 113508 (89 % of line rate), median rule: NIC 730 / 732 / 732 p50, 709-773 ns over all three; Switch 1171 / 157.9 us
/ 1175. Figure ~/synsus-results/motivation_x11_mtu90_qmed.
**Busy curve back to line rate (2026-11-26 afternoon, the author)**: under the median rule the line-rate run 105835 reads
NIC 731 (713-772; transmit queueing in 99.9 %, max 1455 ns, in PCIe/DMA), Switch 1195 (+24), Host p50 / p99.9 34.5 us /
4.9 ms, PCIe/DMA 764 us / 4.0 ms, 137 of 9.52 M measured frames lost (89 % run: 0.18 %). Paper Fig. 4 = unloaded 104540,
congested 110902, busy 105835, median rule (NIC 709-772 ns over all three); figure ~/synsus-results/motivation_x11_line_qmed.
**Unloaded at 1 Gb/s (2026-11-26 afternoon, the author: the text says 1 Gbps)**: 20261126_134438_x_x11_unloaded_mtu_1g_200
(PERIOD_NS 11300 + 0..2000 = 12.3 us mean, 16.26 M frames in 200 s = 1.00 Gb/s on the wire, 0 lost). Idle segment medians
equal the 0.6-Gb/s run's to the ns (receive max 163 vs 162), so the congested and busy parts do not change. Unloaded: Host
p50 / p99.9 / max 7.7 / 13.4 us / 2.27 ms, PCIe/DMA 8.5 / 22.5 / 123 us (faster than at 0.6 Gb/s: 11.8 / 20, 10.5 / 27.5),
NIC 730 (708-762), Switch 1172. Paper Fig. 4 = unloaded 134438, congested 110902, busy 105835, median rule against 134438
(npz parts_qmed1g.npz); NIC 708-772 ns; figure ~/synsus-results/motivation_x11_1g_qmed.
