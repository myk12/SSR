#!/bin/bash
# run_ol.sh TAG SECONDS CAPACITY LOAD% ... - Mu under an open-loop load (main-ol)
# for the SSR evaluation's E1: the same ladder and output as SSR's and
# Waverunner's sweeps. Process 1 (the leader) inet-p4lab-14 mlx5_1, 2
# inet-p4lab-gpu-01 rocep66s0f1, 3 inet-p4lab-gpu-02 mlx5_1; registry
# memcached on 177.2.2.1:9999 (running on -14, flushed before every point).
# SPREAD (default 0): 0 = only the leader proposes, CAPACITY x LOAD% requests/s
# (Mu's own setting, the one the SSR paper compares against; one row, the
# leader's); 1 = every process proposes CAPACITY x LOAD% / N, the followers
# forwarding to the leader over RDMA (main-ol's header), each reporting its own
# requests' latency to the leader's reply, one row a process.
# FULL (default reject): a request finding its queue full (256) is rejected and
# counted (reject) or the schedule waits (wait) - main-ol's MU_FULL.
# A point offers LOAD% of CAPACITY requests/s of PAYLOAD bytes (default 1984:
# SSR's request, 31 64-B commands) for SECONDS, cut so that the run fits Mu's
# 2 GiB log (1.4 GiB / (payload + 64) requests, as main-st sizes its runs).
# Output: $SSR_RESULTS/e1_comparison/<stamp>_TAG/ ($SSR_RESULTS: SSR's results directory, default ~/ssr-results)
# with meta.txt, node logs and sweep.tsv in ssr-bench's columns.
# KV=1 (2026-11-03, docs/kvstore.md): SSR's key-value store (main-ol MU_KV=1, PAYLOAD 960): CAPACITY is then in 64-B
# COMMANDS/s and LOAD% of it is offered as YCSB commands, batched into pieces under the piece budget
# (KV_PIECE_RATE, default 158 k = 90 % of the 176 k pieces/s Mu commits in KV mode, the budget sweep's best (docs/kvstore.md 7c), 2026-11-04: the leader also copies each entry to the store; E1 measured 210 k plain requests/s); KV_PARTS (8) / KV_KEYS (10000000) / KV_ZIPF
# (0.99) / KV_READ (50); every replica applies (the followers' KVSUMMARY waited for); per point also
# <host>_<load>.kvhist (the leader's commands) and .digest, and kv_sweep.tsv (scripts/kv_tsv.py).
set -u
TAG=$1 SECS=$2 CAP=$3; shift 3
PAYLOAD=${PAYLOAD:-1984}
# N (default 3): replicas; N = 4 adds process 4 on inet-p4lab-13 mlx5_1 (rdma1), the last RDMA card
# (2026-10-14, the scalability runs; main-ol takes the count from MU_NPROCS). EXP: the experiment
# directory (default e1_comparison).
N=${N:-3} EXP=${EXP:-e1_comparison}
MU=$(cd "$(dirname "$0")" && pwd)
MB=$(realpath -m "$MU/../../build/mu")      # Mu's products: bench/build/mu
BIN=$MB/mu/crash-consensus/demo/using_conan_fully/build/bin/main-ol
RES=${SSR_RESULTS:-$HOME/ssr-results}/$EXP
OUT=$RES/$(date +%Y%m%d_%H%M%S)_$TAG
RUN=$MB/results/$(basename "$OUT")          # the followers' logs (raw follower logs, kept here; the run itself in $SSR_RESULTS)
mkdir -p "$OUT" "$RUN"
LIB=$MB/local/root/usr/lib/x86_64-linux-gnu
SPREAD=${SPREAD:-0} FULL=${FULL:-reject}
# MU_LOG_GIB (2026-10-27, the incast runs): Mu's log size on every replica (default the released 2 GiB); a point is
# cut to fit 70 % of it (the released leader never recycles on its fast path). SERIES=1: the leader's per-ms series
# (main-ol MU_SERIES) as <host>_<load>.series, and (RAW, PHC) pairs of -14's RDMA port (ptp5) as <host>_<load>.pairs.
LOG_GIB=${MU_LOG_GIB:-2} SERIES=${SERIES:-0}
ENV="export DORY_REGISTRY_IP=177.2.2.1:9999 LD_LIBRARY_PATH=$LIB MU_NPROCS=$N MU_SPREAD=$SPREAD MU_FULL=$FULL MU_LOG_GIB=$LOG_GIB"
KV=${KV:-0}
if [ "$KV" = 1 ]; then
    PAYLOAD=960
    ENV="$ENV MU_KV=1 MU_KV_PARTS=${KV_PARTS:-8} MU_KV_KEYS=${KV_KEYS:-10000000} MU_KV_ZIPF=${KV_ZIPF:-0.99} MU_KV_READ=${KV_READ:-50} MU_KV_PIECE_RATE=${KV_PIECE_RATE:-158000}"
