#!/bin/bash
# openloop_point.sh RATE_PER_HOST SECONDS OUTDIR [THREADS]
#
# One load point of the open-loop NOPaxos benchmark: bench/openloop on every
# replica host at once, in that card's p2 namespace (the clients' port; the
# replicas are on p1), RATE_PER_HOST Poisson requests/s each, for SECONDS.
# Writes OUTDIR/<host>.log (the whole output) and prints each host's SUMMARY.
# The binary runs from /var/tmp/$USER/nopaxos (root cannot read the NFS tree);
# replicas.sh start must have run. BYTES (default 64) is the request size: k
# 64-B commands batched into one request (21 = 1344 B is the most a 1500-B MTU
# carries unfragmented: NOPaxos adds ~113 B of framing, the datagram is 1457 B).
set -u
BYTES=${BYTES:-64}; QUEUE=${QUEUE:-256}   # QUEUE: requests a client host holds (waiting + outstanding), full rejects
RATE=${1:?usage: openloop_point.sh RATE_PER_HOST SECONDS OUTDIR [THREADS]}; SECS=${2:?}; OUT=${3:?}; T=${4:-2}
HERE=$(cd "$(dirname "$0")" && pwd)
NB=$(realpath -m "$HERE/../../build/nopaxos")      # NOPaxos's products: bench/build/nopaxos
BIN=$NB/NOPaxos/bench/openloop
ME=$(hostname)
mkdir -p "$OUT"

# host, client namespace, client cores (off the replica's core), node id
CLIENTS=(
  "inet-p4lab-12 fpga2_p2 33,35 0"
  "inet-p4lab-13 fpga3_p2 41,43 1"
  "inet-p4lab-11 fpga1_p2 33,35 2"
)
# KV=1 (docs/kvstore.md): the clients make SSR's key-value store's pieces (one thread: the store's client is one
# producer), RATE = commands/s per host; the same store settings as the replicas' (replicas.sh)
KVENV=
[ "${KV:-0}" = 1 ] && { T=1; KVENV="NOPAXOS_KV=1 NOPAXOS_KV_PARTS=${KV_PARTS:-8} NOPAXOS_KV_KEYS=${KV_KEYS:-10000000} NOPAXOS_KV_ZIPF=${KV_ZIPF:-0.99} NOPAXOS_KV_READ=${KV_READ:-50} NOPAXOS_KV_PIECE_RATE=${KV_PIECE_RATE:-37500} NOPAXOS_KV_OUT=/var/tmp/$USER/nopaxos/kvc"; }
pids=
for c in "${CLIENTS[@]}"; do
	read -r host ns cores node <<< "$c"
	cmd="W=/var/tmp/$USER/nopaxos; cp $BIN \$W/openloop && cd \$W && sudo -n timeout $((SECS + 30)) ip netns exec $ns env LD_LIBRARY_PATH=\$W/lib $KVENV ./openloop -c cluster.conf -m nopaxos -r $RATE -s $SECS -T $T -C $cores -P 64 -b $BYTES -Q $QUEUE -N $node 2>&1"
	if [ "$host" = "$ME" ]; then bash -c "$cmd" > "$OUT/$host.log" & else ssh -o BatchMode=yes "$host" "$cmd" > "$OUT/$host.log" & fi
	pids="$pids $!"
done
wait $pids
for c in "${CLIENTS[@]}"; do
	read -r host ns cores node <<< "$c"
	# the client's whole latency histogram (openloop's HIST lines, 100-ns bins) as <host>.hist, out of the log
	grep -h '^HIST ' "$OUT/$host.log" | cut -c6- > "$OUT/$host.hist"
	[ "${KV:-0}" = 1 ] && { if [ "$host" = "$ME" ]; then cat /var/tmp/$USER/nopaxos/kvc.kvhist; else ssh -o BatchMode=yes "$host" "cat /var/tmp/$USER/nopaxos/kvc.kvhist"; fi; } > "$OUT/$host.kvhist" 2>/dev/null
	sed -i '/^HIST /d' "$OUT/$host.log"
	echo "$host: $(grep -h '^SUMMARY' "$OUT/$host.log" | tr ' ' '\n' | grep -E '^(committed_rps|lost|sched_lag_max_us|lat_p50|lat_p99|lat_p999|lat_max)=' | paste -sd' ')  resends=$(grep -c ResendRequest "$OUT/$host.log")"
done
