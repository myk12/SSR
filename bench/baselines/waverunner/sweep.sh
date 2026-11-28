#!/bin/bash
# sweep.sh TAG SECONDS CAPACITY LOAD% ... - Waverunner load sweep for E1 on the
# baseline cluster (EVALUATION.md E1; the same ladder and output as SSR's sweep.sh).
#
# Nodes (testbed/baselines.yaml): 0 = fpga1 inet-p4lab-11 (the leader),
# 1 = fpga2 inet-p4lab-12, 2 = fpga3 inet-p4lab-13. A load point offers LOAD% of
# CAPACITY requests/s (Poisson, open loop): configure all (a fresh log), enable
# the followers, then the leader, run the benches, disable all.
# SPREAD (default 0): 0 = only the leader proposes, `wvr-bench lead` on it at
# CAPACITY x LOAD%, `wvr-bench follow` on the followers (the paper's setting,
# the author's decision of 2026-10-14 evening: each system at its most
# favourable client placement); 1 = `lead` on every node at CAPACITY x LOAD% / N,
# a follower's FPGA forwarding its requests to the leader (rev 4).
# FULL (default reject): wvr-bench --full, a request finding the proposal ring
# (256) full is rejected and counted (reject) or the producer waits (wait).
# OP (default 1984: one request = SSR's request, 31 64-B commands), BATCH (default
# 1) and BATCH_TO (ns, the MCDMA batch timeout, default 0) from the environment.
# Latency: each node's own requests, created on the schedule -> known committed at
# that node (the leader: its COMMIT message; a follower: a later ENTRY's
# commitIndex), ssr-bench's t6 - t0. A row per node; the log's rate is a node's
# own committed rate + the other nodes' entries it saw (peers), as for SSR.
# LEAD_IN_MS (default 1000): every bench idles this long before its first request
# (warm cores, and the benches started by ssh a few ms apart all reading their logs).
# Output: $SSR_RESULTS (default ~/ssr-results)/e1_comparison/<stamp>_TAG/ with meta.txt, the three logs a
# point and sweep.tsv in ssr-bench's columns (runs.sweep_points reads it).
set -u
TAG=$1 SECS=$2 CAP=$3; shift 3
OP=${OP:-1984} BATCH=${BATCH:-1} BATCH_TO=${BATCH_TO:-0}
# N (default 3): the first N of the six cards (testbed/baselines6.yaml for N > 3; baselines.yaml
# holds only the first three). 2026-10-14: N, EXP and the per-host cores below were added for the
# scalability runs; before, the script was fixed at -11 / -12 / -13.
N=${N:-3}
ALL_HOSTS=(inet-p4lab-11 inet-p4lab-12 inet-p4lab-13 inet-p4lab-14 inet-p4lab-gpu-01 inet-p4lab-gpu-02)
ALL_MACS=(00:0a:35:06:09:3c 00:0a:35:06:0b:72 00:0a:35:06:0b:84 00:0a:35:06:50:94 00:0a:35:06:09:8a 00:0a:35:06:09:30)
HOSTS=("${ALL_HOSTS[@]:0:$N}")
MACS=$(IFS=,; echo "${ALL_MACS[*]:0:$N}")
# SEL="i j k" (2026-10-17): these of the six cards instead of the first N, the first one leading (-11 unreachable:
# SEL="1 2 3" = -12 / -13 / -14)
if [ -n "${SEL:-}" ]; then
    HOSTS=(); m=()
    for i in $SEL; do HOSTS+=("${ALL_HOSTS[$i]}"); m+=("${ALL_MACS[$i]}"); done
    N=${#HOSTS[@]}; MACS=$(IFS=,; echo "${m[*]}")
fi
# the cores without the card's interrupts (P,C), by host: the Xeons' card is on NUMA node 1 (odd
# cores); the GPU servers (one node) keep their NIC interrupts on 0-7,16-23 (moved there 2026-10-13)
declare -A CORE_OF=([inet-p4lab-11]=33,31 [inet-p4lab-12]=33,31 [inet-p4lab-13]=41,39 [inet-p4lab-14]=33,31
                    [inet-p4lab-gpu-01]=10,12 [inet-p4lab-gpu-02]=10,12)
read -r -a HCORES <<< "${CORES_BY_HOST:-$(for h in "${HOSTS[@]}"; do echo -n "${CORE_OF[$h]} "; done)}"
EXP=${EXP:-e1_comparison}
# -14 refuses ssh to itself: a command for the host this runs on runs locally
on() { local h=$1; shift; if [ "$h" = "$(hostname)" ]; then bash -c "$*"; else ssh "$h" "$*"; fi; }
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${SSR_RESULTS:-$HOME/ssr-results}/$EXP/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
cat > "$OUT/meta.txt" <<META
started  $(date -Iseconds)
by       $USER@$(hostname)
command  sweep.sh $TAG $SECS $CAP $*
system   Waverunner (bench/baselines/waverunner rev 4), $N replicas ${HOSTS[*]}, leader ${HOSTS[0]}
capacity $CAP requests/s in all; a request is $OP B = $((OP / 64)) 64-B commands; MCDMA batch $BATCH, timeout $BATCH_TO ns
cores    ${HCORES[*]} (P,C per host in HOSTS order)
mode     waverunner
page     $((OP + 64))
META
B=/tmp/wvr-bench
# root cannot read the NFS tree (root squash): every host runs a copy in /tmp
for h in "${HOSTS[@]}"; do on $h "cp ~/SSR/bench/bin/wvr-bench /tmp/wvr-bench" || exit 1; done
printf 'load_pct\thost\tnode\tmode\tarrivals\tinterval_ns\tseconds\tproposed\trejected\tcommitted\toffered_rps\tcommitted_rps\trecords\tlost\town_unmatched\town_synced\ttorn\tseen_late\tsched_late\tsched_stalls\tsched_lag_max_us\tsched_lag_max_at_s\tpeers\tlat_min\tlat_p50\tlat_p90\tlat_p99\tlat_p999\tlat_max\tlat_mean\n' > "$OUT/sweep.tsv"
SPREAD=${SPREAD:-0} FULL=${FULL:-reject}
echo "spread   $SPREAD (0: only the leader proposes), full ring: $FULL" >> "$OUT/meta.txt"
if [ "$SPREAD" = 1 ]; then LEADS=("${!HOSTS[@]}"); else LEADS=(0); fi
for load in "$@"; do
    iv=$(python3 -c "print(1e9 * ${#LEADS[@]} / ($CAP * $load / 100))")      # each proposer's interval
    for i in "${!HOSTS[@]}"; do
        m=$(echo $MACS | cut -d, -f$((i+1)))
        on ${HOSTS[$i]} "sudo -n $B disable; sudo -n $B configure --node $i --count $N --leader 0 --op $OP \
            --batch $BATCH --batch-timeout-ns $BATCH_TO --src-mac $m --peer-macs $MACS" > /dev/null
    done
    for i in $(seq 1 $((N - 1))) 0; do on ${HOSTS[$i]} "sudo -n $B enable"; done
    if [ "$SPREAD" != 1 ]; then
        for i in $(seq 1 $((N - 1))); do
            on ${HOSTS[$i]} "sudo -n $B follow --seconds $((SECS + 120)) --cores ${HCORES[$i]#*,}" > "$OUT/${HOSTS[$i]}_$load.log" 2>&1 &
        done
        sleep 1
    fi
    for i in "${LEADS[@]}"; do
        on ${HOSTS[$i]} "sudo -n $B lead --seconds $SECS --interval-ns $iv --cores ${HCORES[$i]} --lead-in-ms ${LEAD_IN_MS:-1000} \
            --full $FULL $([ "$SPREAD" = 1 ] || echo --solo) --hist /tmp/wvr_hist_$load.txt ${LEAD_ARGS:-}" > "$OUT/${HOSTS[$i]}_$load.log" 2>&1 &
    done
    wait
    # each proposer's latency histogram (E1's CDF): root writes it to /tmp, copied next to the log
    for i in "${LEADS[@]}"; do on ${HOSTS[$i]} "cat /tmp/wvr_hist_$load.txt" > "$OUT/${HOSTS[$i]}_$load.hist"; done
    for i in "${!HOSTS[@]}"; do on ${HOSTS[$i]} "sudo -n $B disable"; done
    python3 - "$OUT" "$load" "$SECS" "$iv" $(for i in "${LEADS[@]}"; do echo -n "${HOSTS[$i]} "; done) <<'PY'
import sys
out, load, secs, iv, *hosts = sys.argv[1:]
for node, host in enumerate(hosts):
    s = [l for l in open(f"{out}/{host}_{load}.log") if l.startswith("SUMMARY")][0].split()
    kv = dict(x.split("=", 1) for x in s[1:])
    row = [load, host, node, "waverunner", "poisson", iv, secs, kv["posted"], kv["rejected"], kv["committed"],
           kv["offered_per_s"], kv["committed_per_s"], kv["messages"], 0, 0, 1, 0, 0, kv["sched_late"], 0,
           kv["sched_lag_max_us"], kv.get("sched_lag_max_at_s", 0), kv["peers"], kv["min_us"], kv["p50_us"], "nan",
           kv["p99_us"], kv["p999_us"], kv["max_us"], kv["mean_us"]]
    open(f"{out}/sweep.tsv", "a").write("\t".join(map(str, row)) + "\n")
    print(f"load {load}% node {node}: own {float(kv['committed_per_s'])/1e6:.3f} M/s, log "
          f"{(float(kv['committed_per_s']) + int(kv['peers']) / float(secs))/1e6:.3f} M/s, "
          f"rejected {100 * int(kv['rejected']) / max(1, int(kv['posted'])):.2f} % (dropped {kv['own_dropped']}) "
          f"unseen {kv['unseen']}, mean {kv['mean_us']} p999 {kv['p999_us']} max {kv['max_us']} us, "
          f"lag {kv['sched_lag_max_us']} us, halts {kv['halts']}")
PY
done
echo "$OUT"
