#!/bin/bash
# selfint_ssr.sh - Section 2's latency breakdown under self-interference (2026-10-30, the author: S1's bulk data
# path, but on the SSR card itself). Bulk TCP runs over every node's control port (p2, which the two-port rule
# gives to everything but the protocol) in a ring -12 -> -13 -> -11 -> -12, so every host sends GBPS and receives
# GBPS, the kernel copying every payload in and out of iperf3's buffers, through the same card, PCIe link and DMA
# engine as SSR. Meanwhile collect.sh records SSR's per-request stamps (probe on, 4000 Poisson req/s a node): the
# host parts (application, doorbell, record polling) against the NIC's and the switch's (motiv_breakdown.py).
#
#   selfint_ssr.sh EXPERIMENT/TAG SECONDS GBPS [GBPS ...]
#
# One run directory per GBPS (TAG_g<GBPS>); 0 = no bulk. iperf3 3.9 is single-threaded, so PROCS processes of one
# stream each (16 reached ~50 Gb/s one way at MTU 1500: Corundum's kernel path has no TSO / LRO), each limited to
# GBPS / PROCS, pinned to the NIC's NUMA node off the bench's cores (BULK_CPUS) and ssrd's (node 0). The achieved
# rates (iperf3 --json, receiver side) go to <run>/bulk_<host>.json and a line of meta.txt.
set -u
NAME=${1:?usage: selfint_ssr.sh EXPERIMENT/TAG SECONDS GBPS [GBPS ...]}; SECS=${2:?}; shift 2
HERE=$(cd "$(dirname "$0")" && pwd)
PROCS=${PROCS:-8}
IV=${IV:-250000}                  # SSR's probe load: one request every 250 us a node (E3's)
RING=(inet-p4lab-12 inet-p4lab-13 inet-p4lab-11)
declare -A NS=([inet-p4lab-12]=fpga2_p2 [inet-p4lab-13]=fpga3_p2 [inet-p4lab-11]=fpga1_p2)
declare -A IP=([inet-p4lab-12]=177.0.2.2 [inet-p4lab-13]=177.0.3.2 [inet-p4lab-11]=177.0.1.2)
# node 1 (the NIC's) without the bench's cores (collect.sh's SSR_CPUS: consumer C, producer C+2, workers C+4, C+6)
declare -A BULK_CPUS=([inet-p4lab-12]=1-29:2,39-47:2 [inet-p4lab-13]=1-37:2,47 [inet-p4lab-11]=1-29:2,39-47:2)
PORT0=5300
on() { ssh -o BatchMode=yes "$1" "$2"; }
for G in "$@"; do
	tag=${NAME}_g$G
	if [ "$G" != 0 ]; then
		rate=$(python3 -c "print('%.3fG' % ($G / $PROCS))")
		for i in 0 1 2; do
			h=${RING[$i]} dst=${RING[$(( (i + 1) % 3 ))]}
			on "$dst" "for k in \$(seq 0 $((PROCS - 1))); do sudo -n ip netns exec ${NS[$dst]} taskset -c ${BULK_CPUS[$dst]} \
				timeout $((SECS + 40)) iperf3 -s -1 -p \$(($PORT0 + k)) < /dev/null > /dev/null 2>&1 & done"
		done
		sleep 1
		for i in 0 1 2; do
			h=${RING[$i]} dst=${RING[$(( (i + 1) % 3 ))]}
			on "$h" "rm -f /tmp/selfint_bulk_*.json; for k in \$(seq 0 $((PROCS - 1))); do sudo -n ip netns exec ${NS[$h]} taskset -c ${BULK_CPUS[$h]} \
				timeout $((SECS + 40)) iperf3 -c ${IP[$dst]} -p \$(($PORT0 + k)) -t $((SECS + 12)) -b $rate -J < /dev/null > /tmp/selfint_bulk_\$k.json 2>&1 & done"
		done
		sleep 4                   # the bulk at its rate before SSR's stamps start
	fi
	"$HERE/collect.sh" "$tag" "$SECS" "$IV"
	run=$(ls -d "${SSR_RESULTS:-$HOME/ssr-results}/${tag%%/*}"/*_"${tag#*/}" | tail -1)
	if [ "$G" != 0 ]; then
		for h in "${RING[@]}"; do         # the clients end by -t; wait for them, then fetch the receivers' rates
			on "$h" "while pgrep -x iperf3 > /dev/null; do sleep 1; done; cat /tmp/selfint_bulk_*.json | python3 -c '
import sys, json
dec = json.JSONDecoder(); s = sys.stdin.read(); i = 0; tot = 0.0
while i < len(s):
    s2 = s[i:].lstrip()
    if not s2: break
    o, n = dec.raw_decode(s2); i = len(s) - len(s2) + n
    tot += o.get(\"end\", {}).get(\"sum_received\", {}).get(\"bits_per_second\", 0)
print(\"%.2f\" % (tot / 1e9))'" > "$run/bulk_$h.gbps"
		done
		echo "bulk     ring 12->13->11->12 over p2, $PROCS iperf3 x $rate, received Gb/s: $(for h in "${RING[@]}"; do echo -n "$h $(cat "$run/bulk_$h.gbps") "; done)" >> "$run/meta.txt"
	else
		echo "bulk     none" >> "$run/meta.txt"
	fi
	tail -1 "$run/meta.txt"
done
