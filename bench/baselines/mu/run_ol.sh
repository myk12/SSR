#!/bin/bash
# run_ol.sh TAG SECONDS CAPACITY LOAD% ... - Mu under an open-loop load (main-ol)
# for the SSR evaluation's E1: the same ladder and output as SSR's and
# Waverunner's sweeps. Process 1 (the leader, the only proposer) inet-p4lab-14
# mlx5_1, 2 inet-p4lab-gpu-01 rocep66s0f1, 3 inet-p4lab-gpu-02 mlx5_1; registry
# memcached on 177.2.2.1:9999 (running on -14, flushed before every point).
# A point offers LOAD% of CAPACITY requests/s of PAYLOAD bytes (default 1984:
# SSR's request, 31 64-B commands) for SECONDS, cut so that the run fits Mu's
# 2 GiB log (1.4 GiB / (payload + 64) requests, as main-st sizes its runs).
# Output: $SSR_RESULTS/e1_comparison/<stamp>_TAG/ ($SSR_RESULTS: SSR's results directory, default ~/ssr-results)
# with meta.txt, node logs and sweep.tsv in ssr-bench's columns.
set -u
TAG=$1 SECS=$2 CAP=$3; shift 3
PAYLOAD=${PAYLOAD:-1984}
MU=$(cd "$(dirname "$0")" && pwd)
MB=$(realpath -m "$MU/../../build/mu")      # Mu's products: bench/build/mu
BIN=$MB/mu/crash-consensus/demo/using_conan_fully/build/bin/main-ol
RES=${SSR_RESULTS:-$HOME/ssr-results}/e1_comparison
OUT=$RES/$(date +%Y%m%d_%H%M%S)_$TAG
RUN=$MB/results/$(basename "$OUT")          # the followers' logs (raw follower logs, kept here; the run itself in $SSR_RESULTS)
mkdir -p "$OUT" "$RUN"
LIB=$MB/local/root/usr/lib/x86_64-linux-gnu
ENV="export DORY_REGISTRY_IP=177.2.2.1:9999 LD_LIBRARY_PATH=$LIB"
cat > "$OUT/meta.txt" <<META
started  $(date -Iseconds)
by       $USER@$(hostname)
command  run_ol.sh $TAG $SECS $CAP $*
system   Mu (OSDI'20, LPD-EPFL/mu b55b968 + SSR bench/baselines/mu/mu.patch), main-ol: open loop,
         outstanding_req 0; leader inet-p4lab-14 mlx5_1, followers gpu-01 / gpu-02 (RoCE, rdma domain)
capacity $CAP requests/s; a request is $PAYLOAD B = $((PAYLOAD / 64)) 64-B commands
mode     mu
page     $((PAYLOAD + 64))
META
printf 'load_pct\thost\tnode\tmode\tarrivals\tinterval_ns\tseconds\tproposed\trejected\tcommitted\toffered_rps\tcommitted_rps\trecords\tlost\town_unmatched\town_synced\ttorn\tseen_late\tsched_late\tsched_stalls\tsched_lag_max_us\tsched_lag_max_at_s\tpeers\tlat_min\tlat_p50\tlat_p90\tlat_p99\tlat_p999\tlat_max\tlat_mean\n' > "$OUT/sweep.tsv"
source "$MU/env.sh"
for load in "$@"; do
    iv=$(python3 -c "print(1e9 / ($CAP * $load / 100))")
    secs=$(python3 -c "print(min($SECS, 1.4 * 2**30 / ($PAYLOAD + 64) / ($CAP * $load / 100)))")
    printf 'flush_all\r\nquit\r\n' | timeout 3 bash -c 'exec 3<>/dev/tcp/177.2.2.1/9999; cat >&3; cat <&3' >/dev/null
    P2=$(ssh -o BatchMode=yes inet-p4lab-gpu-01 "$ENV DORY_DEVICE=rocep66s0f1; cd $RUN; nohup $BIN 2 $PAYLOAD $iv $secs > $RUN/node2_$load.log 2>&1 < /dev/null & echo \$!")
    P3=$(ssh -o BatchMode=yes inet-p4lab-gpu-02 "$ENV DORY_DEVICE=mlx5_1; cd $RUN; nohup $BIN 3 $PAYLOAD $iv $secs > $RUN/node3_$load.log 2>&1 < /dev/null & echo \$!")
    ( eval "$ENV DORY_DEVICE=mlx5_1"; cd "$OUT"; timeout 300 numactl --membind 0 "$BIN" 1 "$PAYLOAD" "$iv" "$secs" 1 "$OUT/inet-p4lab-14_$load.hist" \
        > "$OUT/inet-p4lab-14_$load.log" 2>&1 )
    ssh inet-p4lab-gpu-01 "kill $P2" 2>/dev/null
    ssh inet-p4lab-gpu-02 "kill $P3" 2>/dev/null
    python3 - "$OUT" "$load" "$secs" "$iv" <<'PY'
import sys
out, load, secs, iv = sys.argv[1:]
s = [l for l in open(f"{out}/inet-p4lab-14_{load}.log") if l.startswith("SUMMARY")]
if not s:
    print(f"load {load}%: no SUMMARY"); sys.exit()
kv = dict(x.split("=", 1) for x in s[0].split()[1:])
row = [load, "inet-p4lab-14", 1, "mu", "poisson", iv, secs, kv["posted"], kv["rejected"], kv["committed"],
       kv["offered_per_s"], kv["committed_per_s"], 0, 0, 0, 1, 0, 0, kv["sched_late"], 0,
       kv["sched_lag_max_us"], 0, 0, kv["min_us"], kv["p50_us"], "nan", kv["p99_us"], kv["p999_us"],
       kv["max_us"], kv["mean_us"]]
open(f"{out}/sweep.tsv", "a").write("\t".join(map(str, row)) + "\n")
print(f"load {load}%: {float(secs):.1f} s committed {float(kv['committed_per_s'])/1e6:.3f} M/s rejected "
      f"{kv['rejected']} mean {kv['mean_us']} p50 {kv['p50_us']} p999 {kv['p999_us']} max {kv['max_us']} us, "
      f"lag {kv['sched_lag_max_us']} us")
PY
done
echo "$OUT"
