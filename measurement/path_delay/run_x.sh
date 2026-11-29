#!/bin/bash
# measurement/path_delay/run_x.sh TAG SECONDS - the measured flow across two servers (METHOD.md): nmhost --mode tx sends
# UDP frames through the kernel out of fpga4 p1 on replica-s4 (this host), the switch takes them to fpga5 p1 on
# replica-s5, where nmhost --mode rx receives them. Each end stamps on its own host and card; the two cards'
# PHCs follow Synsus's grandmaster through ptp4l on their p2 ports (started by hand before, see METHOD.md), so only
# the Switch part spans two clocks. nm_join.py joins the ends, nm_host_parts.py splits them into the four parts.
#
#   TAG        the run's name: $SYNSUS_RESULTS/nicmeas/<stamp>_x_<TAG>/
#   SECONDS    how long the measured flow runs
#   STEER      1 = keep a receive load off the measured flow on the receiver (nm_rss.py's weights on fpga5 p1; the
#              measured queue's interrupt on RX_IRQ_CPU, the load queues' on LOAD_IRQ_CPUS; restored at exit)
#   RX         the receiving card: fpga5 (replica-s5, the default) or fpga1 (replica-s2, 2026-11-25: the
#              receiver on one of Synsus's own Xeon hosts, away from S5's periodic stalls)
#   IPERF_HOSTS  switch congestion: "HOST:IF[:NETNS] ..." hosts that send iperf2 UDP (IPERF_P x IPERF_BW, IPERF_LEN B)
#              from IF (in NETNS if given, e.g. an FPGA port through the kernel) to IPERF_DST, whose neighbour is the
#              receiving port's MAC (the switch domain lists those ports as senders or members); this host itself
#              (replica-s4, the sender) may be one of them: the busy host's line-rate load, run locally
#   IPERF_CPUS taskset list for the iperf clients (default: any cpu)
#   LOAD_THREADS / LOAD_PERIOD_NS  the host's own load: unmeasured flows sent and received by nmhost on both hosts
#   MEMHOG_TX / MEMHOG_RX  space-separated cpus on the sender / the receiver that build/nicmeas/bin/memhog keeps busy
#              copying memory for the whole run (the busy host, as section 12's level 3)
#   TX_CPUS / TX_AUX     sender (S4, the card on NUMA node 1): the sending threads, then the clock sampler + error queues
#   RX_CPUS / RX_AUX     receiver: the receiving threads, the clock sampler (defaults per RX below)
#
# The switch must carry the nicmeas-x domain (fpga4:p1 and the receiving card's p1) and both cards the nicmeas bitstream.
set -euo pipefail

TAG=${1:?usage: run_x.sh TAG SECONDS}
SECONDS_RUN=${2:?usage: run_x.sh TAG SECONDS}
LEN=${LEN:-1024}
PERIOD_NS=${PERIOD_NS:-20000}
JITTER_NS=${JITTER_NS:-2000}
LOAD_THREADS=${LOAD_THREADS:-0}
LOAD_PERIOD_NS=${LOAD_PERIOD_NS:-8000}
TX_CPUS=${TX_CPUS:-13,15,17,19}
TX_AUX=${TX_AUX:-21,23}
RX=${RX:-fpga5}
case $RX in
fpga5)  RX_HOST=replica-s5; RX_BDF=0000:01:00.0; RX_NS=fpga5_p1; RX_IF=enp1s0np0; RX_IP=177.0.5.1
        RX_MAC=00:0a:35:06:09:8a; RX_NS2=fpga5_p2; RX_PMC=pmc
        D_RX_CPUS=11,12,13,14; D_RX_AUX=13; D_RX_IRQ=9; D_LOAD_IRQS=0,1,2,3,4,5,6,7 ;;
fpga1)  # Xeon Gold 5317, two NUMA nodes, the card on node 1 (odd cpus), as S4
        RX_HOST=replica-s2; RX_BDF=0000:ca:00.0; RX_NS=fpga1_p1; RX_IF=enp202s0np0; RX_IP=177.0.1.1
        RX_MAC=00:0a:35:06:09:3c; RX_NS2=fpga1_p2; RX_PMC=$HOME/Synsus/opt/bin/pmc
        D_RX_CPUS=15,17,19,21; D_RX_AUX=23; D_RX_IRQ=13; D_LOAD_IRQS=25,27,29,31,33,35,37,39 ;;
*)      echo "RX: fpga5 or fpga1" >&2; exit 1 ;;
esac
RX_CPUS=${RX_CPUS:-$D_RX_CPUS}
RX_AUX=${RX_AUX:-$D_RX_AUX}
RX_IRQ_CPU=${RX_IRQ_CPU:-$D_RX_IRQ}
LOAD_IRQ_CPUS=${LOAD_IRQ_CPUS:-$D_LOAD_IRQS}
STEER=${STEER:-0}
IPERF_HOSTS=(${IPERF_HOSTS:-})
IPERF_P=${IPERF_P:-20}
IPERF_BW=${IPERF_BW:-10G}
IPERF_LEN=${IPERF_LEN:-1472}
IPERF_DST=${IPERF_DST:-${RX_IP%.1}.99}
IPERF_CPUS=${IPERF_CPUS:-}
MEMHOG_TX=${MEMHOG_TX:-}
MEMHOG_RX=${MEMHOG_RX:-}

