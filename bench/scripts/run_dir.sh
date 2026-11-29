# run_dir.sh - sourced by sweep.sh and collect.sh: check the run's name,
# make its directory and record what is being run (runs.py reads it).
#
# NAME is EXPERIMENT/TAG: the experiment's one directory under $SYNSUS_RESULTS
# (default ~/synsus-results, outside the repository; runs.py reads the same)
# (e1_comparison, e2_round_length, e3_breakdown, e4_host_path) and what this run
# is within it (synsus, r4000_sweep, r4000_parts, zc, copy_cdf, ...). Every run is
# its own directory, results/EXPERIMENT/<YYYYmmdd_HHMMSS>_TAG; the plot scripts
# take the newest run of each tag they need and write their figures and tables
# into results/EXPERIMENT/ itself, never into a run.
#
# In: NAME, CFG, hosts, BENCH. Out: OUT.
EXP=${NAME%%/*}; TAG=${NAME#*/}
if [ "$EXP" = "$NAME" ] || [ -z "$TAG" ] || ! [[ $EXP =~ ^e[0-9]+_[a-z0-9_]+$ ]] || ! [[ $TAG =~ ^[a-z0-9_]+$ ]]; then
	echo "run name '$NAME': EXPERIMENT/TAG, e.g. e1_comparison/synsus or e2_round_length/r4000_sweep"; exit 1
fi
OUT=${SYNSUS_RESULTS:-$HOME/synsus-results}/$EXP/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
cp "$CFG" "$OUT/synsus.cfg"
{
	echo "started  $(date -Is)"
	echo "by       $(id -un)@$(hostname)"
	echo "command  $(basename "$0") $ARGS"
	echo "nodes    $(echo $hosts)"
	echo "round    $(sed -n 's/^\(round_ns\|frags_per_round\|prop_ns\|ctrl_prop_ns\|guard_ns\) *= *\([0-9]*\).*/\1=\2/p' "$CFG" | tr '\n' ' ')"
	echo "tree     $(git -C "$HERE" rev-parse --short HEAD 2>/dev/null)$(git -C "$HERE" diff --quiet HEAD -- . ../../control ../../kernel ../../fpga/rtl 2>/dev/null || echo ' + uncommitted changes')"
	echo "bench    $(md5sum "$BENCH" | cut -c1-12)"
	echo "mode     ${SYNSUS_MODE:-zc}"
	[ -n "${SYNSUS_CPUS:-}" ] && echo "cpus     $SYNSUS_CPUS (synsus-bench --cpu: consumer, producer = +2)"
	[ -n "${SYNSUS_CAP:-}" ] && echo "cap      $SYNSUS_CAP req/s per node = load 100"
	echo "page     $(sed -n 's/^#define SYNSUS_PROPOSAL_ENTRY_BYTES *\([0-9]*\).*/\1/p' "$HERE/../../kernel/synsus_regs.h")"
	# what else the shared hosts were doing: the tails are only as clean as this
	for h in $hosts; do
		if [ "$h" = "$(hostname)" ]; then l=$(cat /proc/loadavg; ps -eo pcpu,user,comm --sort=-pcpu | sed -n '2,4p' | tr -s ' ' | tr '\n' ';')
		else l=$(ssh -o BatchMode=yes "$h" 'cat /proc/loadavg; ps -eo pcpu,user,comm --sort=-pcpu | sed -n "2,4p" | tr -s " " | tr "\n" ";"' 2>/dev/null); fi
		echo "host     $h load $(echo $l | tr '\n' ' ')"
	done
} > "$OUT/meta.txt"
echo "run: $OUT"
