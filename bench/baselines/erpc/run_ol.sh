#!/bin/bash
# run_ol.sh TAG SECONDS CAPACITY LOAD% ... - eRPC's Raft (apps/smr + erpc.patch) under an open-loop load for the
# SSR evaluation's E1: the same ladder and output as SSR's, Mu's and Waverunner's sweeps. Replica 0 (the leader,
# where the requests are made, as Mu's leader) on inet-p4lab-14 mlx5_1 (rdma2, 177.2.2.1), 1 on inet-p4lab-gpu-01
# (rdma3), 2 on inet-p4lab-gpu-02 (rdma4); N=4 adds inet-p4lab-13 (rdma1) as replica 3 (Raft wants an odd count:
# N=4 is a cluster of four, a majority of three). The leader is made replica 0 by a shorter election timeout
# (300 ms against 3000); a point where another replica led is reported and kept out of sweep.tsv.
# A point offers LOAD% of CAPACITY requests/s of 960 B (15 64-B commands) for SECONDS, Poisson, into a queue of
# 256 that rejects when full; latency from the scheduled time to the commit at the leader.
# Needs on every host: the eRPC tree built (bench/build/erpc/eRPC, README.md), 2-MB hugepages on the NIC's node
# (set here to 1536 if fewer; given back with ERPC_HUGE_RELEASE=1 after the run).
# Output: $SSR_RESULTS/EXP (default e1_comparison)/<stamp>_TAG/ with meta.txt, per point <host>_<load>.log, the
# leader's <host>_<load>.hist, and sweep.tsv in ssr-bench's columns.
# KV=1 (2026-11-03, docs/kvstore.md): SSR's key-value store (smr --kv): CAPACITY is then in 64-B COMMANDS/s and
# LOAD% of it is offered as YCSB commands, batched into 960-B pieces under the piece budget (KV_PIECE_RATE,
# default 54 k = 50 % of the measured 108 k requests/s: the budget sweep's best, docs/kvstore.md 7c); KV_PARTS (8) / KV_KEYS (10000000) / KV_ZIPF (0.99) / KV_READ (50);
# every replica applies; per point also <host>_<load>.kvhist (the leader's commands) and .digest, and kv_sweep.tsv
# (scripts/kv_tsv.py: every replica's KVSUMMARY).
set -u
TAG=$1 SECS=$2 CAP=$3; shift 3
N=${N:-3} EXP=${EXP:-e1_comparison}
HERE=$(cd "$(dirname "$0")" && pwd)
E=$(realpath -m "$HERE/../../build/erpc/eRPC")
RES=${SSR_RESULTS:-$HOME/ssr-results}/$EXP
OUT=$RES/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
HOSTS=(inet-p4lab-14 inet-p4lab-gpu-01 inet-p4lab-gpu-02 inet-p4lab-13)
IPS=(177.2.2.1 177.2.3.1 177.2.4.1 177.2.1.1)
PORT=(0 1 1 0)          # eRPC's index among ACTIVE ports: the GPU servers' NCCL port (mlx5_0) is up and counts first
CORE=(40 10 10 40)      # the worker's core: on the NIC's NUMA node, off the hosts' interrupt cores
# KV=1: the store's apply threads, the same node, apart from the worker
KV_CORES=("24,26,28,30,32,34,36,38" "12,13,14,15,27,28,29,30" "12,13,14,15,27,28,29,30" "24,26,28,30,32,34,36,38")
KV=${KV:-0} KV_PARTS=${KV_PARTS:-8} KV_KEYS=${KV_KEYS:-10000000} KV_ZIPF=${KV_ZIPF:-0.99} KV_READ=${KV_READ:-50}
KV_PIECE_RATE=${KV_PIECE_RATE:-54000}
on() { if [ "$1" = "$(hostname)" ]; then bash -c "$2"; else ssh -n -o BatchMode=yes -o ConnectTimeout=20 "$1" "$2"; fi; }
cat > "$OUT/meta.txt" <<META
started  $(date -Iseconds)
by       $USER@$(hostname)
command  run_ol.sh $TAG $SECS $CAP $*
system   eRPC Raft (NSDI'19, erpc-io/eRPC de83dab3 apps/smr + SSR bench/baselines/erpc/erpc.patch), RoCE (IPv4 RoCE v2
         GID), $N replicas ${HOSTS[*]:0:$N}, replica 0 leading and making the requests (one entry in flight at the leader)
capacity $CAP requests/s; a request is 960 B = 15 64-B commands; queue 256, full rejects
mode     erpc
page     1024
META
[ "$KV" = 1 ] && echo "app      kv: $KV_PARTS partitions, $KV_KEYS keys, zipf $KV_ZIPF, $KV_READ % reads, piece budget $KV_PIECE_RATE/s; capacity in commands/s" >> "$OUT/meta.txt"
printf 'load_pct\thost\tnode\tmode\tarrivals\tinterval_ns\tseconds\tproposed\trejected\tcommitted\toffered_rps\tcommitted_rps\trecords\tlost\town_unmatched\town_synced\ttorn\tseen_late\tsched_late\tsched_stalls\tsched_lag_max_us\tsched_lag_max_at_s\tpeers\tlat_min\tlat_p50\tlat_p90\tlat_p99\tlat_p999\tlat_max\tlat_mean\n' > "$OUT/sweep.tsv"
# eRPC reads its process table as ../eRPC/scripts/autorun_process_file from its working directory: the tree is
# shared over NFS, so one file serves every host, and every process runs from the tree's top
for i in $(seq 0 $((N - 1))); do echo "${IPS[$i]} 31850 0"; done > "$E/scripts/autorun_process_file"
cp "$E/scripts/autorun_process_file" "$OUT/process_file"
for i in $(seq 0 $((N - 1))); do   # 2-MB hugepages on node 0 (the ConnectX's node on -14 and the one-node GPU servers)
  h=${HOSTS[$i]}
  on $h 'f=/sys/devices/system/node/node0/hugepages/hugepages-2048kB/nr_hugepages; [ $(cat $f) -ge 1536 ] || echo 1536 | sudo -n tee $f >/dev/null; echo "$(hostname): node0 hugepages $(cat $f)"' | tee -a "$OUT/meta.txt"
