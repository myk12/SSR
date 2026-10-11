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
