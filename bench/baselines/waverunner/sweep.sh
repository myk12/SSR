#!/bin/bash
# sweep.sh TAG SECONDS CAPACITY LOAD% ... - Waverunner load sweep for E1 on the
# baseline cluster (EVALUATION.md E1; the same ladder and output as SSR's sweep.sh).
#
# Nodes (testbed/baselines.yaml): 0 = fpga1 inet-p4lab-11 (the leader),
# 1 = fpga2 inet-p4lab-12, 2 = fpga3 inet-p4lab-13. A load point offers LOAD% of
# CAPACITY requests/s (Poisson, open loop) at the leader: configure all three (a
# fresh log), enable the followers, then the leader, `wvr-bench follow` on the
# followers, `wvr-bench lead` on the leader, disable all.
# OP (default 1984: one request = SSR's request, 31 64-B commands), BATCH (default
# 1) and BATCH_TO (ns, the MCDMA batch timeout, default 0) from the environment.
# Latency: the leader's, created on the schedule -> its COMMIT seen by the leader's
# application (ssr-bench's t6 - t0). Only the leader proposes, so the log grows by
# its committed rate: its row is the point (peers = 0).
# Output: $SSR_RESULTS (default ~/ssr-results)/e1_comparison/<stamp>_TAG/ with meta.txt, the three logs a
# point and sweep.tsv in ssr-bench's columns (runs.sweep_points reads it).
set -u
TAG=$1 SECS=$2 CAP=$3; shift 3
OP=${OP:-1984} BATCH=${BATCH:-1} BATCH_TO=${BATCH_TO:-0}
HOSTS=(inet-p4lab-11 inet-p4lab-12 inet-p4lab-13)
MACS=00:0a:35:06:09:3c,00:0a:35:06:0b:72,00:0a:35:06:0b:84
CORES=3,5                       # the card is on NUMA node 1 on all three: odd cores
# CORES_BY_HOST="P,C P,C P,C": each host's own pair, in HOSTS order (the cores without the
# card's interrupts: every host has ~8 mqnic vectors at ~700/s on fixed CPUs, 2026-10-11)
read -r -a HCORES <<< "${CORES_BY_HOST:-$CORES $CORES $CORES}"
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${SSR_RESULTS:-$HOME/ssr-results}/e1_comparison/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
cat > "$OUT/meta.txt" <<META
started  $(date -Iseconds)
by       $USER@$(hostname)
command  sweep.sh $TAG $SECS $CAP $*
system   Waverunner (bench/baselines/waverunner rev 3, as the paper), 3 replicas fpga1/fpga2/fpga3, leader fpga1
capacity $CAP requests/s; a request is $OP B = $((OP / 64)) 64-B commands; MCDMA batch $BATCH, timeout $BATCH_TO ns
cores    ${HCORES[*]} (P,C per host in HOSTS order)
mode     waverunner
page     $((OP + 64))
META
# -11 has no NFS tree: every host runs the copy in /tmp
B=/tmp/wvr-bench
printf 'load_pct\thost\tnode\tmode\tarrivals\tinterval_ns\tseconds\tproposed\trejected\tcommitted\toffered_rps\tcommitted_rps\trecords\tlost\town_unmatched\town_synced\ttorn\tseen_late\tsched_late\tsched_stalls\tsched_lag_max_us\tsched_lag_max_at_s\tpeers\tlat_min\tlat_p50\tlat_p90\tlat_p99\tlat_p999\tlat_max\tlat_mean\n' > "$OUT/sweep.tsv"
for load in "$@"; do
    rate=$(python3 -c "print($CAP * $load / 100)")
    iv=$(python3 -c "print(1e9 / ($CAP * $load / 100))")
    for i in 0 1 2; do
        m=$(echo $MACS | cut -d, -f$((i+1)))
        ssh ${HOSTS[$i]} "sudo -n $B disable; sudo -n $B configure --node $i --count 3 --leader 0 --op $OP \
            --batch $BATCH --batch-timeout-ns $BATCH_TO --src-mac $m --peer-macs $MACS" > /dev/null
    done
    for i in 1 2 0; do ssh ${HOSTS[$i]} "sudo -n $B enable"; done
    for i in 1 2; do
        ssh ${HOSTS[$i]} "sudo -n $B follow --seconds $((SECS + 4)) --cores ${HCORES[$i]#*,}" > "$OUT/${HOSTS[$i]}_$load.log" 2>&1 &
    done
    sleep 1
    ssh ${HOSTS[0]} "sudo -n $B lead --seconds $SECS --interval-ns $iv --cores ${HCORES[0]} --hist /tmp/wvr_hist_$load.txt" \
        > "$OUT/${HOSTS[0]}_$load.log" 2>&1
    wait
    # the leader's latency histogram (E1's CDF): root writes it to /tmp, copied next to the log
    ssh ${HOSTS[0]} "cat /tmp/wvr_hist_$load.txt" > "$OUT/${HOSTS[0]}_$load.hist"
    for i in 0 1 2; do ssh ${HOSTS[$i]} "sudo -n $B disable"; done
    python3 - "$OUT" "$load" "${HOSTS[0]}" "$SECS" "$iv" <<'PY'
import sys
out, load, host, secs, iv = sys.argv[1:]
s = [l for l in open(f"{out}/{host}_{load}.log") if l.startswith("SUMMARY")][0].split()
kv = dict(x.split("=", 1) for x in s[1:])
row = [load, host, 0, "waverunner", "poisson", iv, secs, kv["posted"], kv["rejected"], kv["committed"],
       kv["offered_per_s"], kv["committed_per_s"], kv["messages"], 0, 0, 1, 0, 0, kv["sched_late"], 0,
       kv["sched_lag_max_us"], 0, 0, kv["min_us"], kv["p50_us"], "nan", kv["p99_us"], kv["p999_us"],
       kv["max_us"], kv["mean_us"]]
open(f"{out}/sweep.tsv", "a").write("\t".join(map(str, row)) + "\n")
print(f"load {load}%: committed {float(kv['committed_per_s'])/1e6:.3f} M/s rejected {kv['rejected']} mean "
      f"{kv['mean_us']} p999 {kv['p999_us']} max {kv['max_us']} us, lag {kv['sched_lag_max_us']} us, halts {kv['halts']}")
PY
done
echo "$OUT"
