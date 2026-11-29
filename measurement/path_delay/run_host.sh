#!/bin/bash
# measurement/path_delay/run_host.sh TAG SECONDS [LOAD_GBPS] - the measured flow through the whole host path (METHOD.md
# section 11): nmhost sends UDP frames through the kernel out of fpga4 p1 and receives them on fpga4 p2, one host,
# one card, one PHC; the card stamps them on the way (bitstream version 2: host frames, flags bit 4).
#
#   TAG        the run's name: $SYNSUS_RESULTS/nicmeas/<stamp>_<TAG>/
#   SECONDS    how long the measured flow runs
#   LOAD_GBPS  each load card's wire rate into fpga4 p2 (fpga1/2/3, as run.sh); 0 or absent = none
#   IPERF_HOSTS  (env) switch congestion from hosts' ConnectX ports by iperf2 UDP instead of the load cards (the author,
#              2026-11-15; METHOD.md): each host runs IPERF_P streams of IPERF_BW, IPERF_LEN-B datagrams, to
#              IPERF_DST, a free address on p2's subnet whose neighbour entry is fpga4 p2's MAC (the switch domain must
#              list the hosts' ports as `senders`). The frames past the queue reach S4's kernel, which drops them:
#              requires STEER=1.
#   STEER      1 = keep a receive load off the measured flow (env; host/nm_rss.py): RSS sends every other flow to load
#              queues whose interrupts move to NUMA node 0, the measured flow keeps its queue, interrupt and core.
#              Restored at exit. Use it for the idle run that a STEER=1 run is compared with. THREADS=1 only.
#   THREADS    senders (env, default 1): the host's load is nmhost's own traffic, every frame measured (the author,
#              2026-11-14: no iperf). THREADS senders x 1e9 / (PERIOD_NS + JITTER_NS/2) frames a second; each sender
#              has a receiving socket and an error-queue reader. CPUS_TX / CPUS_RX one a sender, CPUS_AUX the clock
#              sampler then the error-queue readers (all on the card's node, physical cores)
#
# Runs on replica-s4. The switch must have manifest.yaml applied, every card the nicmeas bitstream.
set -euo pipefail

TAG=${1:?usage: run_host.sh TAG SECONDS [LOAD_GBPS]}
SECONDS_RUN=${2:?usage: run_host.sh TAG SECONDS [LOAD_GBPS]}
LOAD_GBPS=${3:-0}
LEN=${LEN:-1024}
PERIOD_NS=${PERIOD_NS:-20000}           # one frame every 20 us (+ jitter): 50 k frames/s through the kernel
JITTER_NS=${JITTER_NS:-2000}
THREADS=${THREADS:-1}
# LOAD_THREADS more flows p1 -> p2 that are sent and received but not measured, each a frame every LOAD_PERIOD_NS
# (the author, 2026-11-16: the busy host of the paper's figure = THREADS=1 LOAD_THREADS=3, so that the measured flow is
# the idle run's own flow); they take the entries of CPUS_TX / CPUS_RX after the measured senders'
LOAD_THREADS=${LOAD_THREADS:-0}
LOAD_PERIOD_NS=${LOAD_PERIOD_NS:-8000}
CPUS_TX=${CPUS_TX:-13,15,17,19}         # node 1 = the card's; one physical core a thread
CPUS_RX=${CPUS_RX:-5,7,9,11}
CPUS_AUX=${CPUS_AUX:-21,23,1,3,45}
BDF=${BDF:-0000:ca:00.0}
P1_MAC=00:0a:35:06:50:94; P2_MAC=00:0a:35:06:50:95; P1_IP=177.0.4.1; P2_IP=177.0.4.2
LOAD_HOSTS=(${LOAD_HOSTS:-replica-s2 replica-s1 replica-s3})
IPERF_HOSTS=(${IPERF_HOSTS:-})
IPERF_IF=${IPERF_IF:-ens5f1np1}         # the GPU servers' ConnectX (rdma3 / rdma4); never ens5f0np0 (the lab's NCCL PTP)
IPERF_P=${IPERF_P:-20}
IPERF_BW=${IPERF_BW:-10G}
IPERF_LEN=${IPERF_LEN:-1472}            # 1514-B frames
IPERF_DST=${IPERF_DST:-177.0.4.99}
STEER=${STEER:-0}
NODE0_CPUS=${NODE0_CPUS:-0,2,4,6,8,10,12,14,16,18,20,22,24,26,28,30}

SYNSUS=$(cd "$(dirname "$0")/../.." && pwd)
BIN=$SYNSUS/build/nicmeas/bin
for b in nicmeas nmhost; do [ -x "$BIN/$b" ] || { echo "no $BIN/$b: make -C $SYNSUS/measurement/path_delay/host" >&2; exit 1; }; done
OUT=${SYNSUS_RESULTS:-$HOME/synsus-results}/nicmeas/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
{
    echo "started  $(date -Iseconds)"
    echo "by       $USER@$(hostname)"
    echo "command  run_host.sh $*"
    echo "host     $(hostname) $BDF p1 -> p2, len $LEN, $THREADS senders each every $PERIOD_NS ns + 0..$JITTER_NS, $SECONDS_RUN s, cpus tx $CPUS_TX rx $CPUS_RX aux $CPUS_AUX"
    echo "load     ${LOAD_HOSTS[*]} at $LOAD_GBPS Gb/s each (0 = none)"
    echo "iperf    ${IPERF_HOSTS[*]:-none} ${IPERF_HOSTS:+$IPERF_P x $IPERF_BW, $IPERF_LEN B to $IPERF_DST}"
    echo "steer    $STEER"
    echo "hostload $LOAD_THREADS unmeasured flows, each a frame every $LOAD_PERIOD_NS ns"
    echo "tree     $(git -C "$SYNSUS" rev-parse --short HEAD) $(git -C "$SYNSUS" status --porcelain | grep -q . && echo '+ uncommitted changes')"
} > "$OUT/meta.txt"

