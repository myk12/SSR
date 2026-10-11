#!/bin/bash
# collect.sh - one load point on every node with the per-request CSV (E2's parts, E3's breakdown, E4's CDF).
#
#   collect.sh EXPERIMENT/TAG SECONDS INTERVAL_NS
#
# Like one point of sweep.sh, plus --out: <host>.csv (one line per request seen
# on that node: own t0 t1 t5 t6, peers' all seven) and <host>.log, in a new run
# directory results/EXPERIMENT/<YYYYmmdd_HHMMSS>_TAG/ (run_dir.sh, runs.py).
# Arguments after INTERVAL_NS go to every ssr-bench (e.g. --cpu 3), and
# SSR_MODE=copy runs the kernel path (write() / read()) instead of zero-copy,
# SSR_MODE=copyfast the kernel path whose write() reads no register per call,
# SSR_MODE=copybusy that with the read() poller spinning on a core of its own;
# both for E4 only, every other experiment is zero-copy.
# SSR_HOSTS="h1 h2" limits it to those nodes (the others must not propose then:
# their benches are simply not started).
set -u
ARGS="$*"
NAME=${1:?usage: collect.sh EXPERIMENT/TAG SECONDS INTERVAL_NS [BENCH_ARGS...]}; SECS=${2:?}; IV=${3:?}; shift 3; EXTRA="$*"
HERE=$(cd "$(dirname "$0")" && pwd)
BENCH=$(cd "$HERE/../bin" && pwd)/ssr-bench
CFG=$(cd "$HERE/../../control" && pwd)/ssr.cfg
DEV=${SSR_DEV:-/dev/ssr0}
ME=$(hostname)
hosts=${SSR_HOSTS:-$(sed -n 's/^host *= *\([^ #]*\).*/\1/p' "$CFG")}
. "$HERE/run_dir.sh"
pids=
for h in $hosts; do
	# the CSV goes to the host's /tmp (root cannot write the NFS tree) and is fetched afterwards
	cmd="sudo -n $BENCH --dev $DEV --mode ${SSR_MODE:-zc} --poisson --seconds $SECS --interval-ns $IV $EXTRA --out /tmp/ssr_${NAME//\//_}_$h.csv"
	if [ "$h" = "$ME" ]; then $cmd > "$OUT/$h.log" 2>&1 & else ssh -o BatchMode=yes "$h" "$cmd" > "$OUT/$h.log" 2>&1 & fi
	pids="$pids $!"
done
wait $pids
for h in $hosts; do
	if [ "$h" = "$ME" ]; then sudo -n chown "$(id -u):$(id -g)" "/tmp/ssr_${NAME//\//_}_$h.csv" && mv "/tmp/ssr_${NAME//\//_}_$h.csv" "$OUT/$h.csv"
	else scp -q -o BatchMode=yes "$h:/tmp/ssr_${NAME//\//_}_$h.csv" "$OUT/$h.csv" && ssh -o BatchMode=yes "$h" "sudo -n rm -f /tmp/ssr_${NAME//\//_}_$h.csv"; fi
done
for h in $hosts; do echo "$h: $(grep -E '^commit latency' "$OUT/$h.log" | sed 's/commit latency *//')  lost $(sed -n 's/.*lapping the poller \([0-9]*\),.*/\1/p' "$OUT/$h.log")  torn $(sed -n 's/.*torn reads re-polled \([0-9]*\),.*/\1/p' "$OUT/$h.log")  $(grep -c HALTED "$OUT/$h.log" | sed 's/^0$//; s/^[1-9].*/HALTED/')"; done
ls -la "$OUT"/*.csv | awk '{print $5, $9}'
