#!/bin/bash
# run.sh EXPERIMENT/TAG ROUND_NS [SECONDS] [LOAD% ...]
#
# SW-Synsus on the three hosts, one load point after another at one round
# length, into $SYNSUS_RESULTS (default ~/synsus-results)/EXPERIMENT/<stamp>_TAG/ like bench/scripts/sweep.sh:
# <host>_<load>.log (sw-synsus's whole output), sweep.tsv (the SUMMARY lines, the
# columns runs.py reads), <host>_<load>.hist (the own-commit histogram, as
# sweep.sh's) and meta.txt. A request is one 960-B fragment, as for Synsus since
# rev106 (meta.txt: page 1024).
#
# Timing knobs (ns, environment): PROP (fragment hop as RX sees it, incl. its
# polling), CTRL_PROP (the same for a control frame), GUARD (clock offset plus
# the CLOCK_MONOTONIC_RAW -> PHC mapping error), TX_START (also the settle time:
# TX reads the counts once RX has opened the round), FRAGS (cap a round), RING_LOG2 (the
# proposal ring, 2^RING_LOG2 entries: at least two rounds' fragments, or it caps the load).
#
# Every point starts all nodes at one PHC instant (node 0's PHC + 3 s; the
# ConnectX PHCs are PTP-synced by ptp.sh's ptp4l, which must be running), stops them at the same
# round, and lands its logs before the next point starts.
#
# Recovery (2026-11-28, README "Recovery"): every point also runs the coordinator
# (sw-synsus --coordinator, here, as the user; coord.log per point). A halted node no
# longer ends the point: it fails stop and the coordinator brings it back (a live
# rejoin while a quorum runs, a restart with the recovery rule when none does). Each
# node's log has EVENT lines (halt / switch / back) and SUMMARY's halts, rejoins,
# outage_ms, down_at_end; meta.txt gets one "recovery" line per node and point.
# RECOVERY=0 runs without it (the old behaviour: a halt is final for that node).
# A point is run again (RETRIES) only if the coordinator gave up (FAILED: the rule
# found two candidates), never because a node halted.
#
# Prerequisites per host: the ConnectX port cabled to the Tofino and in the
# switch's `rdma` domain (testbed/manifest.yaml), link up and MTU >= 1010
# (testbed-fabric host_setup --steps rdma), and ptp.sh start. No FPGA card or synsusd
# is involved.
set -u
NAME=${1:?usage: run.sh EXPERIMENT/TAG ROUND_NS [SECONDS] [LOAD% ...]}; T=${2:?}; shift 2
SECS=${1:-10}; [ $# -gt 0 ] && shift
LOADS=${*:-"10 50 90"}
PROP=${PROP:-6000} CTRL_PROP=${CTRL_PROP:-5000} GUARD=${GUARD:-200} TX_START=${TX_START:-500} FRAGS=${FRAGS:-64} RING_LOG2=${RING_LOG2:-8}
RECOVERY=${RECOVERY:-1} COORD_PORT=${COORD_PORT:-47300} MARGIN_US=${MARGIN_US:-500}
COORD_CPUS=${COORD_CPUS:-1,3,5,7}     # the coordinator's cores here, off every node's pinned ones
HERE=$(cd "$(dirname "$0")" && pwd)
BIN=$HERE/../../bin/sw-synsus
ME=$(hostname)
EXP=${NAME%%/*} TAG=${NAME#*/}
OUT=${SYNSUS_RESULTS:-$HOME/synsus-results}/$EXP/$(date +%Y%m%d_%H%M%S)_$TAG

# node -> host, RDMA device (its port's PHC is the clock, kept in step by
# ptp.sh), its port's MAC, cores (tx,rx,prod,cons on the ConnectX's NUMA node).
# Since 2026-10-09 (synsus-topo.yaml): rdma2 / rdma1 / rdma4, the cards' second
# port (np1) on Tofino 19/0, 20/0, 17/0.
ALL_NODES=(
  "replica-s4     mlx5_1 e8:eb:d3:ed:c5:3f 30,32,34,36"
  "replica-s3     mlx5_1 e8:eb:d3:e8:b6:c5 30,32,34,36"
  "replica-s6 mlx5_1 e8:eb:d3:e8:b6:a5 12,13,14,15"
  "replica-s5 rocep66s0f1 e8:eb:d3:ed:c5:ef 13,15,11,14"   # tx, rx on the cores gapprobe found clean (12: IRQs)
)
# N (default 3): the first N of them; N = 4 adds S5 (rdma3, 2026-10-14, the scalability runs)
# SEL (e.g. "0 1 3"): these entries instead, in this order (2026-10-14: the round-length probe on
# S4 / S3 / S5, without S6's millisecond stalls)
if [ -n "${SEL:-}" ]; then NODES=(); for i in $SEL; do NODES+=("${ALL_NODES[$i]}"); done
else NODES=("${ALL_NODES[@]:0:${N:-3}}"); fi
MACS=$(for n in "${NODES[@]}"; do read -r h d m c <<< "$n"; echo -n "$m,"; done); MACS=${MACS%,}
case $MACS in *MAC_OF*) echo "fill in the MAC of every node in run.sh"; exit 1;; esac

