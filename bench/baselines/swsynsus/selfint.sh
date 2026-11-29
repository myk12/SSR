#!/bin/bash
# selfint.sh TAG [SECONDS] [LOAD% ...]: selfint (selfint.c) on two hosts, one
# load point after another, into $SYNSUS_RESULTS (default ~/synsus-results)/s1_selfint/<stamp>_TAG/.
#
# Both hosts run the same program against each other: probes both ways (the
# timing-critical threads) and bulk both ways at LOAD% of 100 Gb/s (the data
# path, payload copied in and out of 256 MiB application buffers). Every point
# starts both at one PHC instant (host A's PHC + 3 s; ptp.sh keeps the PHCs in
# step) and lands both logs before the next. <host>_<load>.log is selfint's
# whole output: the probes it RECEIVED, so A's log is the B -> A direction.
# After each point the slaves' ptp4l summary lines of that point (rms / max
# offset per second) go into ptp_<load>.txt: e2e and network cross the two
# PHCs, so a point is only as good as its PTP (host TX / RX do not cross).
# BULK=a: only host A sends bulk (B sends none, its receivers still copy A's frames). The probes
# B -> A then travel against the bulk: they share both hosts' loaded NIC and memory but no wire or
# switch queue with it, so what grows with LOAD% is the hosts' own (A's log = that direction).
# Plot: ../../scripts/s1_selfint_plot.py RUN_DIR.
set -u
TAG=${1:?usage: selfint.sh TAG [SECONDS] [LOAD% ...]}; shift
SECS=${1:-10}; [ $# -gt 0 ] && shift
LOADS=${*:-"10 20 30 40 50 60 70 80 90 100"}
PROBE_NS=${PROBE_NS:-20000}
BULK=${BULK:-both}
HERE=$(cd "$(dirname "$0")" && pwd)
ME=$(hostname)
OUT=${SYNSUS_RESULTS:-$HOME/synsus-results}/s1_selfint/$(date +%Y%m%d_%H%M%S)_$TAG

# host, RDMA device, its port's MAC, cores (ptx,prx, then btx,brx of each bulk
# lane; on the NIC's NUMA node, one physical core each, no SMT siblings).
# Four lanes: one carried only 46 / 37 Gb/s on S3, three 79 / 66 (selfint.c header).
# A=... in the environment replaces host A, e.g. S4 (same CPU and memory as S3,
# inbox mlx5 instead of MLNX_OFED, other firmware):
#   A="replica-s4 mlx5_1 e8:eb:d3:ed:c5:3f 30,32,34,36,38,40,42,44,46,2" ./selfint.sh dram_14 30 ...
A=${A:-"replica-s3     mlx5_1 e8:eb:d3:e8:b6:c5 30,32,34,36,38,40,42,44,46,2"}
B=${B:-"replica-s6 mlx5_1 e8:eb:d3:e8:b6:a5 12,13,4,5,6,7,8,9,10,11"}

on() { if [ "$1" = "$ME" ]; then bash -c "$2"; else ssh -o BatchMode=yes "$1" "$2"; fi; }
STAGE='W=/var/tmp/$USER/swsynsus; mkdir -p $W && cp '$HERE'/../../bin/selfint $W/selfint'
PHC='/dev/$(ls /sys/class/infiniband/IBDEV/device/ptp)'

mkdir -p "$OUT"
{
	echo "started  $(date -Is)"
	echo "command  $(basename "$0") $TAG $SECS $LOADS"
	echo "what     selfint (bench/baselines/swsynsus/selfint.c): probes every $PROBE_NS ns both ways, bulk 2048-B frames at LOAD% of 100 Gb/s, BULK=$BULK (both: both ways; a: A -> B only)"
	echo "A        $A"
	echo "B        $B"
	echo "tree     $(git -C "$HERE" rev-parse --short HEAD)$(git -C "$HERE" diff --quiet -- . || echo ' + uncommitted changes')"
	for n in "$A" "$B"; do read -r h d m c <<< "$n"; echo "host     $h: $(on "$h" 'cat /proc/loadavg')"; done
} > "$OUT/meta.txt"
echo "run: $OUT"
read -r ha da ma ca <<< "$A"
read -r hb db mb cb <<< "$B"
on "$ha" "$STAGE" && on "$hb" "$STAGE" || exit 1

for load in $LOADS; do
	now=$(on "$ha" "sudo -n /var/tmp/\$USER/swsynsus/selfint --phc ${PHC//IBDEV/$da} --print-phc | tail -1")
	start=$((now + 3000000000))
	common="--start-ns $start --seconds $SECS --probe-ns $PROBE_NS ${EXTRA:-}"
	lb=$load; [ "$BULK" = a ] && lb=0
	on "$ha" "sudo -n /var/tmp/\$USER/swsynsus/selfint --phc ${PHC//IBDEV/$da} --ibdev $da --mac $ma --peer-mac $mb --cores $ca --load-pct $load $common 2>&1" > "$OUT/${ha}_${load}.log" &
	pa=$!
	on "$hb" "sudo -n /var/tmp/\$USER/swsynsus/selfint --phc ${PHC//IBDEV/$db} --ibdev $db --mac $mb --peer-mac $ma --cores $cb --load-pct $lb $common 2>&1" > "$OUT/${hb}_${load}.log" &
	pb=$!
	wait $pa $pb
	for h in "$ha" "$hb"; do
		echo "   load $load % $h: $(grep -h '^SUMMARY' "$OUT/${h}_${load}.log" | cut -d' ' -f2-)"
		# ptp4l -m stamps its lines with CLOCK_MONOTONIC seconds: keep the point's
		on "$h" "L=/var/tmp/\$USER/swsynsus/ptp4l.log; [ -r \$L ] && awk -v now=\$(cut -d' ' -f1 /proc/uptime) -v w=$((SECS + 4)) \
			'/ rms / { t = substr(\$1, 7) + 0; if (now - t <= w) print }' \$L" | sed "s/^/$h /" >> "$OUT/ptp_${load}.txt"
	done
	awk '{ for (i = 1; i <= NF; i++) if ($i == "max" && $(i+1) > m) m = $(i+1) } END { printf "   load '"$load"' %% ptp: worst |offset| %d ns\n", m }' "$OUT/ptp_${load}.txt"
done
echo "done: $OUT"
