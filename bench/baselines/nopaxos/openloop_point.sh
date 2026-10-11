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
BYTES=${BYTES:-64}
RATE=${1:?usage: openloop_point.sh RATE_PER_HOST SECONDS OUTDIR [THREADS]}; SECS=${2:?}; OUT=${3:?}; T=${4:-2}
HERE=$(cd "$(dirname "$0")" && pwd)
NB=$(realpath -m "$HERE/../../build/nopaxos")      # NOPaxos's products: bench/build/nopaxos
BIN=$NB/NOPaxos/bench/openloop
ME=$(hostname)
mkdir -p "$OUT"

# host, client namespace, client cores (off the replica's core), node id
CLIENTS=(
  "inet-p4lab-14     fpga5_p2 41,39,37,35 0"
  "inet-p4lab-gpu-01 fpga7_p2 11,9,7,5    1"
  "inet-p4lab-gpu-02 fpga8_p2 11,9,7,5    2"
)
pids=
for c in "${CLIENTS[@]}"; do
	read -r host ns cores node <<< "$c"
	cmd="W=/var/tmp/$USER/nopaxos; cp $BIN \$W/openloop && cd \$W && sudo -n timeout $((SECS + 30)) ip netns exec $ns env LD_LIBRARY_PATH=\$W/lib ./openloop -c cluster.conf -m nopaxos -r $RATE -s $SECS -T $T -C $cores -P 64 -b $BYTES -N $node 2>&1"
	if [ "$host" = "$ME" ]; then bash -c "$cmd" > "$OUT/$host.log" & else ssh -o BatchMode=yes "$host" "$cmd" > "$OUT/$host.log" & fi
	pids="$pids $!"
done
wait $pids
for c in "${CLIENTS[@]}"; do
	read -r host ns cores node <<< "$c"
	echo "$host: $(grep -h '^SUMMARY' "$OUT/$host.log" | tr ' ' '\n' | grep -E '^(committed_rps|lost|sched_lag_max_us|lat_p50|lat_p99|lat_p999|lat_max)=' | paste -sd' ')  resends=$(grep -c ResendRequest "$OUT/$host.log")"
done
