#!/bin/bash
# collect.sh - one load point on every node with the per-request CSV (E2's parts, E3's breakdown, E4's CDF).
#
#   collect.sh EXPERIMENT/TAG SECONDS INTERVAL_NS
#
# Like one point of sweep.sh, plus --out: <host>.csv (one line per request seen
# on that node: own t0 t1 t5 t6, peers' all seven) and <host>.log, in a new run
# directory results/EXPERIMENT/<YYYYmmdd_HHMMSS>_TAG/ (run_dir.sh, runs.py).
# Arguments after INTERVAL_NS go to every synsus-bench (e.g. --cpu 3), and
# SYNSUS_MODE=copy runs the kernel path (write() / read()) instead of zero-copy,
# SYNSUS_MODE=copyfast the kernel path whose write() reads no register per call,
# SYNSUS_MODE=copybusy that with the read() poller spinning on a core of its own;
# both for E4 only, every other experiment is zero-copy.
# SYNSUS_CFG / SYNSUS_CPUS as in sweep.sh.
# SYNSUS_ARRIVAL=periodic (2026-11-22, E2's 90 % breakdown): requests at a fixed interval instead of Poisson. Safe only
# if the interval and the round share no small period (247 ns vs 2000 ns: coprime, the phases cover the round);
# a short period locks the phase (synsus_bench.c, 2026-10-04). Written to meta.txt.
# SYNSUS_HOSTS="h1 h2" limits it to those nodes (the others must not propose then:
# their benches are simply not started).
set -u
# SYNSUS_CPUS default (2026-10-15): the hosts' clean cores, the ones every baseline's script uses. Without it
# synsus-bench took its own default, the NIC node's highest cores (47/45/43/41), which on S2 and S1 are
# interrupted (core 45 on S1: ~47 us every 1.024 s): every Synsus run of 2026-10-15 before 15:10 ran there,
# and showed a p99.9 / p99.99 floor (12-14 / 15.5 us at 10 %) that the clean cores do not have (8.8 / ~11).
SYNSUS_CPUS=${SYNSUS_CPUS-"replica-s2=31 replica-s1=31 replica-s3=39 replica-s4=31 replica-s5=8 replica-s6=8"}
ARGS="$*"
NAME=${1:?usage: collect.sh EXPERIMENT/TAG SECONDS INTERVAL_NS [BENCH_ARGS...]}; SECS=${2:?}; IV=${3:?}; shift 3; EXTRA="$*"
HERE=$(cd "$(dirname "$0")" && pwd)
BENCH=$(cd "$HERE/../bin" && pwd)/synsus-bench
CFG=${SYNSUS_CFG:-$(cd "$HERE/../cfg" && pwd)/synsus.cfg}   # SYNSUS_CFG: another round configuration
DEV=${SYNSUS_DEV:-/dev/synsus0}
ME=$(hostname)
hosts=${SYNSUS_HOSTS:-$(sed -n 's/^host *= *\([^ #]*\).*/\1/p' "$CFG")}
. "$HERE/run_dir.sh"
ARRIVAL=--poisson
[ "${SYNSUS_ARRIVAL:-poisson}" = periodic ] && ARRIVAL=
echo "arrival  ${SYNSUS_ARRIVAL:-poisson}" >> "$OUT/meta.txt"
pids=
for h in $hosts; do
	# the CSV goes to the host's /tmp (root cannot write the NFS tree) and is fetched afterwards
	cmd="sudo -n $BENCH --dev $DEV --mode ${SYNSUS_MODE:-zc} $ARRIVAL --seconds $SECS --interval-ns $IV $EXTRA --out /tmp/synsus_${NAME//\//_}_$h.csv"
	# SYNSUS_CPUS="host=C ...": that host's bench on cores C and C+2 (sweep.sh)
	for hc in $SYNSUS_CPUS; do [ "${hc%%=*}" = "$h" ] && cmd="$cmd --cpu ${hc#*=}"; done
	if [ "$h" = "$ME" ]; then $cmd > "$OUT/$h.log" 2>&1 & else ssh -o BatchMode=yes "$h" "$cmd" > "$OUT/$h.log" 2>&1 & fi
	pids="$pids $!"
done
wait $pids
for h in $hosts; do
	if [ "$h" = "$ME" ]; then sudo -n chown "$(id -u):$(id -g)" "/tmp/synsus_${NAME//\//_}_$h.csv" && mv "/tmp/synsus_${NAME//\//_}_$h.csv" "$OUT/$h.csv"
	else scp -q -o BatchMode=yes "$h:/tmp/synsus_${NAME//\//_}_$h.csv" "$OUT/$h.csv" && ssh -o BatchMode=yes "$h" "sudo -n rm -f /tmp/synsus_${NAME//\//_}_$h.csv"; fi
done
for h in $hosts; do echo "$h: $(grep -E '^commit latency' "$OUT/$h.log" | sed 's/commit latency *//')  lost $(sed -n 's/.*lapping the poller \([0-9]*\),.*/\1/p' "$OUT/$h.log")  torn $(sed -n 's/.*torn reads re-polled \([0-9]*\),.*/\1/p' "$OUT/$h.log")  $(grep -c HALTED "$OUT/$h.log" | sed 's/^0$//; s/^[1-9].*/HALTED/')"; done
ls -la "$OUT"/*.csv | awk '{print $5, $9}'