on() { if [ "$1" = "$ME" ]; then bash -c "$2"; else ssh -o BatchMode=yes "$1" "$2"; fi; }
# root cannot read the NFS tree (root squash): run a copy from /var/tmp
STAGE='W=/var/tmp/$USER/swsynsus; mkdir -p $W && cp '$BIN' $W/sw-synsus'
PHC='echo /dev/$(ls /sys/class/infiniband/IBDEV/device/ptp)'

mkdir -p "$OUT"
{
	echo "started  $(date -Is)"
	echo "by       $(id -un)@$(hostname)"
	echo "command  $(basename "$0") $NAME $T $SECS $LOADS"
	echo "system   SW-Synsus (bench/baselines/swsynsus): Synsus's protocol with the dataplane in software, ConnectX raw-packet QPs"
	echo "timing   round $T prop $PROP ctrl_prop $CTRL_PROP guard $GUARD tx_start $TX_START frags $FRAGS ring_log2 $RING_LOG2"
	echo "recovery $([ "$RECOVERY" = 1 ] && echo "on: coordinator on $ME:$COORD_PORT, margin $MARGIN_US us" || echo off)"
	echo "mode     swsynsus"
	echo "page     1024"
	echo "tree     $(git -C "$HERE" rev-parse --short HEAD)$(git -C "$HERE" diff --quiet -- . || echo ' + uncommitted changes')"
	for n in "${NODES[@]}"; do read -r h d m c <<< "$n"; echo "host     $h: $(on "$h" 'cat /proc/loadavg')"; done
	for n in "${NODES[@]}"; do read -r h d m c <<< "$n"; echo "cores    $h: $c (tx,rx,prod,cons)"; done
} > "$OUT/meta.txt"
echo "run: $OUT"

for n in "${NODES[@]}"; do
	read -r h d m c <<< "$n"
	on "$h" "$STAGE" || exit 1
	ifc=$(on "$h" "ls /sys/class/infiniband/$d/device/net/")
	mtu=$(on "$h" "cat /sys/class/net/$ifc/mtu"); st=$(on "$h" "cat /sys/class/infiniband/$d/ports/1/state")
	case $st in *ACTIVE*) ;; *) echo "$h: $d port is $st"; exit 1;; esac
	[ "$mtu" -ge 1010 ] || { echo "$h: $ifc MTU $mtu < 1010 (1024-B frames)"; exit 1; }
done

