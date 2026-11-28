#!/bin/bash
# run_fo.sh TAG RUNS [RATE] - Mu's leader fail-over (main-fo) for the SSR evaluation's failure comparison.
#
# Processes 1 (inet-p4lab-14, the first leader), 2 (gpu-01), 3 (gpu-02) as run_ol.sh; the leader proposes
# 960-B requests at RATE per second (default 100000, ~half of Mu's capacity) and fails 5 s into its run
# (MU_CRASH, main-fo's header: pause = Mu's own injection, the heartbeat thread paused; stop = SIGSTOP;
# kill = _exit); the survivor that takes over proposes on the same schedule. Each survivor prints a
# FAILOVER line, on its own clock: leader_us = it holds the leader's permissions - the last commit it saw
# as a follower (detection + permission switch), first_us = its first own commit - the same (the gap).
# The failure detector's constants pass through from the environment (MU_HB_MAX, MU_HB_SLEEP_US,
# MU_HB_FOLLOWER_US: leader-switch.hpp; unset = the released code's 50 / 1000 / 50000).
# MU_PERM_QUORUM=majority: the new leader waits for a majority of permission replies (released: all).
# MU_FAIL_TOLERATE=minority: a write fails only on errors from more than a minority (released: any error).
# MU_VICTIM=3: crash a follower instead (process 1 stays leader; own_gap_max_us = its longest stall).
# RUNS repetitions into $SSR_RESULTS/e5_failures/<stamp>_TAG/ (logs, meta.txt, failover.tsv).
# memcached (Mu's registry) is started on 177.2.2.1:9999 for the run and stopped after it.
set -u
TAG=$1 RUNS=$2 RATE=${3:-100000}
PAYLOAD=960 SECS=15 CRASH_AT=5
MU=$(cd "$(dirname "$0")" && pwd)
MB=$(realpath -m "$MU/../../build/mu")
BIN=$MB/mu/crash-consensus/demo/using_conan_fully/build/bin/main-fo
OUT=${SSR_RESULTS:-$HOME/ssr-results}/e5_failures/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
LIB=$MB/local/root/usr/lib/x86_64-linux-gnu
HOW=${MU_CRASH:-pause}
HB=""
for v in MU_HB_MAX MU_HB_SLEEP_US MU_HB_FOLLOWER_US MU_PERM_QUORUM MU_FAIL_TOLERATE MU_VICTIM; do [ -n "${!v:-}" ] && HB="$HB $v=${!v}"; done
ENV="export DORY_REGISTRY_IP=177.2.2.1:9999 LD_LIBRARY_PATH=$LIB MU_NPROCS=3 MU_CRASH=$HOW$HB"
cat > "$OUT/meta.txt" <<META
started  $(date -Iseconds)
command  run_fo.sh $TAG $RUNS $RATE
system   Mu b55b968 + bench/baselines/mu/mu.patch, main-fo; leader inet-p4lab-14 mlx5_1, followers gpu-01 / gpu-02
failure  MU_CRASH=$HOW at ${CRASH_AT} s of the leader's run; $RATE req/s of $PAYLOAD B
detector ${HB:- released constants (MU_HB_MAX 50, MU_HB_SLEEP_US 1000, MU_HB_FOLLOWER_US 50000)}
META
iv=$(python3 -c "print(1e9 / $RATE)")
echo -e "run\tnode\thow\tleader_us\tfirst_us\town_commits\terrors\tfollower_commits\town_gap_max_us\tvictim_commits" > "$OUT/failover.tsv"
source "$MU/env.sh"
# the previous run's memcached may still hold the port for a moment: a second one then fails to bind,
# and the processes registered with the dying one ("Failed to set to the store", 2026-10-27)
for i in $(seq 50); do (exec 3<>/dev/tcp/177.2.2.1/9999) 2>/dev/null || break; sleep 0.1; done
memcached -p 9999 -l 177.2.2.1 -U 0 & MPID=$!
trap 'kill $MPID 2>/dev/null; wait $MPID 2>/dev/null' EXIT
for i in $(seq 50); do (exec 3<>/dev/tcp/177.2.2.1/9999) 2>/dev/null && break; sleep 0.1; done
for r in $(seq 1 $RUNS); do
    printf 'flush_all\r\nquit\r\n' | timeout 3 bash -c 'exec 3<>/dev/tcp/177.2.2.1/9999; cat >&3; cat <&3' >/dev/null
    # the loop thread: core 12 on -14 (as main-ol), 13 on the GPU servers (12 takes NIC and RAID interrupts there)
    ssh -o BatchMode=yes inet-p4lab-gpu-01 "$ENV DORY_DEVICE=rocep66s0f1 MU_CORE=13; timeout -s KILL 40 $BIN 2 $PAYLOAD $iv $SECS $CRASH_AT" > "$OUT/node2_$r.log" 2>&1 & P2=$!
    ssh -o BatchMode=yes inet-p4lab-gpu-02 "$ENV DORY_DEVICE=mlx5_1 MU_CORE=13; timeout -s KILL 40 $BIN 3 $PAYLOAD $iv $SECS $CRASH_AT" > "$OUT/node3_$r.log" 2>&1 & P3=$!
    ( eval "$ENV DORY_DEVICE=mlx5_1"; timeout -s KILL 35 numactl --membind 0 "$BIN" 1 $PAYLOAD $iv $SECS $CRASH_AT > "$OUT/node1_$r.log" 2>&1 )
    wait $P2 $P3                                     # not memcached
    V=${MU_VICTIM:-1}
    vc=$(grep -h '^CRASH' "$OUT/node${V}_$r.log" | grep -o '[0-9]* own commits' | cut -d' ' -f1)
    for n in 1 2 3; do
        [ $n = $V ] && continue
        l=$(grep -h '^FAILOVER' "$OUT/node${n}_$r.log")
        f() { echo "$l" | grep -o "$1=[0-9.]*" | cut -d= -f2; }
        echo -e "$r\t$n\t$HOW\t$(f leader_us | grep . || echo nan)\t$(f first_us | grep . || echo nan)\t$(f own_commits)\t$(f errors)\t$(f follower_commits)\t$(f own_gap_max_us)\t${vc:-}" >> "$OUT/failover.tsv"
    done
    echo "run $r: $(grep -h '^FAILOVER\|^CRASH' $OUT/node*_$r.log | tr '\n' ' ' | cut -c1-400)"
done
echo "$OUT"
