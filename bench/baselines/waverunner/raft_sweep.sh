#!/bin/bash
# raft_sweep.sh EXP/TAG CAPACITY LOAD:SECONDS ... - Waverunner's E1 load ladder run by wvr-raft, i.e. with its
# control plane (bench/wvr_raft.c) in the loop, in E1's setting: requests at the leader only (--solo), a full
# proposal ring (256) rejects, 960-B requests, MCDMA batch 16 / 2000 ns. sweep.sh measures the same with
# wvr-bench, which has no control plane: it configures the registers and enables the hardware, and its consumer
# reads only each message's type. With the control plane the consumer also keeps every entry in the software log
# (the log ring of the driver holds 2^11 messages; the leader needs the entries to bring a follower up to date).
#
# Each point starts the replicas afresh (an election in software, then the hardware, before the schedule
# starts). Output: $SSR_RESULTS/EXP/<stamp>_TAG/ with meta.txt, per point <host>_<load>.out / .events and the
# proposer's <host>_<load>.hist, and sweep.tsv in wvr-bench's sweep.sh columns (one row a point, the proposer's).
#   raft_sweep.sh e1_comparison/wvr_raft_e1 3897000 10:30 20:30 30:30 40:30 50:600 60:30 70:600 80:600 90:600 95:600 110:600
#
# KV=1: the key-value store (docs/kvstore.md, wvr-raft --kv) instead of the opaque requests: CAPACITY is then in
# 64-B COMMANDS a second at the leader (its YCSB clients pack them into 960-B pieces, one log entry each, a budget of
# KV_PIECE_RATE pieces/s, default wvr-raft's 90 % of 3.897 M; with the store Waverunner commits ~1.8 M pieces/s and
# wvr-raft's producer packs ~20 M commands/s (it copies each piece twice: for the hardware and for a software
# re-proposal), 2026-11-04: KV_PIECE_RATE=1260000 (70 %: the budget sweep's best, docs/kvstore.md 7c), CAPACITY 20000000); every replica applies the log on KV_PARTS apply threads (KV_CORES per host). Each host's
# KVSUMMARY goes to kv_sweep.tsv (scripts/kv_tsv.py), the leader's command latencies to <host>_<load>.kvhist, every
# replica's state digests to <host>_<load>.digest (scripts/kv_digest_cmp.py compares them).
#   KV=1 raft_sweep.sh e18_kv/wvr_ycsba 50000000 10:20 30:20 50:20 70:20 90:20 95:20 110:20
set -u
SPEC=$1 CAP=$2; shift 2
EXP=${SPEC%/*} TAG=${SPEC##*/}
OP=${OP:-960} BATCH=${BATCH:-16} BATCH_TO=${BATCH_TO:-2000}
ELECTION_MS=${ELECTION_MS:-150} HEARTBEAT_MS=${HEARTBEAT_MS:-15}
# PREFER=I: replica I wins the first election (wvr-raft --prefer-leader): the leader's host is the
# measurement's (a Xeon leader holds 3.9 M requests/s, gpu-02's EPYC 3.6 M)
PREFER=${PREFER:-}
# the replicas (E1's cluster); HOSTS / CARDS / MACS / IPS in the environment move it (xtraffic_base.sh: -12 / -13 / gpu-02)
read -ra HOSTS <<< "${HOSTS:-inet-p4lab-11 inet-p4lab-12 inet-p4lab-13}"
read -ra CARDS <<< "${CARDS:-fpga1 fpga2 fpga3}"
MACS=${MACS:-00:0a:35:06:09:3c,00:0a:35:06:0b:72,00:0a:35:06:0b:84}
IPS=${IPS:-177.0.1.1,177.0.2.1,177.0.3.1}
# CTL=1 (2026-11-05, E14): the software Raft's TCP over each card's p2 (namespace <card>_p2, address 177.0.K.2 for
# fpgaK, ssrd's), the raw socket of a replica left out of RequestVoteFPGA stays on p1 (wvr-raft --ctl-netns).
CTL=${CTL:-0}
# RETX_KB=K (2026-11-07, E14's buffer study): wvr-raft --retx-kb K, only K KiB of the bitstream's retransmission buffer
RETX_KB=${RETX_KB:-}
CTL_IPS=${CTL_IPS:-$(for c in ${CARDS[*]}; do printf '177.0.%s.2,' "${c#fpga}"; done | sed 's/,$//')}
# producer, consumer, Raft, copier (wvr_raft.c), off the mqnic vectors; gpu-02: one NUMA node, its NIC interrupts moved to 0-7,16-23
declare -A CORES=([inet-p4lab-11]=33,31,35,37 [inet-p4lab-12]=33,31,35,37 [inet-p4lab-13]=41,39,43,45 [inet-p4lab-14]=33,31,35,37 [inet-p4lab-gpu-01]=10,8,12,14 [inet-p4lab-gpu-02]=10,8,12,14)
N=${#HOSTS[@]}
KV=${KV:-0} KV_PARTS=${KV_PARTS:-8} KV_KEYS=${KV_KEYS:-10000000} KV_ZIPF=${KV_ZIPF:-0.99} KV_READ=${KV_READ:-50}
# the apply threads: NIC-node cores clear of CORES (the GPU servers: their bench half's free cores)
declare -A KV_CORES=([inet-p4lab-11]=17,19,21,23,25,27,29,39 [inet-p4lab-12]=17,19,21,23,25,27,29,39 [inet-p4lab-13]=17,19,21,23,25,27,29,31 [inet-p4lab-14]=17,19,21,23,25,27,29,39 [inet-p4lab-gpu-01]=9,11,13,15,25,27,29,31 [inet-p4lab-gpu-02]=9,11,13,15,25,27,29,31)
on() { local h=$1; shift; if [ "$h" = "$(hostname)" ]; then bash -c "$*"; else ssh -o BatchMode=yes "$h" "$*"; fi; }
OUT=${SSR_RESULTS:-$HOME/ssr-results}/$EXP/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
cat > "$OUT/meta.txt" <<META
started  $(date -Iseconds)
command  raft_sweep.sh $SPEC $CAP $*
system   Waverunner rev 4 WITH its control plane (bench/wvr_raft.c, wvr-raft --solo), $N replicas ${HOSTS[*]}
capacity $CAP requests/s (wvr-bench's measured capacity); a request is $OP B = $((OP / 64)) 64-B commands; MCDMA batch $BATCH, timeout $BATCH_TO ns
control  software Raft over $([ "$CTL" = 1 ] && echo "p2 ($CTL_IPS)" || echo "p1 ($IPS)")
retx     ${RETX_KB:-256} KiB used of the bitstream's retransmission buffer (wvr-raft prints both)
timers   election ${ELECTION_MS} ms, heartbeat ${HEARTBEAT_MS} ms${PREFER:+; replica $PREFER (${HOSTS[$PREFER]}) leads first (--prefer-leader)}
software the host log's operations copied into the software log by a copier thread, the consumer prefetching each batch (2026-10-16)
mode     waverunner
page     $((OP + 64))
spread   0 (only the leader proposes), full ring: reject
META
[ "$KV" = 1 ] && echo "app      kv: $KV_PARTS partitions, $KV_KEYS keys, zipf $KV_ZIPF, $KV_READ % reads, piece budget ${KV_PIECE_RATE:-3507300}/s; CAPACITY in commands/s at the leader" >> "$OUT/meta.txt"
for i in "${!HOSTS[@]}"; do
    on ${HOSTS[$i]} "IF=\$(sudo -n ip netns exec ${CARDS[$i]}_p1 ip -br link | awk '\$1 != \"lo\" {print \$1}' | head -1);
        for j in \$(seq 0 $((N - 1))); do [ \$j = $i ] && continue; ip=\$(echo $IPS | cut -d, -f\$((j+1))); mac=\$(echo $MACS | cut -d, -f\$((j+1)));
            sudo -n ip netns exec ${CARDS[$i]}_p1 ip neigh replace \$ip lladdr \$mac dev \$IF nud permanent; done;
        cp ~/SSR/bench/bin/wvr-raft /tmp/wvr-raft; sudo -n rm -f /tmp/wvr_raft_out.*" || exit 1
done
printf 'load_pct\thost\tnode\tmode\tarrivals\tinterval_ns\tseconds\tproposed\trejected\tcommitted\toffered_rps\tcommitted_rps\trecords\tlost\town_unmatched\town_synced\ttorn\tseen_late\tsched_late\tsched_stalls\tsched_lag_max_us\tsched_lag_max_at_s\tpeers\tlat_min\tlat_p50\tlat_p90\tlat_p99\tlat_p999\tlat_max\tlat_mean\n' > "$OUT/sweep.tsv"
for pt in "$@"; do
    load=${pt%:*} secs=${pt#*:}
    iv=$(python3 -c "print(1e9 / ($CAP * $load / 100))")
    for i in "${!HOSTS[@]}"; do
        h=${HOSTS[$i]}
        kvargs=
        [ "$KV" = 1 ] && kvargs="--kv --kv-parts $KV_PARTS --kv-keys $KV_KEYS --kv-zipf $KV_ZIPF --kv-read-pct $KV_READ --kv-cores ${KV_CORES[$h]} ${KV_PIECE_RATE:+--kv-piece-rate $KV_PIECE_RATE} --kv-hist /tmp/wvr_raft_out.kvhist --kv-digest /tmp/wvr_raft_out.digest"
        on $h "sudo -n rm -f /tmp/wvr_raft_out.*; sudo -n /tmp/wvr-raft $kvargs --node $i --count $N --macs $MACS --ips $IPS --netns ${CARDS[$i]}_p1 $([ "$CTL" = 1 ] && echo "--ctl-netns ${CARDS[$i]}_p2 --ctl-ips $CTL_IPS") --op $OP --batch $BATCH \
            --batch-timeout-ns $BATCH_TO --interval-ns $iv --seconds $secs --start-in-ms 4000 --election-ms $ELECTION_MS \
            --heartbeat-ms $HEARTBEAT_MS --cores ${CORES[$h]} --solo ${PREFER:+--prefer-leader $PREFER} ${RETX_KB:+--retx-kb $RETX_KB} --out /tmp/wvr_raft_out; sudo -n chmod a+r /tmp/wvr_raft_out.*" \
            > "$OUT/${h}_$load.out" 2>&1 &
    done
    wait
    for h in "${HOSTS[@]}"; do
        on $h "cat /tmp/wvr_raft_out.events" > "$OUT/${h}_$load.events"
        grep -q "proposer=1" "$OUT/${h}_$load.out" && on $h "cat /tmp/wvr_raft_out.hist" > "$OUT/${h}_$load.hist"
        # every replica's timeline, a line per --tl-us bin of the schedule (100 us since 2026-11-03, 1 ms before) (E11's throughput against time; a
        # follower's log_applied column is its own view of the log, E14's victim against normal replicas, 2026-10-25)
        on $h "cat /tmp/wvr_raft_out.tl" > "$OUT/${h}_$load.tl"
        if [ "$KV" = 1 ]; then
            on $h "cat /tmp/wvr_raft_out.digest" > "$OUT/${h}_$load.digest"
            grep -q "proposer=1" "$OUT/${h}_$load.out" && on $h "cat /tmp/wvr_raft_out.kvhist" > "$OUT/${h}_$load.kvhist"
        fi
    done
    [ "$KV" = 1 ] && python3 "$(dirname "$0")/../../scripts/kv_tsv.py" "$OUT" "$load" "${HOSTS[@]}"
    python3 - "$OUT" "$load" "$secs" "$iv" "${HOSTS[@]}" <<'PY'
import sys
out, load, secs, iv, *hosts = sys.argv[1:]
for node, host in enumerate(hosts):
    s = [l for l in open(f"{out}/{host}_{load}.out") if l.startswith("SUMMARY")]
    if not s:
        print(f"load {load}%: {host} printed no SUMMARY"); continue
    kv = dict(x.split("=", 1) for x in s[0].split()[1:])
    if kv["proposer"] != "1":
        continue
    row = [load, host, node, "waverunner", "poisson", iv, secs, kv["offered"], kv["rejected"], kv["committed"],
           kv["offered_per_s"], kv["committed_per_s"], kv["log_applied"], 0, 0, 1, 0, 0, kv["sched_late"], 0,
           kv["sched_lag_max_us"], 0, 0, "nan", kv["p50_us"], "nan", kv["p99_us"], kv["p999_us"], kv["max_us"], kv["mean_us"]]
    open(f"{out}/sweep.tsv", "a").write("\t".join(map(str, row)) + "\n")
    print(f"load {load}% ({secs} s) node {node}: committed {float(kv['committed_per_s'])/1e6:.3f} M/s of offered "
          f"{float(kv['offered_per_s'])/1e6:.3f}, rejected {100 * int(kv['rejected']) / max(1, int(kv['offered'])):.2f} %, "
          f"mean {kv['mean_us']} p99 {kv['p99_us']} p999 {kv['p999_us']} max {kv['max_us']} us, lag {kv['sched_lag_max_us']} us, "
          f"elections {kv['elections']} hw_on {kv['hw_on']}")
PY
done
echo "$OUT"
