# Recovery: what the control plane does when the dataplane fails

The dataplane detects a failure within a round and fails stop (`fpga/docs/
count_ack.md` sections 10-12); this is what brings the cluster back. It is ssrd
(`ssrd.cpp`, the coordinator at the end of the Node class) and nothing else.

## The principle: the control plane can cost availability, never safety

The dataplane's quorum is the physical cluster's (N/2+1, not the membership's),
frames are fenced by run id, and the sound set only shrinks within a run. Two
configurations can therefore never both commit, whatever the control plane does:
a Prepare that reaches some nodes and not others, two coordinators at once, a
node that misses a Start - each costs at most a halt somewhere, and the node is
brought back on the next attempt. So starting runs needs no consensus of its
own: one coordinator, two phases, retries. The single decision that bears on
safety is the recovery rule for a round nobody committed, which is proven and
exhaustively checked (`verify/README.md`) - **and that decision is made like a
Paxos value, with run ids as ballots** (2026-10-08). The reconfiguration check
found that a simpler control plane (Decide to every node, then Prepare and
Start) applies two different decisions for one round after one crash and one
lost Prepare, for three reasons: a failed attempt's Prepare reboots a node and
erases the halt row the rule needs; the rule's outcome depends on who is
reachable, so a decision made twice can come out differently; and an
application that applies a decision before it is durable can be the only one
that saw it. Hence the two phases below and the state file
(`verify/README.md`, "Reconfiguration").

## Detection

- **In the stream.** ssrd maps the verdict ring read-only (`ssr_dev_map_observer`)
  and polls it every 100 us with its own cursor: commits, and the HALT / LEAVE /
  JOIN events. It knows its last committed round and its last event; GetStatus
  reports both, with the halt record's row and sets.
- **Between hosts.** Every heartbeat (`heartbeat_ms`, 10) each ssrd asks every
  peer for its status, with that as the deadline. A peer that does not answer is
  unreachable for this round of decisions; the dataplane has long since dropped
  it if it was a member (a round).
- **A host that died with its NIC running.** The watchdog: ssrd kicks every
  `watchdog_ms`/4 (5 ms: a kick every 1.25 ms); without kicks the core leaves at a boundary by itself.

## The coordinator

The lowest node id that is running, or, when none is, the lowest that answers.
Nothing happens before the first run was started by hand (ssrctl), and
`ssrctl stop` turns every coordinator off first.

- **Some nodes running: bring back.** A node that answers, has held its PTP
  offset within `ptp_max_offset_ns` for three samples, has its SSR port's carrier
  up, is not running, is not in the running nodes' sound set and is not held
  (`ssrctl leave`) is brought
  back: members = the sound set plus it. Per node, exponential backoff from 50 ms
  to 10 s, reset once it has stayed in for 10 s, so a bad link does not keep the
  cluster reconfiguring.
- **None running: restart.** With a quorum answering and stable, the stable
  nodes are prepared; from their replies, the rounds after the last one any of
  them committed (and after the decisions already in force), up to the last one
  any halted on, are decided by the recovery rule from their halt records: one
  candidate is adopted, none means nobody committed it (the log ends there),
  several mean it cannot be told - stay down. Start carries the decisions.

## The two phases

1. **Prepare(run', members, live)** to every member. `run'` is one above every
   run id any reachable node has seen; a node refuses a run id not above its
   own highest, and otherwise **promises** run' (on disk before it answers). A
   running member stays in (`live`: the config is only staged); any other is
   disabled, rebooted and enabled (its clock running, so its CUR_ROUND is
   live). The reply carries what the rule reads, kept by ssrd rather than read
   from the core so that this very reboot cannot erase it: the last commit,
   the last HALT record (round, row, the set compared under) and the decisions
   the node accepted last. **No effective round yet.**
2. **The decisions**, from the members' replies once every Prepare succeeded:
   the decisions of the highest run among the replies, as they are, then the
   rule for the rounds after them and after every last commit. Nodes without
   their state file (below) are left out, and the rest must be a majority. A
   node that stopped without a record (a NIC crash, a reboot: its last record
   is a commit or a join and its core is not running) may have voted on the
   round after it without a row: for that round, its `uninformed_round`, it is
   left out too, and the rest must again be a majority - or the coordinator
   stays down until a node that knows comes back (`verify/README.md`, "A
   crashed node that comes back"; found by F4 on the board). A bring-back
   only carries the decisions in force forward (it refuses to start if the
   rule found an open round).
3. **Start(run', E, decisions)** to every member. E is chosen only now: the
   furthest CUR_ROUND in the replies, plus the time since, plus
   `join_margin_us` (0.5 ms: the Start RPC), plus 3 rounds. Whatever Prepare cost (a reboot, a
   slow host), E can be this close, and a slow Prepare never invalidates it. A
   node takes a Start only for the run it promised last (a later Prepare
   overtakes an earlier attempt's Start), writes the decisions to disk, then
   activates. The driver refuses an E less than 3 rounds ahead (the round
   before E must open with the activation pending, so it carries no payload); a
   member that refuses, or whose Start comes too late, stays in the old run,
   halts, and is brought back next time.
4. **Applying.** A node's application applies the decisions (by round, from
   its own pages or a peer's through FetchRounds) once its node commits a round
   of run'. That commit had a quorum of run' as witnesses, each of which took
   the Start and so keeps the decisions; every later majority includes one, and
   the highest run's decisions it reports carry them forward.

**The state file** (`[cluster] state_dir`, default `/var/tmp/ssr`,
`ssrd.nodeN.state`, local disk; written to a temporary file, synced, renamed):
the promise, the last commit, the last HALT record, the accepted decisions and
whether they were applied, and the last record seen (kind, round). ssrd reads
it at start and replays the record stream's last 64 records, so a halt that
happened while no ssrd ran is kept too; if the replay does not reach the file's
last record (a reloaded driver, a rebooted host), what happened after it is
lost and the node is `no_state`. Without it a node does not know what it promised or accepted before; it
answers `no_state` and the coordinator leaves it out of decisions until it has
committed in a run it was started into. `ssrctl start` (by hand) begins a new
log: no decisions, kept halt records forgotten.

At E the running members switch to `run'` without stopping and the rejoiner
starts; nothing is lost but round E−1's payload slot.

## How fast (2026-10-08, E5)

A recovery is the dataplane's detection (the next evaluation: one or two
rounds) plus three rounds of RPCs - the coordinator's status poll, Prepare,
Start - plus `join_margin_us` for E. What it took to bring F1 (a NIC crash)
from 16.6 ms to about 1.1 ms, F4 (quorum lost) from 29.7 ms to about 1 ms:

- **The coordinator is woken by the record stream** (a node gone from the
  commit set, our own halt / leave / join), not only by its heartbeat
  (`heartbeat_ms` 1); the observer spins on ssrd's awake cores.
- **ssrd's cores are kept awake** (`ssrd_cores`, 4: ssrd keeps to the first
  four cores off the NIC's node and runs a SCHED_IDLE spinner on each). A core
  in C6 takes 170 us to wake, and every RPC wakes a thread at each end: a
  GetStatus took 0.4-0.7 ms, of which the work is 40 us. Nothing machine-wide is
  touched.
- **No thread per RPC**: the fan-outs use gRPC's asynchronous client (a new
  thread on a core whose spinner runs waits for the next tick, 3.8 ms).
