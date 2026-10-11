# SW-SSR: SSR's protocol with the dataplane in software

The baseline that isolates what SSR's hardware buys. Everything is SSR's except
the dataplane:

| | SSR | SW-SSR |
|---|---|---|
| protocol | count acks, with the sender's sound set in the control frame | the same: prefix counts, witness = same sound set and equal row over it, quorum commits R at R+1's deadline, what is committed masked by the set compared under, sound set shrinks |
| frames | 64-B header + 1984-B fragment, 0x88B5, sent once to the broadcast address, replicated by the switch | the same bytes (`ssr_packet.vh`, byte 15 the sound set), also sent once to the broadcast address (`--unicast`: one copy per peer, for tests), except: the ack row has 16-bit counts (bytes 36..51; SSR's are 8-bit, 36..43, at most 64 fragments a round, the FPGA's region) and the control frame's send time sits in reserved bytes 52..59. Up to 1024 fragments a round (`MAXF`; 2026-10-11, was SSR's 64: at 1.4-ms rounds with 1.3-ms prop the payload window holds 299) |
| round clock | the SSR card's PHC, read by the core | the same PHC, read through `control/ssr_clock.h` (CLOCK_MONOTONIC_RAW fitted to it) |
| sender | `ssr_tx_engine`: control frame at tx_start, fragments paced until the cutoff | TX thread: the same instants, fragments accounted at line rate |
| receiver, decision | `ssr_rx_engine` + tracker + `ssr_core` in the FPGA | RX thread: a frame is judged at the time the thread polls it |
| NIC | Corundum on the AU200 | ConnectX-6 Dx, raw-packet QP (kernel bypass), flow-steered by MAC + ethertype |
| application | `ssr-bench`, zero-copy | the same open-loop Poisson load and SUMMARY keys, in-process rings |

So the comparison asks one question: **how short can the rounds be when a
thread keeps them?** A thread that is not running when it should is a late
control frame (TX), a late fragment or a missed deadline (RX), and so a halt,
exactly as a late frame is for SSR. The hardware keeps time to the cycle and
never stalls; the host was measured stalling 20-35 us per run on pinned cores,
so SW-SSR's rounds will have to cover that, or halt.

## Threads and cores

Four pinned threads per node (`--cores TX,RX,PROD,CONS`), all on the
ConnectX's NUMA node (0 on the lab Xeons), memory bound there (as ssr-bench
does, against NUMA balancing):

- **TX**: at boundary + `tx_start` waits until RX has opened the round (so
  the counts of R-1 are final), sends the control frame (ack = its row about
  R-1) to every peer, then admits fragments from the proposal ring while their
  start, accounted at line rate (N-1 copies back to back), is within the
  cutoff.
- **RX**: polls the receive CQ, stamps the batch with the PHC time, opens the
  rounds the clock has reached, then judges every frame: payload counts only in
  the round it was sent for, as a prefix per peer; a control frame of R counts
  only within R's deadline and is a witness for R-1 if its ack equals our row.
  At R+1's deadline it commits R (quorum) or halts.
- **PROD / CONS**: the application, as in ssr-bench.

SSR uses two host cores (producer, consumer); SW-SSR four.

Two host effects found on the way, both fixed in SW-SSR as they were in
ssr-bench, and both worth knowing for any software dataplane on these hosts:
automatic NUMA balancing's first scan, ~1 s after the start, stalled every
thread 170-200 us (memory is now bound to one node, which exempts it); and a
thread that exits unmaps its stack, whose TLB shootdown interrupts every other
core of the process (the producer now stays until the run ends). Each halted a
node at 500-us rounds over UDP before the fix; after it the worst RX poll gap
was 11-26 us.

## Timing (derived as ssrd's `derive_round` does)

```
pay_start = tx_start + (N-1) t_ctrl
deadline  = tx_start + (N-1) t_ctrl + guard + ctrl_prop
cutoff    = T - (N-1) t_frame - prop - guard        (latest start of a fragment)
capacity  = floor((cutoff - pay_start) / ((N-1) t_frame)) + 1, at most --frags (<= MAXF = 1024)
```

