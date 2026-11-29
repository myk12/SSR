# SW-Synsus: Synsus's protocol with the dataplane in software

The baseline that isolates what Synsus's hardware buys. Everything is Synsus's except
the dataplane:

| | Synsus | SW-Synsus |
|---|---|---|
| protocol | count acks, with the sender's sound set in the control frame | the same: prefix counts, witness = same sound set and equal row over it, quorum commits R at R+1's deadline, what is committed masked by the set compared under, sound set shrinks |
| frames | 64-B header + 960-B fragment in a 1-KiB frame (rev106+; 1984 B until rev105), 0x88B5, sent once to the broadcast address, replicated by the switch | the same bytes (`synsus_packet.vh`, byte 15 the sound set), also sent once to the broadcast address (`--unicast`: one copy per peer, for tests), except: the ack row has 16-bit counts (bytes 36..51; Synsus's are 8-bit, 36..43, at most 64 fragments a round, the FPGA's region) and the control frame's send time sits in reserved bytes 52..59. Up to 1024 fragments a round (`MAXF`; 2026-10-11, was Synsus's 64: at 1.4-ms rounds with 1.3-ms prop the payload window holds 299) |
| round clock | the Synsus card's PHC, read by the core | each ConnectX port's own PHC, PTP-synced by `ptp.sh`, read through `control/synsus_clock.h` (CLOCK_MONOTONIC_RAW fitted to it) |
| sender | `synsus_tx_engine`: control frame at tx_start, fragments paced until the cutoff | TX thread: the same instants, fragments accounted at line rate |
| receiver, decision | `synsus_rx_engine` + tracker + `synsus_core` in the FPGA | RX thread: a frame is judged at the time the thread polls it |
| NIC | Corundum on the AU200 | ConnectX-6 Dx, raw-packet QP (kernel bypass), flow-steered by MAC + ethertype |
| application | `synsus-bench`, zero-copy | the same open-loop Poisson load and SUMMARY keys, in-process rings |

So the comparison asks one question: **how short can the rounds be when a
thread keeps them?** A thread that is not running when it should is a late
control frame (TX), a late fragment or a missed deadline (RX), and so a halt,
exactly as a late frame is for Synsus. The hardware keeps time to the cycle and
never stalls; the host was measured stalling 20-35 us per run on pinned cores,
so SW-Synsus's rounds will have to cover that, or halt.

## Threads and cores

Four pinned threads per node (`--cores TX,RX,PROD,CONS`), all on the
ConnectX's NUMA node (0 on the lab Xeons), memory bound there (as synsus-bench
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
- **PROD / CONS**: the application, as in synsus-bench.

Synsus uses two host cores (producer, consumer); SW-Synsus four.

Two host effects found on the way, both fixed in SW-Synsus as they were in
synsus-bench, and both worth knowing for any software dataplane on these hosts:
automatic NUMA balancing's first scan, ~1 s after the start, stalled every
thread 170-200 us (memory is now bound to one node, which exempts it); and a
thread that exits unmaps its stack, whose TLB shootdown interrupts every other
core of the process (the producer now stays until the run ends). Each halted a
node at 500-us rounds over UDP before the fix; after it the worst RX poll gap
was 11-26 us.

## Timing (derived as synsusd's `derive_round` does)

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

    make                                   # bench/bin/sw-synsus, bench/bin/selfint (-libverbs)
    ./ptp.sh start                         # PTP over the RDMA ports (once; ./ptp.sh status)
    ./run.sh EXPERIMENT/TAG ROUND_NS [SECONDS] [LOAD% ...]