- **The state file is one pwrite** over a file kept open: no fsync (the file
  must survive ssrd, not the host - a host that died is no_state anyway) and
  no rename; 10 us instead of 0.3-1.5 ms, twice on the path.
- **Start does not hold ssrd's lock while it waits for its run**, and the
  watchdog's kick thread is SCHED_FIFO (`watchdog_ms` 5).
- **The driver logs ACTIVATE at debug level**: the lab hosts' serial console
  at loglevel 7 took ~9 ms a line, on the critical path.
- **The SSR link's carrier is an ioctl** on a socket made in ssr_netns, checked
  at once after a halt; ptp4l outlives ssrd and is reused (an ssrd that comes
  back finds the clock locked: one good sample instead of three), runs 16 Syncs
  a second and steps an offset over 500 ns; while a node is not ready ssrd
  samples it at the Sync interval.
- **gRPC's reconnect backoff is 10-100 ms**, not ~1 s and growing: a restarted
  peer is heard at once.
- `join_margin_us` 500: the Start arrives 0.2-0.4 ms after it is sent.

## State transfer

The rejoiner's dataplane takes part from E. Its application is missing the
rounds between its last commit and E−2: `FetchRounds(from, to)` returns them -
records and committed pages - from a peer's rings while they are still there
(the payload ring holds 2^pay_depth_log2 rounds: 4 ms at 8 us rounds). Older
history is the application's own snapshot. The benchmark has no state; it checks
continuity.

## Operating it

    ssrctl status          last commit, last event, running / held / watchdog-fenced, the halt row,
                           the kept halt record and the accepted decisions
    ssrctl leave N         hold node N and stop it at a boundary (a planned leave)
    ssrctl rejoin N        release it: the coordinator brings it back
    ssrctl auto on|off     the coordinators
    ssrctl stop            coordinators off, then every node leaves

ssr.cfg `[cluster]`: `watchdog_ms` (50, 0 = off), `heartbeat_ms` (10),
`join_margin_us` (500), `ptp_max_offset_ns` (the stability bound), `state_dir`
(/var/tmp/ssr), `ssrd_cores` (4). `watchdog_ms` 5, `heartbeat_ms` 1.
