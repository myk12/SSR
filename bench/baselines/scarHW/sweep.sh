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
# N (default 3): the first N of the six cards (testbed/baselines6.yaml for N > 3; baselines.yaml
# holds only the first three). 2026-10-14: N, EXP and the per-host cores below were added for the
# scalability runs; before, the script was fixed at -11 / -12 / -13.
N=${N:-3}
ALL_HOSTS=(inet-p4lab-11 inet-p4lab-12 inet-p4lab-13 inet-p4lab-14 inet-p4lab-gpu-01 inet-p4lab-gpu-02)
ALL_MACS=(00:0a:35:06:09:3c 00:0a:35:06:0b:72 00:0a:35:06:0b:84 00:0a:35:06:50:94 00:0a:35:06:09:8a 00:0a:35:06:09:30)
ALL_CARDS=(fpga1 fpga2 fpga3 fpga4 fpga5 fpga6)
HOSTS=("${ALL_HOSTS[@]:0:$N}")
CARDS=("${ALL_CARDS[@]:0:$N}")
MACS=$(IFS=,; echo "${ALL_MACS[*]:0:$N}")
# SEL (e.g. "0 1 2 4 5"): these cards instead of the first N (2026-10-14: -14's engine never read a
# proposal at N = 5, prop_reads 0, so the five-node runs leave it out)
if [ -n "${SEL:-}" ]; then
    HOSTS=(); M=(); CARDS=(); for i in $SEL; do HOSTS+=("${ALL_HOSTS[$i]}"); M+=("${ALL_MACS[$i]}"); CARDS+=("${ALL_CARDS[$i]}"); done
    MACS=$(IFS=,; echo "${M[*]}"); N=${#HOSTS[@]}
fi
# the cores without the card's interrupts (P,C), by host: the Xeons' card is on NUMA node 1 (odd
# cores); the GPU servers (one node) keep their NIC interrupts on 0-7,16-23 (moved there 2026-10-13)
declare -A CORE_OF=([inet-p4lab-11]=33,31 [inet-p4lab-12]=33,31 [inet-p4lab-13]=41,39 [inet-p4lab-14]=33,31
                    [inet-p4lab-gpu-01]=10,12 [inet-p4lab-gpu-02]=10,12)
read -r -a HCORES <<< "${CORES_BY_HOST:-$(for h in "${HOSTS[@]}"; do echo -n "${CORE_OF[$h]} "; done)}"
EXP=${EXP:-e1_comparison}
# REJOIN=1 (2026-11-05, ours: the paper's 4.3 allows it, scar_engine S_JOIN): a halted node rejoins (scar-bench
# --rejoin, REJOIN_BACKOFF_US between tries) and fetches the instances it missed from a peer over the cards' p2
# (namespace <card>_p2, 177.0.K.2 for fpgaK, as ssrd's control traffic). Halts are then part of the run: no RETRIES.
REJOIN=${REJOIN:-0}
XFER_IPS=$(for c in "${CARDS[@]}"; do printf '177.0.%s.2,' "${c#fpga}"; done | sed 's/,$//')
# -14 refuses ssh to itself: a command for the host this runs on runs locally
on() { local h=$1; shift; if [ "$h" = "$(hostname)" ]; then bash -c "$*"; else ssh "$h" "$*"; fi; }
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${SSR_RESULTS:-$HOME/ssr-results}/$EXP/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
cat > "$OUT/meta.txt" <<META
started  $(date -Iseconds)
by       $USER@$(hostname)
command  sweep.sh $TAG $SECS $CAP $*
system   scarHW (bench/baselines/scarHW rev 3: rev 2 as the paper + JOIN and the timer fix), $N replicas ${HOSTS[*]}, every node proposes
round    round_ns=$ROUND adj_ns=$ADJ boot_ns=$BOOT engines=$ENGINES (1: vanilla; G > 1: pipelined, Fig. 2b)
capacity $CAP requests/s per node; a request is $VALUE B = $((VALUE / 64)) 64-B commands
cores    ${HCORES[*]} (P,C per host in HOSTS order)
rejoin   $([ "$REJOIN" = 1 ] && echo "on: scar-bench --rejoin --rejoin-backoff-us ${REJOIN_BACKOFF_US:-0}, state transfer over p2 ($XFER_IPS)" || echo off)
mode     scarhw
page     $((VALUE + 64))
META
B=/tmp/scar-bench
# root cannot read the NFS tree (root squash): every host runs a copy in /tmp
for h in "${HOSTS[@]}"; do on $h "cp ~/SSR/bench/bin/scar-bench /tmp/scar-bench" || exit 1; done
printf 'load_pct\thost\tnode\tmode\tarrivals\tinterval_ns\tseconds\tproposed\trejected\tcommitted\toffered_rps\tcommitted_rps\trecords\tlost\town_unmatched\town_synced\ttorn\tseen_late\tsched_late\tsched_stalls\tsched_lag_max_us\tsched_lag_max_at_s\tpeers\tlat_min\tlat_p50\tlat_p90\tlat_p99\tlat_p999\tlat_max\tlat_mean\n' > "$OUT/sweep.tsv"
# --start-at is a CLOCK_REALTIME instant, and the hosts' system clocks are not synchronised (2026-10-14: -14 12 s
# and gpu-02 19.5 min behind -11; nothing disciplines them since the lab's NTP/PTP was set aside): each host gets
# the instant in its own clock, from its offset to HOSTS[0] measured here (ssh round trip midpoint, ~ms).
OFS=()
for h in "${HOSTS[@]}"; do
    OFS+=($(python3 - "$h" "${HOSTS[0]}" <<'PY'
import subprocess, sys, time
def now(h):
    a = time.time(); r = float(subprocess.check_output(["ssh", h, "date +%s.%N"]) if h != __import__("socket").gethostname()
                                else subprocess.check_output(["date", "+%s.%N"])); b = time.time()
    return r - (a + b) / 2
print("%.4f" % (now(sys.argv[1]) - now(sys.argv[2])))
PY
))
done
echo "clock     offsets to ${HOSTS[0]} (s): ${OFS[*]}" >> "$OUT/meta.txt"
for load in "$@"; do
    iv=$(python3 -c "print(1e9 / ($CAP * $load / 100))")
    # RETRIES (default 0): a point where a node halted is run again, up to RETRIES times; the halted
    # attempt's logs are kept as HOST_LOAD_tryK.log and meta.txt notes it (2026-10-14: the earlier
    # 2026-10-11 runs redid such points by hand)
    for try in $(seq 0 ${RETRIES:-0}); do
        for i in "${!HOSTS[@]}"; do
            m=$(echo $MACS | cut -d, -f$((i+1)))
            on ${HOSTS[$i]} "sudo -n $B disable; sudo -n $B configure --node $i --count $N --value $VALUE --round-ns $ROUND \
                --adj-ns $ADJ --boot-ns $BOOT --engines $ENGINES --src-mac $m --peer-macs $MACS" > /dev/null
        done
        for i in "${!HOSTS[@]}"; do on ${HOSTS[$i]} "sudo -n $B enable"; done
        at=$(on ${HOSTS[0]} 'date +%s.%N' | python3 -c "import sys; print(float(sys.stdin.read()) + 3)")
        for i in "${!HOSTS[@]}"; do
            ati=$(python3 -c "print($at + ${OFS[$i]})")
            on ${HOSTS[$i]} "sudo -n $B run --seconds $SECS --interval-ns $iv --cores ${HCORES[$i]} --start-at $ati \
                --hist /tmp/scar_hist_$load.txt $([ "$REJOIN" = 1 ] && echo "--rejoin --rejoin-backoff-us ${REJOIN_BACKOFF_US:-0} \
                --xfer-peers $XFER_IPS --xfer-netns ${CARDS[$i]}_p2")" > "$OUT/${HOSTS[$i]}_$load.log" 2>&1 &
        done
        wait
        [ "$REJOIN" = 1 ] && break
        [ $(for h in "${HOSTS[@]}"; do grep -lE '^SUMMARY.* halts=0( |$)' "$OUT/${h}_$load.log"; done | wc -l) -eq $N ] && break
        [ $try -lt ${RETRIES:-0} ] || break
        echo "note     load $load: a node halted in attempt $try, run again" >> "$OUT/meta.txt"
        for h in "${HOSTS[@]}"; do mv "$OUT/${h}_$load.log" "$OUT/${h}_${load}_try$try.log"; done
        for h in "${HOSTS[@]}"; do on $h "sudo -n $B disable"; done
    done
    # the latency histograms (E1's CDF): root writes them to /tmp, copied next to the logs
    for i in "${!HOSTS[@]}"; do on ${HOSTS[$i]} "cat /tmp/scar_hist_$load.txt" > "$OUT/${HOSTS[$i]}_$load.hist"; done
    for i in "${!HOSTS[@]}"; do on ${HOSTS[$i]} "sudo -n $B disable"; done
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
          f"halts {kv['halts']}/{kv['halt_reason']} lag {kv['sched_lag_max_us']} eng {kv.get('eng_mean_us')} "
          f"outages {kv.get('outages')} out_p50 {kv.get('out_p50_us')} lost {kv.get('own_lost')} xfer {kv.get('own_xfer')}")
PY
done
echo "$OUT"
