#!/bin/bash
# failover.sh TAG SECONDS RATE HALT_AT [RESUME_AT] - Waverunner's failure test (the paper's 6.4) with its
# control plane (bench/wvr_raft.c) on the three baseline cards, every replica's host proposing.
#
# Nodes as sweep.sh: 0 = fpga1 inet-p4lab-11, 1 = fpga2 -12, 2 = fpga3 -13; the rev 4 bitstream
# (build_fwd2) and mqnic_app_wvr (log_depth_log2=11) loaded. Every replica starts empty in software;
# the control plane elects a leader and enables the hardware (5.3) before the schedule starts. RATE is
# each replica's requests/s (Poisson, open loop). At HALT_AT seconds into the schedule the replica that
# is the leader then is halted (HALT_IF=follower: the lowest-id follower then; HALT_NODE=i: that node), at RESUME_AT it resumes (none: it stays
# down). ELECTION_MS (default 150) and HEARTBEAT_MS (default 15): the control plane's timers (the paper
# used a one-second election timeout; Raft's 150-300 ms is the default here).
#
# PTP: ptp4l on each card's p2 port, node 0 the grandmaster, so the replicas' timelines (PHC) line up;
# started here if not running, and the run waits until every slave is within 100 ns.
# Output: $SSR_RESULTS/e5_failures/<stamp>_wvr_TAG/: <host>.events / .tl / .hist / .out, meta.txt.
set -u
TAG=$1 SECS=$2 RATE=$3 HALT_AT=$4 RESUME_AT=${5:--1}
OP=${OP:-960} BATCH=${BATCH:-16} BATCH_TO=${BATCH_TO:-2000}
ELECTION_MS=${ELECTION_MS:-150} HEARTBEAT_MS=${HEARTBEAT_MS:-15}
HOSTS=(inet-p4lab-11 inet-p4lab-12 inet-p4lab-13)
CARDS=(fpga1 fpga2 fpga3)
MACS=00:0a:35:06:09:3c,00:0a:35:06:0b:72,00:0a:35:06:0b:84
IPS=177.0.1.1,177.0.2.1,177.0.3.1
# producer, consumer, control plane: the bench cores (no card interrupt on them, isolate_cores.sh)
declare -A CORES=([inet-p4lab-11]=33,31,35 [inet-p4lab-12]=33,31,35 [inet-p4lab-13]=41,39,43)
on() { local h=$1; shift; if [ "$h" = "$(hostname)" ]; then bash -c "$*"; else ssh -o BatchMode=yes "$h" "$*"; fi; }
OUT=${SSR_RESULTS:-$HOME/ssr-results}/e5_failures/$(date +%Y%m%d_%H%M%S)_wvr_$TAG
mkdir -p "$OUT"
cat > "$OUT/meta.txt" <<META
started   $(date -Iseconds)
command   failover.sh $TAG $SECS $RATE $HALT_AT $RESUME_AT
system    Waverunner rev 4 + its control plane (bench/wvr_raft.c), ${HOSTS[*]}, every replica proposing
load      $RATE requests/s per replica (Poisson), op $OP B, MCDMA batch $BATCH / $BATCH_TO ns
failure   $([ "${VIEW:-0}" = 1 ] && echo "VIEW CHANGE: remove a follower at $HALT_AT s, add it back at $RESUME_AT s; otherwise: ")halt at $HALT_AT s ($([ -n "${HALT_NODE:-}" ] && echo "node $HALT_NODE" || echo "the ${HALT_IF:-leader} then")), resume at $RESUME_AT s (-1: never)
timers    election ${ELECTION_MS} ms (randomised to 2x), heartbeat ${HEARTBEAT_MS} ms
META

# ptp4l on p2 (the same daemon ssrd runs), the grandmaster first
for i in 0 1 2; do
    h=${HOSTS[$i]} c=${CARDS[$i]}
    on $h "IF=\$(sudo -n ip netns exec ${c}_p2 ip -br link | awk '\$1 != \"lo\" {print \$1}' | head -1);
        pgrep -f \"ptp4l -i \$IF\" > /dev/null || { PATH=\$PATH:/usr/sbin:\$HOME/SSR/opt/bin; sudo -n env PATH=\$PATH ip netns exec ${c}_p2 \
            ptp4l -i \$IF -H -2 -m -q $([ $i = 0 ] || echo -s) > /var/tmp/wvr_ptp4l.log 2>&1 < /dev/null & disown; echo \"$h: ptp4l started on \$IF\"; }"
done
for t in $(seq 60); do
    ok=1
    for i in 1 2; do
        off=$(on ${HOSTS[$i]} "tail -1 /var/tmp/wvr_ptp4l.log" | grep -o "master offset *-\?[0-9]*" | awk '{print $3}')
        [ -n "$off" ] && [ "${off#-}" -lt 100 ] || ok=0
    done
    [ $ok = 1 ] && break
    sleep 2
done
[ $ok = 1 ] || { echo "PTP did not converge (see /var/tmp/wvr_ptp4l.log)"; exit 1; }
echo "PTP: slaves within 100 ns"

# static neighbours for the control plane's datagrams between the p1 ports
for i in 0 1 2; do
    on ${HOSTS[$i]} "IF=\$(sudo -n ip netns exec ${CARDS[$i]}_p1 ip -br link | awk '\$1 != \"lo\" {print \$1}' | head -1);
        for j in 0 1 2; do [ \$j = $i ] && continue; ip=\$(echo $IPS | cut -d, -f\$((j+1))); mac=\$(echo $MACS | cut -d, -f\$((j+1)));
            sudo -n ip netns exec ${CARDS[$i]}_p1 ip neigh replace \$ip lladdr \$mac dev \$IF nud permanent; done;
        cp ~/SSR/bench/bin/wvr-raft /tmp/wvr-raft" || exit 1
done

iv=$(python3 -c "print(1e9 / $RATE)")
for i in 0 1 2; do
    h=${HOSTS[$i]}
    halt=""
    if [ -n "${HALT_NODE:-}" ]; then [ "$HALT_NODE" = $i ] && halt="--halt-at $HALT_AT --resume-at $RESUME_AT"
    else halt="--halt-at $HALT_AT --resume-at $RESUME_AT --halt-if ${HALT_IF:-leader}"; fi
    # VIEW=1: no failure, a view change instead (the paper's Figure 9): at HALT_AT the leader removes its
    # lowest-id follower, at RESUME_AT it adds it back
    [ "${VIEW:-0}" = 1 ] && halt="--leave-at $HALT_AT --rejoin-at $RESUME_AT"
    on $h "sudo -n /tmp/wvr-raft --node $i --count 3 --macs $MACS --ips $IPS --netns ${CARDS[$i]}_p1 --op $OP --batch $BATCH \
        --batch-timeout-ns $BATCH_TO --interval-ns $iv --seconds $SECS --start-in-ms 4000 --election-ms $ELECTION_MS \
        --heartbeat-ms $HEARTBEAT_MS --cores ${CORES[$h]} --out /tmp/wvr_raft_out $halt; \
        sudo -n chmod a+r /tmp/wvr_raft_out.*" > "$OUT/$h.out" 2>&1 &
done
wait
for h in "${HOSTS[@]}"; do
    for x in events tl hist; do on $h "cat /tmp/wvr_raft_out.$x" > "$OUT/$h.$x"; done
    echo "$h: $(grep SUMMARY "$OUT/$h.out" | tr ' ' '\n' | grep -E '^(offered|rejected|skipped|committed|unseen|elections|hw_on|hw_off|snapshots_in|truncated|mean_us|max_us)=' | paste -sd' ')"
done
echo "$OUT"