TX_BDF=0000:ca:00.0; TX_NS=fpga4_p1; TX_IF=enp202s0np0; TX_IP=177.0.4.1; TX_MAC=00:0a:35:06:50:94

SYNSUS=$(cd "$(dirname "$0")/../.." && pwd)
BIN=$SYNSUS/build/nicmeas/bin
OUT=${SYNSUS_RESULTS:-$HOME/synsus-results}/nicmeas/$(date +%Y%m%d_%H%M%S)_x_$TAG
RTMP=/var/tmp/$USER/nmx_$TAG                    # the receiver writes locally: root cannot write the NFS tree
mkdir -p "$OUT"
{
    echo "started  $(date -Iseconds)"
    echo "by       $USER@$(hostname)"
    echo "command  run_x.sh $*"
    echo "path     $(hostname) $TX_BDF $TX_IF -> $RX_HOST $RX_BDF $RX_IF, len $LEN, every $PERIOD_NS ns + 0..$JITTER_NS, $SECONDS_RUN s"
    echo "cpus     tx $TX_CPUS aux $TX_AUX; rx $RX_CPUS aux $RX_AUX, measured irq $RX_IRQ_CPU, load irqs $LOAD_IRQ_CPUS"
    echo "iperf    ${IPERF_HOSTS[*]:-none} ${IPERF_HOSTS:+$IPERF_P x $IPERF_BW, $IPERF_LEN B to $IPERF_DST}"
    echo "steer    $STEER"
    echo "hostload $LOAD_THREADS unmeasured flows, each a frame every $LOAD_PERIOD_NS ns"
    echo "memhog   tx cpus ${MEMHOG_TX:-none}; rx cpus ${MEMHOG_RX:-none}"
    echo "tree     $(git -C "$SYNSUS" rev-parse --short HEAD) $(git -C "$SYNSUS" status --porcelain | grep -q . && echo '+ uncommitted changes')"
} > "$OUT/meta.txt"
# the PTP state of both cards at the start
PMC="-u -b 0 -s /var/run/ptp4l-nm 'GET TIME_STATUS_NP'"
ptpstate() { grep -E 'master_offset|gmIdentity' | tr -s ' \n' ' '; }
echo "ptp tx   $(sudo -n ip netns exec fpga4_p2 sh -c "pmc $PMC" 2>/dev/null | ptpstate)" >> "$OUT/meta.txt"
echo "ptp rx   $(ssh $RX_HOST "sudo -n ip netns exec $RX_NS2 sh -c \"$RX_PMC $PMC\"" 2>/dev/null | ptpstate)" >> "$OUT/meta.txt"

RESTORE=()
PIDS=()
# run a command on HOST: locally if HOST is this host (S4 refuses ssh to itself), else over ssh
on() { if [ "$1" = "$(hostname)" ]; then bash -c "$2"; else ssh "$1" "$2"; fi; }

cleanup() {
    for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
    ssh $RX_HOST 'sudo -n pkill -x nmhost; pkill -x memhog' 2>/dev/null || true
    pkill -x memhog 2>/dev/null || true
    for hi in "${IPERF_HOSTS[@]}"; do on "${hi%%:*}" 'sudo -n pkill -x nm_iperf2' 2>/dev/null || true; done
    for r in "${RESTORE[@]}"; do ssh $RX_HOST "$r" > /dev/null 2>&1 || true; done
}
trap cleanup EXIT

steer() {
    # the receiver's interrupt vectors are named <mqnicN>-<q>; p1's receive queue q -> vector q (one EQ a queue)
    local nq dev m q w loadq irq c=0 lq
    nq=$(ssh $RX_HOST "sudo -n ip netns exec $RX_NS ethtool -x $RX_IF" | awk '/^ *[0-9]+:/{for(i=2;i<=NF;i++) if($i+1>n) n=$i+1} END{print n}')
    dev=$(ssh $RX_HOST "grep -h \"^ *\$(ls /sys/bus/pci/devices/$RX_BDF/msi_irqs | head -1):\" /proc/interrupts" | awk '{print $NF}')
    dev=${dev%-*}
    read -r m q w <<< "$(python3 "$SYNSUS/measurement/path_delay/host/nm_rss.py" $TX_IP $RX_IP 5000 6070 --queues $nq | head -1)"
    loadq=$(python3 "$SYNSUS/measurement/path_delay/host/nm_rss.py" $TX_IP $RX_IP 5000 6070 --queues $nq | tail -1)
    RESTORE+=("sudo -n ip netns exec $RX_NS ethtool -X $RX_IF equal $nq")
    ssh $RX_HOST "sudo -n ip netns exec $RX_NS ethtool -X $RX_IF weight $w"
    for lq in $q $loadq; do
        irq=$(ssh $RX_HOST "grep '$dev-$lq\$' /proc/interrupts" | cut -d: -f1 | tr -d ' ')
        RESTORE+=("echo $(ssh $RX_HOST cat /proc/irq/$irq/smp_affinity_list) | sudo -n tee /proc/irq/$irq/smp_affinity_list")
        if [ "$lq" = "$q" ]; then
            ssh $RX_HOST "echo $RX_IRQ_CPU | sudo -n tee /proc/irq/$irq/smp_affinity_list" > /dev/null
        else
            ssh $RX_HOST "echo $(echo "$LOAD_IRQ_CPUS" | tr , '\n' | sed -n "$((c % $(echo "$LOAD_IRQ_CPUS" | tr , '\n' | wc -l) + 1))p") | sudo -n tee /proc/irq/$irq/smp_affinity_list" > /dev/null
            c=$((c + 1))
        fi
    done
    echo "steer    $nq queues; measured flow: entry $m -> queue $q ($dev-$q on cpu $RX_IRQ_CPU); load queues $loadq -> cpus $LOAD_IRQ_CPUS" >> "$OUT/meta.txt"
}
[ "$STEER" = 1 ] && steer

