#!/bin/bash
# kv_sweep.sh EXPERIMENT/TAG [SECONDS] [LOAD% ...] - the replicated key-value store (docs/kvstore.md, bench/synsus_kv.c)
# on every node of the Synsus cluster at once, a load ladder, YCSB clients on every replica.
#
# LOAD % is of KV_CAP commands/s per node (default: the configuration's capacity, frags_per_round x 15 commands x
# rounds/s); each node offers that rate open loop, Poisson. The cluster must be up (synsustb up) on SYNSUS_CFG.
#   KV_PARTS (8)        partitions = apply threads
#   KV_KEYS (10000000)  keys, preloaded on every replica
#   KV_ZIPF (0.99)      0 = uniform
#   KV_READ (50)        GETs among the commands: YCSB-A 50, B 95, C 100
#   KV_CPUS "host=C .." producer C, consumer C+2, apply threads C+4, C+6, ... (default 17 everywhere: 17..35 on
#                       the NIC's node of the Xeons, below the cores Synsus's benches use)
#   DIGEST=1            every node's state digests (<host>_<load>.digest); kv_digest_cmp.py RUN compares them
#   KV_START_S (8)      every node's clients start, and its store applies the log, from one round: node 0's round
#                       now + this many seconds (loading 10 M keys and the ssh starts must fit; start_late=1 if not)
# Output: $SYNSUS_RESULTS/EXPERIMENT/<stamp>_TAG/ with <host>_<load>.log / .hist, sweep.tsv (one row a node and
# point, the SUMMARY's fields), meta.txt.
set -u
ARGS="$*"
NAME=${1:?usage: kv_sweep.sh EXPERIMENT/TAG [SECONDS] [LOAD% ...]}; shift
SECONDS_PER_POINT=${1:-20}; [ $# -gt 0 ] && shift
LOADS=${*:-"10 30 50 70 90 95 110"}
HERE=$(cd "$(dirname "$0")" && pwd)
BENCH=$(cd "$HERE/../bin" && pwd)/synsus-kv
CFG=${SYNSUS_CFG:-$(cd "$HERE/../cfg" && pwd)/synsus.cfg}
DEV=${SYNSUS_DEV:-/dev/synsus0}
ME=$(hostname)
KV_PARTS=${KV_PARTS:-8} KV_KEYS=${KV_KEYS:-10000000} KV_ZIPF=${KV_ZIPF:-0.99} KV_READ=${KV_READ:-50}
KV_CPUS=${KV_CPUS-"replica-s2=17 replica-s1=17 replica-s3=17 replica-s4=17"}

round_ns=$(sed -n 's/^round_ns *= *\([0-9]*\).*/\1/p' "$CFG")
frags=$(sed -n 's/^frags_per_round *= *\([0-9]*\).*/\1/p' "$CFG")
hosts=$(sed -n 's/^host *= *\([^ #]*\).*/\1/p' "$CFG")
cap=${KV_CAP:-$(( frags * 15 * 1000000000 / round_ns ))}
. "$HERE/run_dir.sh"
{
	echo "app      kv: $KV_PARTS partitions, $KV_KEYS keys, zipf $KV_ZIPF, $KV_READ % reads; synsus-kv $(md5sum "$BENCH" | cut -c1-12)"
	echo "cap      $cap commands/s per node = load 100${KV_CAP:+ (KV_CAP)}"
	echo "cpus     $KV_CPUS (producer C, consumer C+2, apply C+4 ..)"
} >> "$OUT/meta.txt"
echo "nodes: $(echo $hosts); $cap commands/s per node at 100 %; $SECONDS_PER_POINT s a point; loads: $LOADS"

run_one() {   # host load rate log start_round
	local host=$1 load=$2 rate=$3 log=$4 r0=$5 hc
	local hf=/tmp/kv_hist_${USER}_$load.txt df=/tmp/kv_digest_${USER}_$load.txt
	local cmd="sudo -n $BENCH --dev $DEV --rate $rate --seconds $SECONDS_PER_POINT --parts $KV_PARTS --keys $KV_KEYS --zipf $KV_ZIPF --read-pct $KV_READ --hist $hf --start-round $r0 ${KV_ARGS:-}"
	[ "${DIGEST:-0}" = 1 ] && cmd="$cmd --digest $df"
	for hc in $KV_CPUS; do [ "${hc%%=*}" = "$host" ] && cmd="$cmd --cpu ${hc#*=}"; done
	if [ "$host" = "$ME" ]; then
		$cmd > "$log" 2>&1; cat "$hf" > "${log%.log}.hist"; [ "${DIGEST:-0}" = 1 ] && cat "$df" > "${log%.log}.digest"
	else
		ssh -o BatchMode=yes "$host" "$cmd" > "$log" 2>&1; ssh -o BatchMode=yes "$host" "cat $hf" > "${log%.log}.hist"
		[ "${DIGEST:-0}" = 1 ] && ssh -o BatchMode=yes "$host" "cat $df" > "${log%.log}.digest"
	fi
	true
}

tsv=$OUT/sweep.tsv
: > "$tsv"
for load in $LOADS; do
	rate=$(( cap * load / 100 ))
	h0=${hosts%%[[:space:]]*}
	now=$(if [ "$h0" = "$ME" ]; then sudo -n "$BENCH" --dev "$DEV" --print-round; else ssh -o BatchMode=yes "$h0" "sudo -n $BENCH --dev $DEV --print-round"; fi)
	r0=$(( now + ${KV_START_S:-8} * 1000000000 / round_ns ))
	echo "== load $load%: $rate commands/s per node, from round $r0"
	pids=
	for h in $hosts; do
		run_one "$h" "$load" "$rate" "$OUT/${h}_${load}.log" "$r0" & pids="$pids $!"
	done
	wait $pids
	for h in $hosts; do
		line=$(grep '^SUMMARY ' "$OUT/${h}_${load}.log")
		if [ -z "$line" ]; then echo "   $h: no SUMMARY line (see $OUT/${h}_${load}.log)"; continue; fi
		if [ ! -s "$tsv" ]; then
			{ printf 'load_pct\thost'; for kv in ${line#SUMMARY }; do printf '\t%s' "${kv%%=*}"; done; echo; } >> "$tsv"
		fi
		{ printf '%s\t%s' "$load" "$h"; for kv in ${line#SUMMARY }; do printf '\t%s' "${kv#*=}"; done; echo; } >> "$tsv"
		get() { echo "$line" | tr ' ' '\n' | sed -n "s/^$1=//p"; }
		echo "   $h: own $(get own_per_s)/s, log $(get log_per_s)/s, rejected $(get rejected) of $(get offered), fill $(get fill)," \
		     "mean $(get lat_mean_us) p99 $(get lat_p99_us) p9999 $(get lat_p9999_us) max $(get lat_max_us) us," \
		     "lost $(get state_lost) (halts $(get halts), lapped $(get apply_lapped), late start $(get start_late))"
	done
	# a halt (no catch-up yet, docs/kvstore.md 9) or an apply thread lapped by the payload ring (the store's
	# saturation) loses that point's store; every point loads its stores afresh, so the next one is unaffected
	grep -q 'state_lost=1' "$OUT"/*_"${load}".log && echo "   a store was lost at this point: its numbers are not used"
	sleep 2
done
echo "done: $OUT"
