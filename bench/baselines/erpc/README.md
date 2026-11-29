# eRPC's Raft (baseline, 2026-10-21)

eRPC (Kalia et al., NSDI'19) over RoCE on the ConnectX-6 Dx ports (synsus-topo.yaml rdma1-4), running its own
replicated key-value store `apps/smr`: willemt/raft with eRPC as the transport, as in the eRPC paper's SMR
experiment. The leader keeps ONE entry in flight: a request enters Raft, the leader busy-waits until it is
committed, then takes the next (upstream's design, kept).

## What erpc.patch changes (upstream de83dab3)

- `ERPC_GID_INDEX` (environment) picks the RoCE GID; our ports' IPv4 RoCE v2 GID is index 3 (the one Mu uses),
  upstream's fixed 1 is the link-local one.
- Requests are 960 B (8-B key + 952-B value), as for every system of the comparison (15 64-B commands).
- An open-loop source in the leader (`--ol_rate` > 0), as Mu's main-ol: Poisson arrivals for `--ol_seconds`
  after `--ol_leadin_ms`, a queue of `--ol_queue` (256) that rejects when full, latency from the scheduled time
  to the commit at the leader. Output: a SUMMARY line and `--ol_out`.hist (10-ns bins to 20 ms, the format of
  every other system's histogram). Every process exits 3 s after the schedule ends.
- `--phy_port` (eRPC counts active ports only: on the GPU servers the lab's NCCL port mlx5_0 is port 0, ours 1),
  `--core` (the worker on the host's clean core, as every system's bench), `--election_ms` (a shorter election
  timeout for the replica meant to lead, so that the request source sits where the run expects it).

- Any number of Raft servers (2026-10-23): upstream asserted an odd count (apps/smr/smr.cc), so N = 4 aborted at
  start (`terminate ... Error`); willemt/raft's majority is n / 2 + 1 for any n (`raft_votes_is_majority`), so four
  servers are a cluster of four with a majority of three, as Mu's N = 4.

## Build (per host, Linux 6.1 / Debian 12 packages: ibverbs, mlx5dv, gflags, numa)

    bench/baselines/erpc/fetch.sh
    cd bench/build/erpc/eRPC && cmake . -DTRANSPORT=infiniband -DROCE=on -DPERF=ON -DLOG_LEVEL=warn && make -j8 smr

Needs 2-MB hugepages on the NIC's NUMA node (~1.5 GB a process). Smoke test 2026-10-21, three processes on S4
sharing mlx5_1: 50 k req/s, p50 7.3 us; 100 k req/s near saturation on one host. Not yet run across hosts (the GPU
servers, rdma3/rdma4, were down that night).
