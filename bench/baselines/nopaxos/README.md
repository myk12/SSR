# NOPaxos

The NOPaxos baseline of Synsus's comparison (E1): the
original UW NOPaxos (`bench/build/nopaxos/NOPaxos` after `fetch.sh`, kernel UDP + libevent), its ordered
multicast sequenced by the Tofino (testbed-fabric `software/switch/tofino/p4src/nopaxos_tofino.p4`),
on the same switch and Corundum cards as Synsus, measured open loop like Synsus.

Host dependencies (Debian/Ubuntu, apt): `./setenv_nopaxos.sh`.
`cluster.conf` is the cluster; `sequencer.conf` is for the end-host
sequencer, unused with the Tofino sequencer.

## Setup (2026-10-15: the comparison's hosts and admission policy)

Since 2026-10-15 NOPaxos runs on Synsus's own three hosts and cards: replicas on the p1 ports of fpga2 / fpga3 /
fpga1 (replica-s1 / S3 / S2, Synsus's nodes 0 / 1 / 2), clients on their p2 ports; the switch section is
testbed-fabric `synsus-topo.yaml`'s `nopaxos` (`ops.tofino_setup --topo synsus-topo.yaml --p4-prog nopaxos_tofino --mode
ports,nopaxos_flat`; `apply_nopaxos_flat.py` reads synsus-topo's `endpoint:` too). Requests are 960 B (15 64-B
commands, every system's request size), and a client host holds at most 256 requests, waiting or outstanding
(`openloop -Q`, `QUEUE`): a request that finds them full is rejected, as in every other asynchronous system of
the comparison. `replicas.sh start` now also puts the group address on each replica's p1 and the clients'
permanent neighbour for it (they were set by hand and lost whenever the namespaces were rebuilt). openloop's
histogram is in 10-ns bins with a `# over N max M n K` line, the other benches' format. Replica core: the
host's first bench core (31 / 39 / 31), clients the next two.

The section below is the 2026-10-07 setup (S4 / S5 / S6, testbed-fabric's topo.yaml names).

## Setup (2026-10-07)

- **Replicas**: fpga5 / fpga7 / fpga8 (replica-s4 / S5 / S6), the p1 port
  of each, one pinned core each. **Clients**: one `bench/openloop` per replica host on
  the same card's p2 port (in the p1 namespace the group address must be local for
  the replica to bind it, and a client there would deliver its requests to itself).
- **Switch**: program `nopaxos_tofino`, then
  `python3 -m ops.tofino_setup --p4-prog nopaxos_tofino --mode ports,nopaxos_flat`
  (testbed-fabric `software/switch/tofino/bfrt/experiments/apply_nopaxos_flat.py`, topo.yaml's `nopaxos` section): every
  server port in one leaf (one switch hop, as Synsus's frames), a multicast group of the
  replicas' ports, one sequencer entry per client port, and the sequence register
  cleared. `replicas.sh start` runs that mode itself before every start: the
  program writes a fixed session id, so replicas restarted against a register that
  kept counting see only gaps and commit nothing.
- **Hosts**: group address 177.0.0.255/32 on each replica's p1, a static neighbour for
  it on each client's p2; every replica NIC delivers into ONE receive queue (RSS
  indirection all to queue 0, set by `replicas.sh start`): with 32-48 queues the three
  clients' requests were spread over cores, reached the replicas out of sequence and
  all three crashed at once. The GPU servers lack two libraries of the binaries
  (`bench/build/nopaxos/compat-lib`, copies from S4, used through LD_LIBRARY_PATH); root cannot read
  the NFS tree, so the binaries run from /var/tmp/$USER/nopaxos.

## What was changed in NOPaxos (the protocol is not)

| change | file | why |
|---|---|---|
| the sequence number the Tofino sequencer writes is big-endian: converted to host order (`TOFINO_SEQ_ENDIAN_FIX`, on by default) | Makefile, lib/udptransport.cc, sequencer/sequencer.cc | the Tofino sequencer writes it in network byte order; converting it on the host is simpler than in the P4 program |
| busy polling: sockets drained by `recvmmsg`, `SO_BUSY_POLL` + `SO_PREFER_BUSY_POLL`, `Run()` spins on `Poll()` (env `NOPAXOS_BUSY_POLL=1`, replicas only) | lib/udptransport.{h,cc} | no interrupt and no wake-up between a packet and its processing: one-request latency 71-77 -> 32-37 us |
| epoll mode drains a socket per wake-up (was one datagram per epoll round) | lib/udptransport.cc | fewer wake-ups |
| `SO_RCVBUFFORCE` / `SO_SNDBUFFORCE` for the 10 MB buffers | lib/udptransport.cc | `SO_RCVBUF` is capped by rmem_max (~208 KiB); bursts overflowed it, drops became gaps, a view change stalled the cluster |
| sync interval from env `NOPAXOS_SYNC_MS` (default the original 1000; we run 10) | nopaxos/replica.h | followers execute a whole interval's ops at its sync point: a 1 s interval stalled every replica 3-7 ms once a second (p99.9 3.6 ms at 60k req/s -> ~0.1 ms) |
| the client's reply parse buffers `thread_local` | nopaxos/client.cc | a function-static shared by threads (openloop runs one transport per thread) |
| `bench/openloop`: open-loop Poisson clients, a pool of client objects per thread, latency from the scheduled arrival, synsus-bench's SUMMARY line | bench/openloop.cc, bench/Rules.mk | bench/client is closed loop (coordinated omission) and single-threaded |

## Running

    replicas.sh start|stop|status       # BUSY=1 SYNC_MS=10 by default
    openloop_point.sh RATE_PER_HOST SECONDS OUTDIR
    sweep.sh CAPACITY_TOTAL [SECONDS] [LOAD% ...]

`BYTES=1344 TAG=nopaxos_batch sweep.sh 125000 20` runs Synsus's E1 ladder (10..90, 99, 110 % of 125k requests/s over
the three clients, 21 x 64-B commands a request: 1344 B, the most a 1500-B MTU takes
unfragmented, the datagram is 1454 B) and writes `~/synsus-results/e1_comparison/<stamp>_nopaxos_batch/`
(Synsus's sweep.tsv columns), so `e1_plot.py --system Synsus=synsus --system NOPaxos=nopaxos_batch
--xlog --log` draws both. Without BYTES a request is one 64-B command (capacity 160k).

## Results

- **A point must stay below 10 M requests (found 2026-10-23)**: NOPaxos's log (common/log.cc, upstream) reserves
  10,000,000 entries; the next Append reallocates the vector and copies every entry (each with its 960-B request)
  on every replica at about the same moment, a stall of seconds: requests are lost, the replicas fall into gap
  agreement and state transfers (114048-fragment StateTransferReply) and never recover (each client's queue of 256
  stays full, ~11k req/s a client from then on, 1e5 resends). The 2026-10-21 (120 s) and 2026-10-22 (300 s) E1
  runs broke exactly there (first resend after 10.0-10.7 M requests at every load from 30 %); the 2026-10-15 run
  (20 s points, at most 3.6 M) is valid. sweep.sh restarts the replicas every point: keep SECONDS x rate < 10 M.
- 2026-10-15 (`e1_comparison/<stamp>_nopaxos_e1`, S1 / S3 / S2, 960-B requests, queue 256): capacity
  ~182k requests/s over the three clients (2.7 Mops/s of 64-B commands; 210k offered commits 182.5k). The
  ladder is 10-90, 95, 110 % of 182k.
- **2026-11-28, the paper's E1 run** (`e1_comparison/20261128_140836_nopaxos_e1`, replaces 2026-10-15's in
  e1_table.py and figs_e1_cmp.sh): hosts in the plain state like the other systems' E1 runs, 40 s a point. A first
  try at 182k (`20261128_135422_nopaxos_e1`) was saturated at 90 % (p50 3.6 ms) and lost committing at 110 % (a state
  transfer over protobuf's 2 GB limit): capacity is now ~162k requests/s (2.4 Mops/s). At 162k: committed 0.24 / 0.73
  / 1.21 / 1.70 / 2.18 / 2.30 Mops/s at 10 / 30 / 50 / 70 / 90 / 95 %, worst-node p50 32 / 33 / 38 / 44 / 55 / 61 us,
  p99.9 1.2 / 7.9 / 10.4 / 11.7 / 12.2 / 12.5 ms (the 10-ms sync's stalls), max 5-15 ms; 110 % runs through at 2.49
  Mops/s with the clients ~1.5 ms behind schedule (sweep_points: saturated; the table says so), p50 4.3 ms.


- Capacity ~150-170k requests/s (64-B requests) over the three clients: 150k holds
  (p50 72 / p99 240 us), 180k queues without bound. The replica's time is the kernel's
  UDP path (system calls, NAPI, skbs, copies); a replica is single-threaded by design.
- E1 run 2026-10-07 21:41 (`e1_comparison/20261007_214134_nopaxos`): p50 33-38 us at
  10 %, 73-90 us at 90 %; p99.9 0.1 ms -> 6.4 ms and max 0.9 -> 8.2 ms from 10 to 90 %;
  at 99 / 110 % latency queues to 0.6 / 2.8 s.
- Batched, the E1 series (2026-10-07 21:59, `e1_comparison/20261007_215953_nopaxos_batch`):
  21 commands a request, capacity 125k requests/s = 2.6 Mops/s; p50 37 us at 10 %, 74 us
  at 90 %, 93 us at 99 %; worst-node p99.9 0.16 -> 12 ms and max 2.7 -> 14 ms from 10 to 90 %.
  ~70x below Synsus's command rate.