The proposal ring (`--ring-log2`, run.sh's RING_LOG2, default 8) must hold two rounds' fragments,
or it caps the load below the round's capacity.

`prop` and `ctrl_prop` are the hop as the RX thread sees it, polling included;
`guard` the clock offset plus the mapping error. The output prints the hop
histograms (`t3->t4 hop (poll)`, `control frame hop`) to set them from.

## Running

    make                                   # bench/bin/sw-ssr, bench/bin/selfint (-libverbs)
    ./ptp.sh start                         # PTP over the RDMA ports (once; ./ptp.sh status)
    ./run.sh EXPERIMENT/TAG ROUND_NS [SECONDS] [LOAD% ...]

Since 2026-10-09 (ncs-fabric ssr-topo.yaml) SW-SSR runs on the RDMA cards alone:
rdma2 / rdma1 / rdma4 (inet-p4lab-14 / -13 / gpu-02, the cards' second port on
Tofino 18/0, 17/0, 20/0, the switch's `rdma` domain). Its clock is each
ConnectX port's own PHC (`--phc`), kept in step by `ptp.sh`'s ptp4l (gpu-02 the
grandmaster, our own domain number and socket, no phc2sys); no FPGA card, ssrd
or SSR bench is involved, so SW-SSR and SSR share no host resource but the cores.

`run.sh` starts the three nodes at one PHC instant per load point and writes
`$SSR_RESULTS/EXPERIMENT/<stamp>_TAG/` (default `~/ssr-results`) (logs, sweep.tsv with SSR's SUMMARY
columns, meta.txt). Needs per host: the port up with MTU >= 2034 (ncs-fabric
`host_setup --steps rdma`), `ptp.sh start`, root (raw-packet QP, mlockall). The
node table at the top of `run.sh` names hosts, RDMA devices, MACs and cores.

## selfint: the host's own load against its timing, without the protocol

`selfint.c` / `selfint.sh TAG [SECONDS] [LOAD% ...]` (the host
alone, without the protocol): two hosts (-13 and gpu-02), each a pinned probe sender and
receiver (a 64-B probe every 20 us, both ways) next to bulk lanes that send and
receive 2048-B frames at LOAD % of 100 Gb/s both ways and copy every payload
out of / into application buffers. Every probe splits into host TX, NIC TX,
network and host RX on the PHCs; output per receiving host, `<host>_<load>.log`
(10 ns histograms of the parts, of the two spin loops' periods, of host RX split into
"thread not polling" / "completion not there", of the PHC read window and the
mapping error; LATE / LOST / GAP lines with PHC times; SUMMARY), plus `ptp_<load>.txt` (the slave's offsets
during the point). `EXTRA="--app-mib 2"` makes the buffers cache-resident (runs: `selfint.sh dram 1200 10 30 50 70 90`; the cache control `selfint.sh cache 30 20 40 60 80 100` with it).
Plots: `bench/scripts/s1_selfint_plot.py RUN` (the latency CCDF) and `s1_metrics.py RUN`
(bound violations per second; the other measures as a table). Three things it took
to measure the host and not the tool: four bulk lanes (one core copies only
~6 GB/s out of DRAM on -13), `tx_port_ts` on the RDMA ports (`ptp.sh` sets
it: the default send stamp is taken before the port queue, PTP read the
bulk's queueing as path asymmetry, 1-3 us offsets), and every unpinned thread
off the pinned cores (the clock thread, preempted on a spinner's core inside
its seqlock write, stalled every clock reader for 0.7-3 ms; sw-ssr had the
same placement and is fixed the same way).

`--udp N` runs all nodes over UDP on 127.0.0.1: a test of the protocol logic
on one host before the NICs are cabled (round 500 us: all rounds committed on
three nodes, 2026-10-07), not a measurement.

## Output

Per node: `HALTED` (reason, round, witness) if it halted; TX: control frames,
fragments, the worst lateness of a control frame and when; RX: frames, the
worst gap between two polls and when, late control frames and fragments, ack
disagreements, commits; latency histograms (own commit latency, peers' total,
and the peers' requests in segments t1->t3 wait for TX, t3->t4 hop, t4->t5 to
the decision, t5->t6 to the application); one `SUMMARY` line with ssr-bench's
keys plus `halted halt_round_rel tx_late_max_us rx_gap_max_us ctrl_late
pay_late ack_disagree hop_max_us ctrl_hop_max_us`.
