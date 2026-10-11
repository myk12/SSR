#!/bin/bash
# sweep.sh TAG SECONDS CAPACITY LOAD% ... - scarHW load sweep for E1 on the baseline
# cluster (EVALUATION.md E1; the same ladder and output as SSR's sweep.sh).
#
# Nodes (testbed/baselines.yaml): 0 = fpga1 inet-p4lab-11 (sync-start's
# leader), 1 = fpga2 inet-p4lab-12, 2 = fpga3 inet-p4lab-13. Every node proposes (the
# paper's load distribution): a point offers LOAD% of CAPACITY requests/s on EACH
# node (Poisson, open loop). Per point: configure all three (fresh rings), enable
# all, start `scar-bench run` on all three with one --start-at instant (-11's
# clock + 3 s: the consumers run before the first request starts the cluster),
# then disable all.
# ENGINES (default 1: vanilla; G > 1: scarHW pipelined, G replication units), VALUE (default 1024: the paper's largest value and the RTL's maximum, 16 64-B
# commands), ROUND (ns, default 4000), ADJ (default 2000), BOOT (default 2000) from
# the environment. Latency: a node's own requests, created on the schedule -> the
# decision record holding them seen by its application (ssr-bench's t6 - t0).
# Throughput: the values every node delivers (own + peers'), per second.
# Output: $SSR_RESULTS (default ~/ssr-results)/e1_comparison/<stamp>_TAG/ with meta.txt, the logs and
# sweep.tsv in ssr-bench's columns.
set -u
TAG=$1 SECS=$2 CAP=$3; shift 3
VALUE=${VALUE:-1024} ROUND=${ROUND:-4000} ADJ=${ADJ:-2000} BOOT=${BOOT:-2000} ENGINES=${ENGINES:-1}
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
system   scarHW vanilla (bench/baselines/scarHW rev 2, as the paper), 3 replicas fpga1/fpga2/fpga3, every node proposes
round    round_ns=$ROUND adj_ns=$ADJ boot_ns=$BOOT engines=$ENGINES (1: vanilla; G > 1: pipelined, Fig. 2b)
capacity $CAP requests/s per node; a request is $VALUE B = $((VALUE / 64)) 64-B commands
cores    ${HCORES[*]} (P,C per host in HOSTS order)
mode     scarhw
page     $((VALUE + 64))
META
B=/tmp/scar-bench
printf 'load_pct\thost\tnode\tmode\tarrivals\tinterval_ns\tseconds\tproposed\trejected\tcommitted\toffered_rps\tcommitted_rps\trecords\tlost\town_unmatched\town_synced\ttorn\tseen_late\tsched_late\tsched_stalls\tsched_lag_max_us\tsched_lag_max_at_s\tpeers\tlat_min\tlat_p50\tlat_p90\tlat_p99\tlat_p999\tlat_max\tlat_mean\n' > "$OUT/sweep.tsv"
for load in "$@"; do
    iv=$(python3 -c "print(1e9 / ($CAP * $load / 100))")
    for i in 0 1 2; do
        m=$(echo $MACS | cut -d, -f$((i+1)))
        ssh ${HOSTS[$i]} "sudo -n $B disable; sudo -n $B configure --node $i --count 3 --value $VALUE --round-ns $ROUND \
            --adj-ns $ADJ --boot-ns $BOOT --engines $ENGINES --src-mac $m --peer-macs $MACS" > /dev/null
    done
    for i in 0 1 2; do ssh ${HOSTS[$i]} "sudo -n $B enable"; done
    at=$(ssh ${HOSTS[0]} 'date +%s.%N' | python3 -c "import sys; print(float(sys.stdin.read()) + 3)")
    for i in 0 1 2; do
        ssh ${HOSTS[$i]} "sudo -n $B run --seconds $SECS --interval-ns $iv --cores ${HCORES[$i]} --start-at $at \
            --hist /tmp/scar_hist_$load.txt" > "$OUT/${HOSTS[$i]}_$load.log" 2>&1 &
    done
    wait
    # the latency histograms (E1's CDF): root writes them to /tmp, copied next to the logs
    for i in 0 1 2; do ssh ${HOSTS[$i]} "cat /tmp/scar_hist_$load.txt" > "$OUT/${HOSTS[$i]}_$load.hist"; done
    for i in 0 1 2; do ssh ${HOSTS[$i]} "sudo -n $B disable"; done
    python3 - "$OUT" "$load" "$SECS" "$iv" "${HOSTS[@]}" <<'PY'
import sys
out, load, secs, iv, *hosts = sys.argv[1:]
for node, host in enumerate(hosts):
    s = [l for l in open(f"{out}/{host}_{load}.log") if l.startswith("SUMMARY")]
    if not s:
        print(f"load {load}% {host}: no SUMMARY"); continue
    kv = dict(x.split("=", 1) for x in s[0].split()[1:])
    peers = int(kv["delivered"]) - int(kv["committed"])
    row = [load, host, node, "scarhw", "poisson", iv, secs, kv["posted"], kv["rejected"], kv["committed"],
           kv["offered_per_s"], kv["committed_per_s"], kv["decisions"], 0, 0, 1, 0, 0, kv["sched_late"], 0,
           kv["sched_lag_max_us"], 0, peers, kv["min_us"], kv["p50_us"], "nan", kv["p99_us"], kv["p999_us"],
           kv["max_us"], kv["mean_us"]]
    open(f"{out}/sweep.tsv", "a").write("\t".join(map(str, row)) + "\n")
    print(f"load {load}% {host}: delivered {float(kv['delivered_per_s'])/1e6:.3f} M/s own {float(kv['committed_per_s'])/1e6:.3f} "
          f"rej {kv['rejected']} mean {kv['mean_us']} p999 {kv['p999_us']} max {kv['max_us']} late {kv['late']} "
          f"halts {kv['halts']}/{kv['halt_reason']} lag {kv['sched_lag_max_us']}")
PY
done
echo "$OUT"