# nothing answers ARP in the nicmeas domain (unicast only): both directions' neighbours by hand
sudo -n ip netns exec fpga4_p1 ip neigh replace $P2_IP lladdr $P2_MAC dev enp202s0np0 nud permanent
sudo -n ip netns exec fpga4_p2 ip neigh replace $P1_IP lladdr $P1_MAC dev enp202s0np1 nud permanent

[ ${#IPERF_HOSTS[@]} -gt 0 ] && [ "$STEER" != 1 ] && { echo "IPERF_HOSTS needs STEER=1" >&2; exit 1; }
[ "$STEER" = 1 ] && [ "$THREADS" != 1 ] && { echo "STEER=1 needs THREADS=1" >&2; exit 1; }
RESTORE=()
steer() {
    # the card's interrupt vectors are named <mqnicN>-<eq>; p2's receive queue q -> vector q (one EQ a queue)
    local dev irq q w loadq c=0
    dev=$(grep -h "^ *$(ls /sys/bus/pci/devices/$BDF/msi_irqs | head -1):" /proc/interrupts | awk '{print $NF}')
    dev=${dev%-*}
    read -r m q w <<< "$(python3 "$SYNSUS/measurement/path_delay/host/nm_rss.py" $P1_IP $P2_IP 5000 6070 | head -1)"
    loadq=$(python3 "$SYNSUS/measurement/path_delay/host/nm_rss.py" $P1_IP $P2_IP 5000 6070 | tail -1)
    RESTORE+=("sudo -n ip netns exec fpga4_p2 ethtool -X enp202s0np1 equal 48")
    sudo -n ip netns exec fpga4_p2 ethtool -X enp202s0np1 weight $w
    for lq in $loadq; do
        irq=$(grep "$dev-$lq\$" /proc/interrupts | cut -d: -f1 | tr -d ' ')
        RESTORE+=("echo $(cat /proc/irq/$irq/smp_affinity_list) | sudo -n tee /proc/irq/$irq/smp_affinity_list")
        echo "$NODE0_CPUS" | cut -d, -f$((c + 1)) | sudo -n tee /proc/irq/$irq/smp_affinity_list > /dev/null
        c=$((c + 1))
    done
    echo "steer    measured flow: entry $m -> queue $q ($dev-$q on cpu $(cat /proc/irq/$(grep "$dev-$q\$" /proc/interrupts | cut -d: -f1 | tr -d ' ')/effective_affinity_list)); load queues $loadq -> cpus $NODE0_CPUS" >> "$OUT/meta.txt"
}
PIDS=()
cleanup() {
    for p in "${PIDS[@]}"; do sudo -n kill "$p" 2>/dev/null || true; done
    for h in "${IPERF_HOSTS[@]}"; do ssh "$h" 'pkill -x nm_iperf2' 2>/dev/null || true; done
    for r in "${RESTORE[@]}"; do eval "$r" > /dev/null || true; done
}
trap cleanup EXIT
[ "$STEER" = 1 ] && steer
EXTRA=$((SECONDS_RUN + 6))
if [ "$LOAD_GBPS" != 0 ]; then
    k=1
    for h in "${LOAD_HOSTS[@]}"; do
        ssh "$h" sudo "$BIN/nicmeas" --bdf "$BDF" --role load --port 0 --dst-mac "$P2_MAC" --flow "$k" --len "$LEN" \
            --gbps "$LOAD_GBPS" --seconds "$EXTRA" > "$OUT/load_$h.log" 2>&1 &
        PIDS+=($!)
        k=$((k + 1))
    done
fi
for h in "${IPERF_HOSTS[@]}"; do
    # iperf2: a UDP client needs no server (iperf3 does); the hosts lack it, so it is copied (glibc 2.31 -> 2.41 runs)
    scp -q /usr/bin/iperf "$h:/tmp/nm_iperf2"
    ssh "$h" "sudo -n ip neigh replace $IPERF_DST lladdr $P2_MAC dev $IPERF_IF nud permanent &&
              sudo -n ip route replace $IPERF_DST/32 dev $IPERF_IF &&
              exec /tmp/nm_iperf2 -u -c $IPERF_DST -b $IPERF_BW -l $IPERF_LEN -P $IPERF_P -t $EXTRA -i 1" \
        > "$OUT/iperf_$h.log" 2>&1 &
    PIDS+=($!)
done
[ "$LOAD_GBPS" != 0 ] || [ ${#IPERF_HOSTS[@]} -gt 0 ] && sleep 3 || true

sudo -n "$BIN/nmhost" --tx-netns fpga4_p1 --tx-if enp202s0np0 --rx-netns fpga4_p2 --rx-if enp202s0np1 \
    --dst-ip $P2_IP --dst-mac $P2_MAC --bdf "$BDF" --len "$LEN" --period-ns "$PERIOD_NS" --jitter-ns "$JITTER_NS" \
    --seconds "$SECONDS_RUN" --threads "$THREADS" --load-threads "$LOAD_THREADS" --load-period-ns "$LOAD_PERIOD_NS" --cpu-tx "$CPUS_TX" --cpu-rx "$CPUS_RX" --cpu-aux "$CPUS_AUX" \
    --out "$OUT/host.csv" \
    > "$OUT/host.log" 2>&1
for p in "${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
PIDS=()
grep -h '^SUMMARY' "$OUT"/*.log || true
python3 "$SYNSUS/measurement/path_delay/host/nm_host_parts.py" "$OUT/host.csv" | tee "$OUT/parts.txt"
echo "results in $OUT"
