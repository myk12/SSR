#!/bin/bash
# crash.sh TAG REPS LOAD% [VICTIM] - scarHW through one crash (the baseline comparison's failure
# recovery, 2026-10-14). Per repetition: configure and enable the three nodes as sweep.sh does, run
# scar-bench on all three for SECS (default 10) at LOAD% of the capacity, and at CRASH_AT s (default 5)
# disable the VICTIM's engine (default node 2): it stops sending, a fail-stop crash of its NIC. POPUC
# (Alg. 2) needs no reconfiguration: the survivors suspect it at their round timeout and decide
# without it. What this measures is the survivors' service gap: their maximum latency (a request in
# flight at the crash waits for the suspicion) against the same run's p99.9, and whether a survivor
# halted. ENGINES / ROUND / ADJ / BOOT / VALUE as sweep.sh. Output: $SYNSUS_RESULTS/e5_failures/<stamp>_TAG/.
set -u
TAG=$1 REPS=$2 LOAD=$3 VICTIM=${4:-2}
VALUE=${VALUE:-960} ROUND=${ROUND:-2700} ADJ=${ADJ:-1600} BOOT=${BOOT:-1600} ENGINES=${ENGINES:-1}
SECS=${SECS:-10} CRASH_AT=${CRASH_AT:-5}
HOSTS=(replica-s2 replica-s1 replica-s3)
MACS=00:0a:35:06:09:3c,00:0a:35:06:0b:72,00:0a:35:06:0b:84
CORES=(33,31 33,31 41,39)
N=3
CAP=$((1000000000 * ENGINES / (2 * ROUND)))
OUT=${SYNSUS_RESULTS:-$HOME/synsus-results}/e5_failures/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
cat > "$OUT/meta.txt" <<META
started  $(date -Iseconds)
command  crash.sh $TAG $REPS $LOAD $VICTIM
system   scarHW (bench/baselines/scarHW rev 2), ${HOSTS[*]}, every node proposes
round    round_ns=$ROUND adj_ns=$ADJ boot_ns=$BOOT engines=$ENGINES value=$VALUE
load     $LOAD % of $CAP values/s per node; $SECS s a run, node $VICTIM disabled at $CRASH_AT s
META
B=/tmp/scar-bench
for h in "${HOSTS[@]}"; do ssh $h "cp ~/Synsus/bench/bin/scar-bench $B" || exit 1; done
iv=$(python3 -c "print(1e9 / ($CAP * $LOAD / 100))")
for r in $(seq 1 $REPS); do
    for i in 0 1 2; do
        ssh ${HOSTS[$i]} "sudo -n $B disable; sudo -n $B configure --node $i --count $N --value $VALUE --round-ns $ROUND \
            --adj-ns $ADJ --boot-ns $BOOT --engines $ENGINES --src-mac $(echo $MACS | cut -d, -f$((i+1))) --peer-macs $MACS" > /dev/null
    done
    for i in 0 1 2; do ssh ${HOSTS[$i]} "sudo -n $B enable"; done
    at=$(ssh ${HOSTS[0]} 'date +%s.%N' | python3 -c "import sys; print(float(sys.stdin.read()) + 3)")
    for i in 0 1 2; do
        ssh ${HOSTS[$i]} "sudo -n $B run --seconds $SECS --interval-ns $iv --cores ${CORES[$i]} --start-at $at \
            --hist /tmp/scar_crash_hist.txt" > "$OUT/${HOSTS[$i]}_r$r.log" 2>&1 &
    done
    # the crash, CRASH_AT s into the schedule, stamped with the victim's CLOCK_REALTIME
    ssh ${HOSTS[$VICTIM]} "python3 -c 'import time; time.sleep(max(0, $at + $CRASH_AT - time.time()))'; \
        date +%s.%N; sudo -n $B disable" > "$OUT/crash_r$r.txt"
    wait
    for i in 0 1 2; do ssh ${HOSTS[$i]} "cat /tmp/scar_crash_hist.txt" > "$OUT/${HOSTS[$i]}_r$r.hist"; done
    for i in 0 1 2; do ssh ${HOSTS[$i]} "sudo -n $B disable"; done
    for i in 0 1 2; do
        echo "rep $r ${HOSTS[$i]}: $(grep -h '^SUMMARY' "$OUT/${HOSTS[$i]}_r$r.log" | tr ' ' '\n' | \
            grep -E '^(committed_per_s|delivered_per_s|halts|halt_reason|p999_us|max_us|mean_us)=' | paste -sd' ')"
    done
done
echo "$OUT"