EXTRA=$((SECONDS_RUN + 6))
if [ -n "$MEMHOG_TX" ]; then "$BIN/memhog" $MEMHOG_TX > /dev/null 2>&1 & PIDS+=($!); fi
if [ -n "$MEMHOG_RX" ]; then ssh $RX_HOST "exec $BIN/memhog $MEMHOG_RX" > /dev/null 2>&1 & PIDS+=($!); fi
ssh $RX_HOST "mkdir -p $RTMP && rm -f $RTMP/rx.csv $RTMP/rx_clk.csv && sudo -n $BIN/nmhost --mode rx --rx-netns $RX_NS --rx-if $RX_IF \
    --bdf $RX_BDF --len $LEN --period-ns $PERIOD_NS --jitter-ns $JITTER_NS --seconds $SECONDS_RUN --listen-s $((SECONDS_RUN * 4)) \
    --load-threads $LOAD_THREADS --cpu-rx $RX_CPUS --cpu-aux $RX_AUX --out $RTMP/rx.csv" > "$OUT/rx.log" 2>&1 &
PIDS+=($!)
for i in $(seq 100); do grep -q '^READY' "$OUT/rx.log" && break; sleep 0.1; done
grep -q '^READY' "$OUT/rx.log" || { echo "the receiver did not start:" >&2; cat "$OUT/rx.log" >&2; exit 1; }
for hi in "${IPERF_HOSTS[@]}"; do
    IFS=: read -r h ifc ns <<< "$hi"
    NX=${ns:+sudo -n ip netns exec $ns}      # an FPGA port lives in its netns; iperf runs there as root
    # iperf2: a UDP client needs no server; the hosts may lack it, so it is copied
    if [ "$h" = "$(hostname)" ]; then cp /usr/bin/iperf /tmp/nm_iperf2; else scp -q /usr/bin/iperf "$h:/tmp/nm_iperf2"; fi
    on "$h" "sudo -n $NX ip neigh replace $IPERF_DST lladdr $RX_MAC dev $ifc nud permanent &&
              sudo -n $NX ip route replace $IPERF_DST/32 dev $ifc &&
              exec $NX ${IPERF_CPUS:+taskset -c $IPERF_CPUS} /tmp/nm_iperf2 -u -c $IPERF_DST -b $IPERF_BW -l $IPERF_LEN -P $IPERF_P -t $EXTRA -i 1" \
        > "$OUT/iperf_$h.log" 2>&1 &
    PIDS+=($!)
done
[ ${#IPERF_HOSTS[@]} -gt 0 ] && sleep 3

sudo -n "$BIN/nmhost" --mode tx --tx-netns $TX_NS --tx-if $TX_IF --dst-ip $RX_IP --dst-mac $RX_MAC --bdf $TX_BDF \
    --len "$LEN" --period-ns "$PERIOD_NS" --jitter-ns "$JITTER_NS" --seconds "$SECONDS_RUN" \
    --load-threads "$LOAD_THREADS" --load-period-ns "$LOAD_PERIOD_NS" --cpu-tx "$TX_CPUS" --cpu-aux "$TX_AUX" \
    --out "$OUT/tx.csv" > "$OUT/tx.log" 2>&1
sleep 2   # the last frames
ssh $RX_HOST 'sudo -n pkill -INT -x nmhost'   # the receiver writes its rows and exits
pkill -x memhog 2>/dev/null || true
ssh $RX_HOST 'pkill -x memhog' 2>/dev/null || true
for p in "${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
PIDS=()
scp -q "$RX_HOST:$RTMP/rx.csv" "$RX_HOST:$RTMP/rx_clk.csv" "$OUT/"
ssh $RX_HOST "rm -rf $RTMP"
python3 "$SYNSUS/measurement/path_delay/host/nm_join.py" "$OUT"
python3 "$SYNSUS/measurement/path_delay/host/nm_host_parts.py" "$OUT/host.csv" | tee "$OUT/parts.txt"
echo "results in $OUT"
