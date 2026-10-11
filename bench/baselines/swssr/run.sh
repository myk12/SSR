#!/bin/bash
# run.sh EXPERIMENT/TAG ROUND_NS [SECONDS] [LOAD% ...]
#
# SW-SSR on the three hosts, one load point after another at one round
# length, into $SSR_RESULTS (default ~/ssr-results)/EXPERIMENT/<stamp>_TAG/ like bench/scripts/sweep.sh:
# <host>_<load>.log (sw-ssr's whole output), sweep.tsv (the SUMMARY lines, the
# columns runs.py reads) and meta.txt. A request is one 1984-B fragment, as for
# SSR (meta.txt: page 2048).
#
# Timing knobs (ns, environment): PROP (fragment hop as RX sees it, incl. its
# polling), CTRL_PROP (the same for a control frame), GUARD (clock offset plus
# the CLOCK_MONOTONIC_RAW -> PHC mapping error), TX_START (also the settle time:
# TX reads the counts once RX has opened the round), FRAGS (cap a round), RING_LOG2 (the
# proposal ring, 2^RING_LOG2 entries: at least two rounds' fragments, or it caps the load).
#
# Every point starts all nodes at one PHC instant (node 0's PHC + 3 s; the
# ConnectX PHCs are PTP-synced by ptp.sh's ptp4l, which must be running), stops them at the same
# round, and lands its logs before the next point starts. A halted node stops the
# point: its log says when and why (HALTED, the tx/rx lines).
#
# Prerequisites per host: the ConnectX port cabled to the Tofino and in the
# switch's `rdma` domain (testbed/manifest.yaml), link up and MTU >= 2034
# (ncs-fabric host_setup --steps rdma), and ptp.sh start. No FPGA card or ssrd
# is involved.
set -u
NAME=${1:?usage: run.sh EXPERIMENT/TAG ROUND_NS [SECONDS] [LOAD% ...]}; T=${2:?}; shift 2
SECS=${1:-10}; [ $# -gt 0 ] && shift
LOADS=${*:-"10 50 90"}
PROP=${PROP:-6000} CTRL_PROP=${CTRL_PROP:-5000} GUARD=${GUARD:-200} TX_START=${TX_START:-500} FRAGS=${FRAGS:-64} RING_LOG2=${RING_LOG2:-8}
HERE=$(cd "$(dirname "$0")" && pwd)
BIN=$HERE/../../bin/sw-ssr
ME=$(hostname)
EXP=${NAME%%/*} TAG=${NAME#*/}
OUT=${SSR_RESULTS:-$HOME/ssr-results}/$EXP/$(date +%Y%m%d_%H%M%S)_$TAG

# node -> host, RDMA device (its port's PHC is the clock, kept in step by
# ptp.sh), its port's MAC, cores (tx,rx,prod,cons on the ConnectX's NUMA node).
# Since 2026-10-09 (ssr-topo.yaml): rdma2 / rdma1 / rdma4, the cards' second
# port (np1) on Tofino 18/0, 17/0, 20/0.
NODES=(
  "inet-p4lab-14     mlx5_1 e8:eb:d3:ed:c5:3f 30,32,34,36"
  "inet-p4lab-13     mlx5_1 e8:eb:d3:e8:b6:c5 30,32,34,36"
  "inet-p4lab-gpu-02 mlx5_1 e8:eb:d3:e8:b6:a5 12,13,14,15"
)
MACS=$(for n in "${NODES[@]}"; do read -r h d m c <<< "$n"; echo -n "$m,"; done); MACS=${MACS%,}
case $MACS in *MAC_OF*) echo "fill in the MAC of every node in run.sh"; exit 1;; esac

on() { if [ "$1" = "$ME" ]; then bash -c "$2"; else ssh -o BatchMode=yes "$1" "$2"; fi; }
# root cannot read the NFS tree (root squash): run a copy from /var/tmp
STAGE='W=/var/tmp/$USER/swssr; mkdir -p $W && cp '$BIN' $W/sw-ssr'
PHC='echo /dev/$(ls /sys/class/infiniband/IBDEV/device/ptp)'

mkdir -p "$OUT"
{
	echo "started  $(date -Is)"
	echo "by       $(id -un)@$(hostname)"
	echo "command  $(basename "$0") $NAME $T $SECS $LOADS"
	echo "system   SW-SSR (bench/baselines/swssr): SSR's protocol with the dataplane in software, ConnectX raw-packet QPs"
	echo "timing   round $T prop $PROP ctrl_prop $CTRL_PROP guard $GUARD tx_start $TX_START frags $FRAGS ring_log2 $RING_LOG2"
	echo "mode     swssr"
	echo "page     2048"
	echo "tree     $(git -C "$HERE" rev-parse --short HEAD)$(git -C "$HERE" diff --quiet -- . || echo ' + uncommitted changes')"
	for n in "${NODES[@]}"; do read -r h d m c <<< "$n"; echo "host     $h: $(on "$h" 'cat /proc/loadavg')"; done
} > "$OUT/meta.txt"
echo "run: $OUT"

for n in "${NODES[@]}"; do
	read -r h d m c <<< "$n"
	on "$h" "$STAGE" || exit 1
	ifc=$(on "$h" "ls /sys/class/infiniband/$d/device/net/")
	mtu=$(on "$h" "cat /sys/class/net/$ifc/mtu"); st=$(on "$h" "cat /sys/class/infiniband/$d/ports/1/state")
	case $st in *ACTIVE*) ;; *) echo "$h: $d port is $st"; exit 1;; esac
	[ "$mtu" -ge 2034 ] || { echo "$h: $ifc MTU $mtu < 2034 (2048-B frames)"; exit 1; }
done

h0=$(echo "${NODES[0]}" | awk '{print $1}'); d0=$(echo "${NODES[0]}" | awk '{print $2}')
tsv=$OUT/sweep.tsv
: > "$tsv"
run=$((RANDOM << 15 | RANDOM))
for load in $LOADS; do
	run=$((run + 1))
	phc0=$(on "$h0" "${PHC//IBDEV/$d0}")
	now=$(on "$h0" "sudo -n /var/tmp/\$USER/swssr/sw-ssr --phc $phc0 --print-phc | tail -1")
	start=$((now + 3000000000))
	echo "== load $load %: start $start"
	pids=
	for i in "${!NODES[@]}"; do
		read -r h d m c <<< "${NODES[$i]}"
		cmd="phc=\$(${PHC//IBDEV/$d}); sudo -n /var/tmp/\$USER/swssr/sw-ssr --node $i --macs $MACS --ibdev $d --phc \$phc"
		cmd="$cmd --start-ns $start --run-id $run --round-ns $T --prop-ns $PROP --ctrl-prop-ns $CTRL_PROP --guard-ns $GUARD"
		cmd="$cmd --tx-start-ns $TX_START --frags $FRAGS --ring-log2 $RING_LOG2 --seconds $SECS --load-pct $load --cores $c 2>&1"
		on "$h" "$cmd" > "$OUT/${h}_${load}.log" &
		pids="$pids $!"
	done
	wait $pids
	for n in "${NODES[@]}"; do
		read -r h d m c <<< "$n"
		echo "   $h: $(grep -h '^HALTED' "$OUT/${h}_${load}.log")$(grep -h '^SUMMARY' "$OUT/${h}_${load}.log" | tr ' ' '\n' | grep -E '^(committed_rps|lat_p50|lat_p99|lat_max|tx_late_max_us|rx_gap_max_us|hop_max_us)=' | paste -sd' ')"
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