h0=$(echo "${NODES[0]}" | awk '{print $1}'); d0=$(echo "${NODES[0]}" | awk '{print $2}')
COORD_ADDR=$(getent ahostsv4 "$ME" | awk 'NR == 1 {print $1}'):$COORD_PORT
tsv=$OUT/sweep.tsv
: > "$tsv"
run=$((RANDOM << 15 | RANDOM))
for load in $LOADS; do
	# RETRIES (default 0, 2026-10-14): a point is run again, up to RETRIES times, when the coordinator stayed down (or, with
	# RECOVERY=0, when a node halted); the earlier attempt's logs stay as HOST_LOAD_tryK.log and meta.txt notes it
	for try in $(seq 0 ${RETRIES:-0}); do
		run=$((run + 65536))      # the coordinator counts up from it within the point
		phc0=$(on "$h0" "${PHC//IBDEV/$d0}")
		now=$(on "$h0" "sudo -n /var/tmp/\$USER/swsynsus/sw-synsus --phc $phc0 --print-phc | tail -1")
		start=$((now + 3000000000))
		echo "== load $load %: start $start"
		# MOPS=1 (2026-10-14, the equal-throughput runs): a LOAD is the log's throughput in Mops/s of 64-B
		# commands, the nodes together (15 a request); each node offers its 1/N share
		if [ -n "${MOPS:-}" ]; then LOADARG="--interval-ns $(python3 -c "print(1e9 / ($load * 1e6 / 15 / ${#NODES[@]}))")"
		else LOADARG="--load-pct $load"; fi
		pids=
		TIMING="--round-ns $T --prop-ns $PROP --ctrl-prop-ns $CTRL_PROP --guard-ns $GUARD --tx-start-ns $TX_START --frags $FRAGS"
		COORDARG=
		if [ "$RECOVERY" = 1 ]; then
			taskset -c "$COORD_CPUS" "$BIN" --coordinator ${#NODES[@]} --start-ns $start --run-id $run $TIMING \
				--seconds $SECS --coord-port $COORD_PORT --margin-us $MARGIN_US > "$OUT/coord_${load}.log" 2>&1 &
			cpid=$!
			COORDARG="--coord $COORD_ADDR"
		fi
		for i in "${!NODES[@]}"; do
			read -r h d m c <<< "${NODES[$i]}"
			cmd="phc=\$(${PHC//IBDEV/$d}); sudo -n /var/tmp/\$USER/swsynsus/sw-synsus --node $i --macs $MACS --ibdev $d --phc \$phc"
			cmd="$cmd --start-ns $start --run-id $run $TIMING"
			cmd="$cmd --ring-log2 $RING_LOG2 --seconds $SECS $LOADARG --cores $c $COORDARG 2>&1"
			on "$h" "$cmd" > "$OUT/${h}_${load}.log" &
			pids="$pids $!"
		done
		# CRASH="NODE SECS" (2026-10-14, the failure comparison): kill NODE's sw-synsus SECS s into the run
		# (SIGKILL: nothing more leaves it, a fail-stop crash); the survivors shrink their sound set
		if [ -n "${CRASH:-}" ]; then
			read -r cn cs <<< "$CRASH"; ch=$(echo "${NODES[$cn]}" | awk '{print $1}')
			sleep $((3 + cs)); on "$ch" "date +%s.%N; sudo -n pkill -KILL -x sw-synsus" > "$OUT/crash_${load}.txt"
		fi
		wait $pids
		[ "$RECOVERY" = 1 ] && wait $cpid
		for n in "${NODES[@]}"; do
			read -r h d m c <<< "$n"
			grep -h '^HIST ' "$OUT/${h}_${load}.log" | cut -c6- > "$OUT/${h}_${load}.hist"
			sed -i '/^HIST /d' "$OUT/${h}_${load}.log"
			echo "   $h: $(grep -h '^SUMMARY' "$OUT/${h}_${load}.log" | tr ' ' '\n' | grep -E '^(committed_rps|lat_p50|lat_p99|lat_max|halts|rejoins|outage_ms|down_at_end|tx_late_max_us|rx_gap_max_us|hop_max_us)=' | paste -sd' ')"
			echo "recovery load $load try $try $h: $(grep -h '^SUMMARY' "$OUT/${h}_${load}.log" | tr ' ' '\n' | grep -E '^(halts|rejoins|outage_ms|down_at_end|switches|own_decided|own_uncommitted)=' | paste -sd' ')" >> "$OUT/meta.txt"
		done
		[ "$RECOVERY" = 1 ] && echo "   coordinator: $(grep -h '^COORD' "$OUT/coord_${load}.log")" && echo "coord    load $load try $try: $(grep -h '^COORD' "$OUT/coord_${load}.log")" >> "$OUT/meta.txt"
		if [ "$RECOVERY" = 1 ]; then grep -q '^FAILED' "$OUT/coord_${load}.log" || break
		else grep -lq '^HALTED' $(for n in "${NODES[@]}"; do echo "$OUT/$(echo $n | awk '{print $1}')_${load}.log"; done) || break; fi
		[ $try -lt ${RETRIES:-0} ] || break
		echo "note     load $load: attempt $try $([ "$RECOVERY" = 1 ] && echo "the coordinator stayed down (FAILED)" || echo "a node halted"), run again" >> "$OUT/meta.txt"
		[ "$RECOVERY" = 1 ] && mv "$OUT/coord_${load}.log" "$OUT/coord_${load}_try$try.log"
		for n in "${NODES[@]}"; do h=$(echo $n | awk '{print $1}'); mv "$OUT/${h}_${load}.log" "$OUT/${h}_${load}_try$try.log"; mv "$OUT/${h}_${load}.hist" "$OUT/${h}_${load}_try$try.hist"; done
	done
	python3 - "$OUT" "$load" $(for n in "${NODES[@]}"; do echo "$n" | awk '{print $1}'; done) <<'EOF'
import sys, os
out, load, hosts = sys.argv[1], sys.argv[2], sys.argv[3:]
tsv = os.path.join(out, "sweep.tsv")
first = os.path.getsize(tsv) == 0
with open(tsv, "a") as f:
    for h in hosts:
        line = [l for l in open(os.path.join(out, "%s_%s.log" % (h, load))) if l.startswith("SUMMARY ")]
        if not line:
            continue
        r = dict(kv.split("=", 1) for kv in line[0].split()[1:])
        if first:
            f.write("load_pct\thost\t" + "\t".join(r.keys()) + "\n"); first = False
        f.write(load + "\t" + h + "\t" + "\t".join(r.values()) + "\n")
EOF
done
echo "done: $OUT"
