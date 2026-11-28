# Mu (OSDI'20, github.com/LPD-EPFL/mu) on the SSR testbed's RDMA hosts

Mu's own code and benchmarks (crash-consensus, demo/using_conan_fully: `main-st`
throughput, `main-st-lat` latency), unchanged in protocol. Hosts: process 1 (the
leader) inet-p4lab-14 mlx5_1, 2 inet-p4lab-gpu-01 rocep66s0f1, 3 inet-p4lab-gpu-02
mlx5_1 (ssr-topo.yaml rdma2/3/4, 177.2.N.1); the registry is memcached on
177.2.2.1:9999, run on -14.

## What was changed in Mu (`mu.patch`, against b55b968; `fetch.sh` clones and applies it)

* RoCE: Mu addresses its RC QPs by LID (InfiniBand); the testbed is Ethernet.
  The port binding accepts an Ethernet port and picks its RoCE v2 IPv4 GID
  (DORY_GID_INDEX overrides), the exchanged connection info carries the GID, and
  RTR sets a GRH (is_global, dgid, sgid_index, hop_limit 64) on Ethernet.
* Device: DORY_DEVICE names the RDMA device (Mu takes the last one listed, which
  is a down port on the GPU servers).
* `main-fo` (demo, added) + `Consensus::amILeader()` (an accessor) + the failure detector's
  constants from the environment (`MU_HB_MAX` score cap, `MU_HB_SLEEP_US` heartbeat loop sleep,
  `MU_HB_FOLLOWER_US` a non-leader's extra sleep; unset = the released 50 / 1000 / 50000):
  leader fail-over, `./run_fo.sh` (2026-10-27). The released code reads the leader's counter
  every ~51 ms at a follower, so with the cap of 50 it detects a failure after seconds; the
  paper (5.1) gives a cap of 15 and no read period. Mu's own injection (the `/tmp/fifo-1`
  pause, the paper's 7.3) stops only the heartbeat thread: the paused leader still grants
  permissions. Against a real failure (SIGSTOP of the process, or its exit) the released code
  never elects a new leader, for three reasons, each fixed behind a switch (unset = released):
  `MU_PERM_QUORUM=majority`: `waitForApprovalStep1/2` (leader-switch.hpp) wait for EVERY other
  replica's permission reply, the failed leader's included (the paper's 4.2: a majority);
  `MU_FAIL_TOLERATE=minority`: (a) `catchFUO`'s read (slow-path.hpp) waits for every reply
  ("but tolerate failures": it does not, it spins until the leader changes), now a majority - 1
  as its other reads; (b) the fast path fails a request on any replica's error completion and on
  a post to a full send queue (a crashed peer never acks), so every later request failed; now a
  replica that errs is skipped from then on and a request fails only past a minority (the
  paper's confirmed-followers set; sticky, Mu has no rejoin).
* `MU_PROBE=1` (main-ol, 2026-10-27): the leader's own requests split into queue / slot / post / wait /
  commit / return from TSC stamps in propose()'s fast path (`dory::probe_ts`, crash-consensus.hpp), one
  `PROBE part=...` line each; off, one predictable branch (10 %: 5.56 us without, 5.62 with).
* `MU_LOG_GIB` (2026-10-27): the log's size on every replica (default the released 2 GiB). The released leader
  never reaches the recycling check while it stays on the fast path (propose()'s first branch returns before it), so
  a run must end before the log is full (run_ol.sh cuts a point to 70 % of it); E14's hour is 40 runs at 24 GiB.
  main-ol `MU_SERIES=FILE`: the leader's own requests per ms (committed / rejected) and a `SCHEDULE t0_raw_ns=` line;
  run_ol.sh `SERIES=1` writes them with (raw, PHC) pairs from scripts/raw_phc_pairs.py (root: the PHC).
* `main-ol` (demo, added): Mu driven open loop for the SSR evaluation (E1), see its
  header; `./run_ol.sh` runs the load ladder.
* Build only: gcc 10 profiles (were gcc 7), two missing includes, -Wnoexcept
  dropped from the warning set (warnings are errors).

## Build and run (user-local: no system package is installed)

```sh
./fetch.sh               # upstream b55b968 + mu.patch into bench/build/mu/mu
source env.sh            # conan 1.66 in bench/build/mu/local/venv, cache local/conanhome, memcached,
                         # libmemcached, numactl unpacked from Debian 11 .debs into local/root
cd ../../build/mu/mu && make CONAN_PROFILE=$PWD/conan/profiles/gcc-release.profile CC=gcc CXX=g++ crash-consensus
cd crash-consensus/demo && ./using_conan_fully/build.sh gcc-release
memcached -p 9999 -l 177.2.2.1 -U 0 &          # on -14
./run_st.sh main-st-lat 64 1 TAG         # -> bench/build/mu/results/TAG/dump-st-64-1.txt (ns per proposal)
./run_st.sh main-st 64 8 TAG             # -> "Replicated N commands ... in T ns" in node1.log
```

Built on -14 (Debian 11); the binaries run on the GPU servers (Debian 13) with
LD_LIBRARY_PATH=bench/build/mu/local/root/usr/lib/x86_64-linux-gnu (env.sh).
