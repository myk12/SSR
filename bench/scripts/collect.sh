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
# SSR_CFG / SSR_CPUS as in sweep.sh.
# SSR_ARRIVAL=periodic (2026-11-22, E2's 90 % breakdown): requests at a fixed interval instead of Poisson. Safe only
# if the interval and the round share no small period (247 ns vs 2000 ns: coprime, the phases cover the round);
# a short period locks the phase (ssr_bench.c, 2026-10-04). Written to meta.txt.
# SSR_HOSTS="h1 h2" limits it to those nodes (the others must not propose then:
# their benches are simply not started).
set -u
# SSR_CPUS default (2026-10-15): the hosts' clean cores, the ones every baseline's script uses. Without it
# ssr-bench took its own default, the NIC node's highest cores (47/45/43/41), which on -11 and -12 are
# interrupted (core 45 on -12: ~47 us every 1.024 s): every SSR run of 2026-10-15 before 15:10 ran there,
# and showed a p99.9 / p99.99 floor (12-14 / 15.5 us at 10 %) that the clean cores do not have (8.8 / ~11).
SSR_CPUS=${SSR_CPUS-"inet-p4lab-11=31 inet-p4lab-12=31 inet-p4lab-13=39 inet-p4lab-14=31 inet-p4lab-gpu-01=8 inet-p4lab-gpu-02=8"}
ARGS="$*"
NAME=${1:?usage: collect.sh EXPERIMENT/TAG SECONDS INTERVAL_NS [BENCH_ARGS...]}; SECS=${2:?}; IV=${3:?}; shift 3; EXTRA="$*"
HERE=$(cd "$(dirname "$0")" && pwd)
BENCH=$(cd "$HERE/../bin" && pwd)/ssr-bench
CFG=${SSR_CFG:-$(cd "$HERE/../cfg" && pwd)/ssr.cfg}   # SSR_CFG: another round configuration
DEV=${SSR_DEV:-/dev/ssr0}
ME=$(hostname)
hosts=${SSR_HOSTS:-$(sed -n 's/^host *= *\([^ #]*\).*/\1/p' "$CFG")}
. "$HERE/run_dir.sh"
ARRIVAL=--poisson
[ "${SSR_ARRIVAL:-poisson}" = periodic ] && ARRIVAL=
echo "arrival  ${SSR_ARRIVAL:-poisson}" >> "$OUT/meta.txt"
pids=
for h in $hosts; do
	# the CSV goes to the host's /tmp (root cannot write the NFS tree) and is fetched afterwards
	cmd="sudo -n $BENCH --dev $DEV --mode ${SSR_MODE:-zc} $ARRIVAL --seconds $SECS --interval-ns $IV $EXTRA --out /tmp/ssr_${NAME//\//_}_$h.csv"
	# SSR_CPUS="host=C ...": that host's bench on cores C and C+2 (sweep.sh)
	for hc in $SSR_CPUS; do [ "${hc%%=*}" = "$h" ] && cmd="$cmd --cpu ${hc#*=}"; done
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