Since 2026-10-09 (testbed-fabric synsus-topo.yaml) SW-Synsus runs on the RDMA cards alone:
rdma2 / rdma1 / rdma4 (replica-s4 / S3 / S6, the cards' second port on
Tofino 19/0, 20/0, 17/0, the switch's `rdma` domain). Its clock is each
ConnectX port's own PHC (`--phc`), kept in step by `ptp.sh`'s ptp4l (S6 the
grandmaster, our own domain number and socket, no phc2sys); no FPGA card, synsusd
or Synsus bench is involved, so SW-Synsus and Synsus share no host resource but the cores.

`run.sh` starts the three nodes at one PHC instant per load point and writes
`$SYNSUS_RESULTS/EXPERIMENT/<stamp>_TAG/` (default `~/synsus-results`) (logs, sweep.tsv with Synsus's SUMMARY
columns, `<host>_<load>.hist` with the own-commit histogram (10-ns bins to 20 ms, sweep.sh's format),
meta.txt). Frames are 1 KiB since 2026-10-13 (Synsus's since rev106; `FRAME_BYTES` in swsynsus.c, page 1024 in
meta.txt); earlier runs used 2048-B frames. Needs per host: the port up with MTU >= 1010 (testbed-fabric
`host_setup --steps rdma`), `ptp.sh start`, root (raw-packet QP, mlockall). The
node table at the top of `run.sh` names hosts, RDMA devices, MACs and cores.

## selfint: the host's own load against its timing, without the protocol

`selfint.c` / `selfint.sh TAG [SECONDS] [LOAD% ...]` (the host
alone, without the protocol): two hosts (S3 and S6), each a pinned probe sender and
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
~6 GB/s out of DRAM on S3), `tx_port_ts` on the RDMA ports (`ptp.sh` sets
it: the default send stamp is taken before the port queue, PTP read the
bulk's queueing as path asymmetry, 1-3 us offsets), and every unpinned thread
off the pinned cores (the clock thread, preempted on a spinner's core inside
its seqlock write, stalled every clock reader for 0.7-3 ms; sw-synsus had the
same placement and is fixed the same way).

`--udp N` runs all nodes over UDP on 127.0.0.1: a test of the protocol logic
on one host before the NICs are cabled (round 500 us: all rounds committed on
three nodes, 2026-10-07), not a measurement.

## Recovery (2026-11-28)

Since 2026-11-28 a halt no longer ends a node's run. Until then SW-Synsus had no
control plane: one halted node ended the load point, and every point at 50 %
and above halted in every attempt. The cause was host noise, not the protocol
(below). The author's call: SW-Synsus gets Synsus's recovery, so that a stall
costs one node a short outage, as it would cost a Synsus node.

**What a node does** (`swsynsus.c`). A halt is a fail stop: TX sends nothing more,
RX drains the queue and judges nothing, and the producer keeps filling the ring
(a full ring rejects). RX keeps the halt record (the round, our row about it, the
set it was compared under), as synsusd does. A CTL thread, unpinned and off the four
cores, sends the node's status to the coordinator every 1 ms and at once after a
halt or a switch. It answers Prepare (a promise, only for a run above the one it
promised) and Start(run, E, members, decisions). It takes a Start only for the
run it promised, and only while E is at least 3 rounds ahead. TX and RX switch to
the new run at E, as `synsus_core`'s activation does:
- E−1 sends no payload and is never evaluated;
- E's control frames carry no ack;
- the sound set restarts as the members.

The running members keep committing until E−2. A Start that missed a member
leaves it in the old run: it finds no witnesses, halts, and the next attempt
brings it back.

**The coordinator** (`sw-synsus --coordinator N`, started by `run.sh` on its own
host for every point) follows `docs/recovery.md`:
- **Live rejoin.** While a quorum runs and some node is halted, it sends
  Prepare(run′) to all of them, then Start with E = the furthest round in the
  replies + the time since + `--margin-us` (500, synsusd's `join_margin_us`) + 3
  rounds.
- **Restart.** When nobody runs and a quorum is halted, it does the same, with
  the recovery rule (`verify/README.md`) over the halt records for the rounds
  after the last commit any member saw. It waits until every node is either
  halted or silent for 20 ms.
- **Decisions.** For each round in which a node sent fragments but did not
  commit, the decision says how many of them were committed: the vector of a
  member that committed the round, or the rule's. The bench counts these
  (`own_decided`); nothing else in it has state.

**What it leaves out** (enough for E1, where processes stay up and only stall,
and for the tests below; not a general SMR):
- the coordinator's own failure: one process, decisions in memory, no state
  file, no Paxos layer over run ids;
- FetchRounds of committed pages;
- the watchdog: here the NIC is driven by the process, so a dead host cannot
  leave a running dataplane behind;
- PTP readiness checks before a rejoin;
- the margin's backoff (off by default in synsusd too).

**Counted** (SUMMARY and run.sh's meta.txt "recovery" lines):
- `halts`, and `rejoins` (first commit after a halt);
- `outage_ms`: from the last commit before a halt to the first one after it,
  including a stall that came before the halt; still down at the end counts
  up to the end;
- `down_at_end` and `switches` (runs this node took part in switching to);
- `own_decided`, and `own_uncommitted` (sent, and neither committed nor
  decided committed).

The coordinator's `coord_<load>.log` has one line per attempt and a `COORD`
summary.

**Tested** (2026-11-28; logs in the session's scratchpad):
- **Loopback, `--udp 3`:** a 20 ms SIGSTOP of one node: the others never
  halted, and it was back. Two nodes stopped: a restart; the rule adopted node
  0's commit of the last round, and the round nobody committed was decided 0.
  SIGKILL of one node: the two others committed on without a halt.
- **The cluster (S4 / S3 / S6), 200-µs rounds, 30 %:** a ~50 ms SIGSTOP of
  S3: back 20 ms later. Its first three re-entries halted at their first
  evaluation, while its RX still judged fragments late after the stop.
  S6's DRM stall: halt, back 4.5 ms later, a second halt on the poll's next
  300-µs slice, back again.

**E1 with recovery** (2026-11-28, `e1_comparison/20261128_151110_swsynsus_e1_recovery`, Table 5 and Fig. 9 since
then; S4 / S3 / S6, 200-µs rounds, prop = ctrl_prop 100 µs, **FRAGS 380**, 60 s a point; replaces
`20261015_002305_swsynsus_e1`). FRAGS 380 is what one RX thread sustains: with the full window (591 a round), a
replica that came back sent its whole backlog at that rate, every receiver's hop passed prop, and from 70 % on the
cluster halted in storms; at 380, 110 % ran with no halt. Throughput: the log's rate as a replica delivers it.
Mean and P99.9: the worst node.

| load | Mops/s | mean µs | P99.9 µs | halts (S6; S4 / S3: 0) | outage ms |
|---|---|---|---|---|---|
| 10 % | 8.6 | 302 | 402 | 10 | 28.4 |
| 30 % | 25.7 | 302 | 402 | 8 | 22.2 |
| 50 % | 42.8 | 302 | 402 | 11 | 25.4 |
| 70 % | 59.9 | 303 | 1410 | 15 | 32.6 |
| 90 % | 77.0 | 305 | 2774 | 12 | 27.4 |
| 95 % | 81.3 | 309 | 3332 | 14 | 31.7 |
| 110 % | 85.5 | 4519 | 4632 | 10 | 21.0 |

In all, 80 halts in 74 outages over 7 min (11.4 a minute), 2.55 ms an outage on average, 0.045 % of S6's
time. The coordinator made only live rejoins: no restart, abort or failure. Prepare took 359 µs on average.
A superseded first try is in `archive/20261128_swsynsus_superseded`: the CTL thread's status every ~8 ms missed
halts, and FRAGS was 4096.

**Why SW-Synsus halts** (2026-11-28, measured with a spinning gap probe and ftrace).
The GPU servers run Linux 6.18 with `kernel.timer_migration = 1`, which hands
idle cores' global timers to busy cores, here SW-Synsus's spinning threads.
- **The DRM poll.** Every 10.24 s the kernel's display-connector poll
  (`output_poll_execute`, the BMC's VGA, mgag200) runs in a kworker on one of
  them for ~1.2 ms. Against a spinning thread it runs in four ~300 µs slices
  4 ms apart. In the 2026-10-15 run that core was S6's TX core (12).
- **Other work** lands the same way: conntrack `gc_worker` (11 ms once),
  writeback `wb_workfn` (up to 4 ms).
- **What does not help.** `timer_migration=0` does not keep the poll off the
  pinned cores: it stays on whichever core it last ran on.
- **The Xeons** (6.1, no timer migration) are clean: the worst gap was 63 µs
  on 14 cores of S4.

Separately, one RX thread takes ~105 ns a frame. At 80 % of the 591-fragment
round, its hop p99.9 reaches the 100-µs prop. That is SW-Synsus's real limit with
one receiver.

## Output

Per node: `EVENT` lines (halt / switch / back, with round and time) and `HALTED`
(how often, how often back, the time out, the last halt's reason, round, witness)
if it halted; TX: control frames,
fragments, the worst lateness of a control frame and when; RX: frames, the
worst gap between two polls and when, late control frames and fragments, ack
disagreements, commits; latency histograms (own commit latency, peers' total,
and the peers' requests in segments t1->t3 wait for TX, t3->t4 hop, t4->t5 to
the decision, t5->t6 to the application); one `SUMMARY` line with synsus-bench's
keys plus `halted halt_round_rel tx_late_max_us rx_gap_max_us ctrl_late
pay_late ack_disagree hop_max_us ctrl_hop_max_us tx_gap_max_us` and the recovery
keys (`halts rejoins outage_ms down_at_end switches own_decided own_uncommitted`).
`halted` is the last halt's reason (0: none).