fi
# KV=1: the store's apply threads (Mu's main thread sits on core 12): -14 node 0, the GPU servers off their IRQ cores
KV_CORES=([1]=24,26,28,30,32,34,36,38 [2]=13,14,15,27,28,29,30,31 [3]=13,14,15,27,28,29,30,31 [4]=24,26,28,30,32,34,36,38)
cat > "$OUT/meta.txt" <<META
started  $(date -Iseconds)
by       $USER@$(hostname)
command  run_ol.sh $TAG $SECS $CAP $*
system   Mu (OSDI'20, LPD-EPFL/mu b55b968 + SSR bench/baselines/mu/mu.patch), main-ol: open loop,
         outstanding_req 0; $N replicas, leader inet-p4lab-14 mlx5_1, followers gpu-01 / gpu-02 [/ -13] (RoCE, rdma domain);
         SPREAD=$SPREAD (0: only the leader proposes; 1: every process, followers forward by RDMA write),
         FULL=$FULL (a full queue of 256: reject the request, or wait)
capacity $CAP requests/s in all; a request is $PAYLOAD B = $((PAYLOAD / 64)) 64-B commands
mode     mu
page     $((PAYLOAD + 64))
META
[ "$KV" = 1 ] && echo "app      kv: ${KV_PARTS:-8} partitions, ${KV_KEYS:-10000000} keys, zipf ${KV_ZIPF:-0.99}, ${KV_READ:-50} % reads, piece budget ${KV_PIECE_RATE:-158000}/s; capacity in commands/s" >> "$OUT/meta.txt"
printf 'load_pct\thost\tnode\tmode\tarrivals\tinterval_ns\tseconds\tproposed\trejected\tcommitted\toffered_rps\tcommitted_rps\trecords\tlost\town_unmatched\town_synced\ttorn\tseen_late\tsched_late\tsched_stalls\tsched_lag_max_us\tsched_lag_max_at_s\tpeers\tlat_min\tlat_p50\tlat_p90\tlat_p99\tlat_p999\tlat_max\tlat_mean\n' > "$OUT/sweep.tsv"
source "$MU/env.sh"
FHOST=([2]=inet-p4lab-gpu-01 [3]=inet-p4lab-gpu-02 [4]=inet-p4lab-13)
FDEV=([2]=rocep66s0f1 [3]=mlx5_1 [4]=mlx5_1)
for load in "$@"; do
    P=$([ "$SPREAD" = 1 ] && echo $N || echo 1)                       # proposing processes
    iv=$(python3 -c "print(1e9 * $P / ($CAP * $load / 100))")      # each proposer's interval
    # entries a second: the requests, or with KV=1 the pieces (at most the piece budget)
    eps=$(python3 -c "print(min($CAP * $load / 100, ${KV_PIECE_RATE:-158000}) if '$KV' == '1' else $CAP * $load / 100)")
    secs=$(python3 -c "print(min($SECS, 0.7 * $LOG_GIB * 2**30 / ($PAYLOAD + 64) / $eps))")
    printf 'flush_all\r\nquit\r\n' | timeout 3 bash -c 'exec 3<>/dev/tcp/177.2.2.1/9999; cat >&3; cat <&3' >/dev/null
    # followers: a log and a histogram each in $RUN (they print 2 s after their schedule and wait to be killed)
    declare -A PID=()
    for i in $(seq 2 $N); do
        h=${FHOST[$i]}
        PID[$i]=$(ssh -o BatchMode=yes $h "$ENV DORY_DEVICE=${FDEV[$i]} MU_KV_CORES=${KV_CORES[$i]} MU_KV_OUT=$RUN/kv_$load; cd $RUN; nohup $BIN $i $PAYLOAD $iv $secs 1 $RUN/${h}_$load.hist > $RUN/${h}_$load.log 2>&1 < /dev/null & echo \$!")
    done
    PPID_=
    if [ "$SERIES" = 1 ]; then
        sudo -n python3 "$MU/../../scripts/raw_phc_pairs.py" /dev/ptp5 $(python3 -c "print(int($secs) + 40)") \
            > "$OUT/inet-p4lab-14_$load.pairs" 2>&1 & PPID_=$!
    fi
    ( eval "$ENV DORY_DEVICE=mlx5_1 MU_KV_CORES=${KV_CORES[1]} MU_KV_OUT=$OUT/kv_$load"; export MU_NPROCS=$N; [ "$SERIES" = 1 ] && export MU_SERIES="$OUT/inet-p4lab-14_$load.series"
      cd "$OUT"; timeout $(python3 -c "print(int($secs) + 300)") numactl --membind 0 "$BIN" 1 "$PAYLOAD" "$iv" "$secs" 1 "$OUT/inet-p4lab-14_$load.hist" \
        > "$OUT/inet-p4lab-14_$load.log" 2>&1 )
    [ -n "$PPID_" ] && { sudo -n kill $(pgrep -P $PPID_) 2>/dev/null; wait $PPID_ 2>/dev/null; }
    for i in $(seq 2 $N); do
        h=${FHOST[$i]}
        if [ "$KV" = 1 ]; then          # the follower prints its store's totals 2 s after the schedule
            for t in $(seq 40); do ssh $h "grep -q KVSUMMARY $RUN/${h}_$load.log" && break; sleep 0.5; done
            ssh $h "cat $RUN/${h}_$load.log" > "$OUT/${h}_$load.log"
            ssh $h "cat $RUN/kv_$load.$i.digest" > "$OUT/${h}_$load.digest" 2>/dev/null
        fi
        if [ "$SPREAD" != 1 ]; then ssh $h "kill ${PID[$i]}" 2>/dev/null; continue; fi
        # read on the host that wrote them (NFS attribute caching hid a fresh SUMMARY from -14)
        for t in $(seq 20); do ssh $h "grep -q SUMMARY $RUN/${h}_$load.log" && break; sleep 0.5; done
        ssh $h "kill ${PID[$i]}" 2>/dev/null
        ssh $h "cat $RUN/${h}_$load.log" > "$OUT/${h}_$load.log"
        ssh $h "cat $RUN/${h}_$load.hist" > "$OUT/${h}_$load.hist"
    done
    python3 - "$OUT" "$load" "$secs" "$iv" inet-p4lab-14 $([ "$SPREAD" = 1 ] && for i in $(seq 2 $N); do echo -n "${FHOST[$i]} "; done) <<'PY'
import sys
out, load, secs, iv, *hosts = sys.argv[1:]
for node, host in enumerate(hosts, 1):
    try:
        s = [l for l in open(f"{out}/{host}_{load}.log") if l.startswith("SUMMARY")]
    except OSError:
        s = []
    if not s:
        print(f"load {load}% node {node} {host}: no SUMMARY"); continue
    kv = dict(x.split("=", 1) for x in s[0].split()[1:])
    row = [load, host, node, "mu", "poisson", iv, secs, kv["posted"], kv["rejected"], kv["committed"],
           kv["offered_per_s"], kv["committed_per_s"], 0, 0, 0, 1, 0, 0, kv["sched_late"], 0,
           kv["sched_lag_max_us"], 0, kv["peers"], kv["min_us"], kv["p50_us"], "nan", kv["p99_us"], kv["p999_us"],
           kv["max_us"], kv["mean_us"]]
    open(f"{out}/sweep.tsv", "a").write("\t".join(map(str, row)) + "\n")
    print(f"load {load}% node {node}: {float(secs):.1f} s own {float(kv['committed_per_s'])/1e6:.3f} M/s, "
          f"log {(float(kv['committed_per_s']) + int(kv['peers']) / float(secs))/1e6:.3f} M/s, "
          f"rejected {100 * int(kv['rejected']) / max(1, int(kv['posted'])):.2f} %, unseen {kv['unseen']}, "
          f"mean {kv['mean_us']} p50 {kv['p50_us']} p999 {kv['p999_us']} max {kv['max_us']} us, lag {kv['sched_lag_max_us']} us")
PY
    if [ "$KV" = 1 ]; then
        mv "$OUT/kv_$load.1.kvhist" "$OUT/inet-p4lab-14_$load.kvhist" 2>/dev/null
        mv "$OUT/kv_$load.1.digest" "$OUT/inet-p4lab-14_$load.digest" 2>/dev/null
        python3 "$MU/../../scripts/kv_tsv.py" "$OUT" "$load" inet-p4lab-14 $(for i in $(seq 2 $N); do echo -n "${FHOST[$i]} "; done)
    fi
done
echo "$OUT"