done
for load in "$@"; do
  rate=$(python3 -c "print($CAP * $load / 100)")
  declare -A PID=()
  for i in $(seq 0 $((N - 1))); do
    h=${HOSTS[$i]} el=$([ $i = 0 ] && echo 300 || echo 3000)
    kvargs=$([ "$KV" = 1 ] && echo "--kv --kv_parts $KV_PARTS --kv_keys $KV_KEYS --kv_zipf $KV_ZIPF --kv_read_pct $KV_READ --kv_cores ${KV_CORES[$i]} --kv_piece_rate $KV_PIECE_RATE")
    # only smr goes to the background (a list joined by && before & would hold the $( ) pipe open)
    PID[$i]=$(on $h "mkdir -p /tmp/erpc_run.\$USER; cd $E; sudo -n env ERPC_GID_INDEX=3 MLX5_SINGLE_THREADED=1 MLX5_SHUT_UP_BF=0 \
      nohup build/smr --num_processes $N --num_raft_servers $N --process_id $i --numa_node 0 --phy_port ${PORT[$i]} \
      --core ${CORE[$i]} --election_ms $el --ol_rate $rate --ol_seconds $SECS --ol_leadin_ms 5000 \
      --ol_out /tmp/erpc_run.\$USER/out $kvargs > /tmp/erpc_run.\$USER/log 2>&1 < /dev/null & echo \$!")
  done
  sleep $(python3 -c "print(int($SECS) + 12)")
  for i in $(seq 0 $((N - 1))); do
    h=${HOSTS[$i]}
    for t in $(seq 20); do on $h "grep -q ^SUMMARY /tmp/erpc_run.\$USER/log" && break; sleep 1; done
    on $h "cat /tmp/erpc_run.\$USER/log" > "$OUT/${h}_$load.log"
    on $h "sudo -n kill ${PID[$i]} 2>/dev/null; true"      # normally gone already: smr exits 3 s after its schedule
    [ $i = 0 ] && on $h "cat /tmp/erpc_run.\$USER/out.hist" > "$OUT/${h}_$load.hist"
    if [ "$KV" = 1 ]; then
      [ $i = 0 ] && on $h "cat /tmp/erpc_run.\$USER/out.kvhist" > "$OUT/${h}_$load.kvhist"
      on $h "cat /tmp/erpc_run.\$USER/out.digest" > "$OUT/${h}_$load.digest"
    fi
  done
  [ "$KV" = 1 ] && python3 "$HERE/../../scripts/kv_tsv.py" "$OUT" "$load" "${HOSTS[@]:0:$N}"
  python3 - "$OUT" "$load" "$SECS" "$rate" "${HOSTS[@]:0:$N}" <<'PY'
import sys
out, load, secs, rate, *hosts = sys.argv[1:]
iv = 1e9 / float(rate)
lead = None
for node, host in enumerate(hosts):
    s = [l for l in open(f"{out}/{host}_{load}.log", errors="replace") if l.startswith("SUMMARY")]
    if not s:
        print(f"load {load}% {host}: no SUMMARY"); continue
    kv = dict(x.split("=", 1) for x in s[0].split()[1:])
    if kv["proposer"] != "1":
        continue
    lead = host
    if node != 0:
        print(f"load {load}%: replica {node} ({host}) led, not replica 0: point left out of sweep.tsv"); break
    lat_min = "nan"
    for l in open(f"{out}/{host}_{load}.hist"):
        if not l.startswith("#") and l.strip():
            lat_min = int(l.split()[0]) / 1000; break
    row = [load, host, 0, "erpc", "poisson", iv, secs, kv["offered"], kv["rejected"], kv["committed"],
           kv["offered_per_s"], kv["committed_per_s"], 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, lat_min, kv["p50_us"], "nan",
           kv["p99_us"], kv["p999_us"], kv["max_us"], kv["mean_us"]]
    open(f"{out}/sweep.tsv", "a").write("\t".join(map(str, row)) + "\n")
    print(f"load {load}%: {float(kv['committed_per_s'])/1e6:.3f} M/s of {float(kv['offered_per_s'])/1e6:.3f}, "
          f"rejected {100 * int(kv['rejected']) / max(1, int(kv['offered'])):.2f} %, mean {kv['mean_us']} p50 {kv['p50_us']} "
          f"p99 {kv['p99_us']} p999 {kv['p999_us']} p9999 {kv['p9999_us']} max {kv['max_us']} us")
if lead is None:
    print(f"load {load}%: nobody led")
PY
done
if [ "${ERPC_HUGE_RELEASE:-0}" = 1 ]; then
  for i in $(seq 0 $((N - 1))); do on ${HOSTS[$i]} 'for f in /sys/devices/system/node/node*/hugepages/hugepages-2048kB/nr_hugepages; do echo 0 | sudo -n tee $f >/dev/null; done'; done
fi
echo "$OUT"
