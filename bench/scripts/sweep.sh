#!/bin/bash
# sweep.sh - latency against offered load on EVERY node at once (EVALUATION.md E1, E2; E4 with SSR_MODE).
#
#   sweep.sh EXPERIMENT/TAG [SECONDS] [LOAD% ...]
#
# Run it on one host. For each load point it starts ssr-bench on every node
# named in ../cfg/ssr.cfg ([nodeN] host = ...; the local one directly,
# the others over ssh with sudo -n) at the same time, each at LOAD% of its own
# capacity (frags_per_round x rounds/s from ssr.cfg, 875000 req/s at 8000/7),
# with Poisson arrivals for SECONDS (default 20), and waits for all of them.
# The cluster's throughput at a point is the sum of committed_rps over the
# nodes. Default loads 10 20 ... 110.
#
# EXPERIMENT/TAG names the run (run_dir.sh): e1_comparison/ssr, e2_round_length/r4000_sweep.
# SSR_MODE=copy runs the kernel path (write() / read()) instead of zero-copy,
# SSR_MODE=copyfast the kernel path whose write() reads no register per call,
# SSR_MODE=copybusy that with the read() poller spinning on a core of its own;
# both for E4 only, every other experiment is zero-copy.
# Output, in a new run directory results/EXPERIMENT/<YYYYmmdd_HHMMSS>_TAG/ (runs.py; the
# plot scripts take the newest run of each tag unless told otherwise):
#   <host>_<load>.log     each node's full bench output for the point
#   sweep.tsv             one row per (load, host) from the SUMMARY lines
#   ssr.cfg, meta.txt     the configuration and what was run, by whom, from which tree
set -u
# SSR_CPUS default (2026-10-15): the hosts' clean cores, the ones every baseline's script uses. Without it
# ssr-bench took its own default, the NIC node's highest cores (47/45/43/41), which on -11 and -12 are
# interrupted (core 45 on -12: ~47 us every 1.024 s): every SSR run of 2026-10-15 before 15:10 ran there,
# and showed a p99.9 / p99.99 floor (12-14 / 15.5 us at 10 %) that the clean cores do not have (8.8 / ~11).
SSR_CPUS=${SSR_CPUS-"inet-p4lab-11=31 inet-p4lab-12=31 inet-p4lab-13=39 inet-p4lab-14=31 inet-p4lab-gpu-01=8 inet-p4lab-gpu-02=8"}
ARGS="$*"
NAME=${1:?usage: sweep.sh EXPERIMENT/TAG [SECONDS] [LOAD% ...]}; shift
SECONDS_PER_POINT=${1:-20}; [ $# -gt 0 ] && shift
LOADS=${*:-"10 20 30 40 50 60 70 80 90 100 110"}
HERE=$(cd "$(dirname "$0")" && pwd)
BENCH=$(cd "$HERE/../bin" && pwd)/ssr-bench
CFG=${SSR_CFG:-$(cd "$HERE/../cfg" && pwd)/ssr.cfg}   # SSR_CFG: another round configuration (E1's 4 us run)
DEV=${SSR_DEV:-/dev/ssr0}
ME=$(hostname)

round_ns=$(sed -n 's/^round_ns *= *\([0-9]*\).*/\1/p' "$CFG")
frags=$(sed -n 's/^frags_per_round *= *\([0-9]*\).*/\1/p' "$CFG")
hosts=$(sed -n 's/^host *= *\([^ #]*\).*/\1/p' "$CFG")
cap=$(( frags * 1000000000 / round_ns ))
# SSR_CAP: the requests/s per node that LOAD 100 stands for, instead of the round's capacity
# (E1's equal-throughput points: SSR_CAP = 1e8 / (3 nodes x C commands) makes LOAD the
# cluster's Mops/s; C = 31 for 2 KiB pages (1075268, until rev105), 15 for 1 KiB (2222222))
cap=${SSR_CAP:-$cap}
. "$HERE/run_dir.sh"
echo "nodes: $(echo $hosts); capacity $cap req/s per node (round_ns $round_ns, frags_per_round $frags); $SECONDS_PER_POINT s a point, Poisson arrivals; loads: $LOADS"

run_one() {   # host load interval_ns log
	local host=$1 load=$2 iv=$3 log=$4
	# --hist: the commit latency's whole histogram (E1's CDF), written by root to
	# /tmp (root cannot write the NFS tree) and copied next to the log
	local hf=/tmp/ssr_hist_${USER}_$load.txt
	local cmd="sudo -n $BENCH --dev $DEV --mode ${SSR_MODE:-zc} --poisson --seconds $SECONDS_PER_POINT --interval-ns $iv --hist $hf ${BENCH_ARGS:-}"
	# LOGHASH=1 (2026-11-01, local delivery): every node's CRC of the log per 4096 rounds, next to the log as
	# <host>_<load>.loghash; loghash_cmp.py RUN compares the nodes
	local lf=/tmp/ssr_loghash_${USER}_$load.txt
	[ "${LOGHASH:-0}" = 1 ] && cmd="$cmd --loghash $lf"
	# SSR_CPUS="host=C ...": that host's bench on cores C (consumer) and C+2 (producer)
	# instead of its NIC node's top two (-12's core 45 stops ~47 us every 1.024 s, 2026-10-11)
	local hc
	for hc in $SSR_CPUS; do [ "${hc%%=*}" = "$host" ] && cmd="$cmd --cpu ${hc#*=}"; done
	if [ "$host" = "$ME" ]; then $cmd > "$log" 2>&1; cat "$hf" > "${log%.log}.hist"
	else ssh -o BatchMode=yes "$host" "$cmd" > "$log" 2>&1; ssh -o BatchMode=yes "$host" "cat $hf" > "${log%.log}.hist"; fi
	if [ "${LOGHASH:-0}" = 1 ]; then
		if [ "$host" = "$ME" ]; then cat "$lf" > "${log%.log}.loghash"
		else ssh -o BatchMode=yes "$host" "cat $lf" > "${log%.log}.loghash"; fi
	fi
}

tsv=$OUT/sweep.tsv
: > "$tsv"
for load in $LOADS; do
	iv=$(( 100000000000 / (cap * load) ))        # 1e9 / (cap * load/100)
	echo "== load $load%: mean interval $iv ns"
	pids=
	for h in $hosts; do
		run_one "$h" "$load" "$iv" "$OUT/${h}_${load}.log" & pids="$pids $!"
	done
	wait $pids
	# a node that halted during the point took the cluster's quorum with it
	# for every later point: say so and stop (ssrctl prepare / start, then rerun from here)
	# CONTINUE_ON_HALT=1 (2026-10-16, the cross-traffic experiment, docs/xtraffic.md): halts are the result being
	# measured and ssrd brings the node back by itself; the counts are in each SUMMARY (ev_halt / ev_join), go on
	if [ "${CONTINUE_ON_HALT:-0}" != 1 ] && grep -l '^HALTED' "$OUT"/*_"${load}".log > /dev/null 2>&1; then
		echo "   HALT during this point on: $(grep -l '^HALTED' "$OUT"/*_"${load}".log | sed 's|.*/||; s|_.*||' | tr '\n' ' ')"
		grep -h '^HALTED' "$OUT"/*_"${load}".log | sed 's/^/   /'
		echo "   stopping the sweep: prepare/start the cluster, then rerun with the remaining loads"
		exit 2
	fi
	for h in $hosts; do
		log=$OUT/${h}_${load}.log
		line=$(grep '^SUMMARY ' "$log")
		if [ -z "$line" ]; then echo "   $h: no SUMMARY line (see $log)"; continue; fi
		if [ ! -s "$tsv" ]; then
			{ printf 'load_pct\thost'; for kv in ${line#SUMMARY }; do printf '\t%s' "${kv%%=*}"; done; echo; } >> "$tsv"
		fi
		{ printf '%s\t%s' "$load" "$h"; for kv in ${line#SUMMARY }; do printf '\t%s' "${kv#*=}"; done; echo; } >> "$tsv"
		echo "   $h: $(grep -E '^commit latency' "$log" | sed 's/commit latency *//')  rejected $(sed -n 's/^rejected (ring full, open loop) //p' "$log")  lost $(sed -n 's/.*lapping the poller \([0-9]*\),.*/\1/p' "$log")"
	done
	sleep 2
done
echo "done: $OUT"
