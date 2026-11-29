#!/bin/bash
# xtraffic_run.sh CFG PATTERN QOS PEAK% SECONDS LOAD% ... - Synsus under incast cross traffic (docs/xtraffic.md).
#
# CFG       a Synsus round configuration (bench/cfg/*.cfg); the cluster must be up with it (synsustb up)
# PATTERN   none | incast. incast follows Canel et al., IMC'24 (Meta, measured at the receiver), service
#           "storage" (the author's call, 2026-10-16: an SMR replica lives among storage servers), scaled to one
#           receiver port of this testbed - node 0's own 100 GbE ToR downlink, the port Synsus's frames to node 0
#           also leave the switch by:
#             when: every second draws a burst rate from IMC'24 Fig. 2a (storage: 2-37 bursts/s, median ~8),
#               bursts arrive as a Poisson process at that rate; each burst's duration comes from Fig. 2b
#               (storage: 55 % 1 ms, 77 % <= 2 ms, 98 % <= 10 ms, up to 20 ms; mean 2.2 ms).
#             how much: A (replica-s4's ConnectX) paced at the line rate minus Synsus's own rate to node 0 at
#               this load, so A and Synsus together fill the downlink while a burst lasts; B (S5's ConnectX)
#               adds, paced over the burst, the bytes that fill node 0's 2-MB queue to the burst's peak, which
#               each burst draws from Fig. 4a (PEAK = fig4a; storage: 27-100 % of the queue, median ~51 %; the
#               figure is the per-minute high watermark, so per burst this is on the heavy side) or is fixed
#               at PEAK % for every burst.
#           The tables below are read off the figures (xburst --dur-cdf / --rate-cdf / --bytes-cdf).
#           Frames of the standard 1500-B MTU (1514 B), 256 flows a sender, the same seed on both senders (they
#           draw the same schedule). A's rate depends on Synsus's load, so the senders start afresh for every load
#           point: one run directory per point.
# QOS       shared | priority  (apply_qos.py via tofino_setup --mode qos, with `deliver`: queue 7 strict for Synsus
#           in priority; queue 0 of every server port capped at 2 MB in both)
# PEAK      fig4a (each burst draws its queue peak from IMC'24 Fig. 4a) or a fixed % (ignored for none)
# 2026-10-25 (e14, docs/xtraffic.md): TRACE=FILE replays a trace drawn once (scripts/xt_trace.py) on both senders
# instead of drawing here (PEAK is then ignored; tag p<PEAK> becomes ptrace), so every system meets the same bursts;
# EXP (default e7_xtraffic) the experiment directory; QOS_EXTRA words appended to the switch's QOS_MODE (",udp=5555":
# Waverunner's frames in the priority queue too, the switch exactly as for Waverunner's runs); SYNSUS_CAP (sweep.sh's)
# also sets Synsus's own rate into node 0, which sender A leaves room for.
# P4_PROG (2026-10-30): the switch program the qos mode is applied to, default fabric_qos_tc with its transparent
# clock ON (the author's call 2026-10-30: every experiment from now on; docs/ptp_congestion.md); TC_WORD= (empty)
# applies the qos mode without it, as every run before 2026-10-30.
# Output: $SYNSUS_RESULTS/e7_xtraffic/<stamp>_<cfg>_<pattern>_<qos>_p<PEAK>_l<LOAD>/ (sweep.sh's) with meta.txt
# lines for the cross traffic and the senders' logs.
set -u
CFG=$1 PATTERN=$2 QOS=$3 PEAK=$4 SECS=$5; shift 5
HERE=$(cd "$(dirname "$0")" && pwd)
S=$(basename "$CFG" .cfg)
EXP=${EXP:-e7_xtraffic} TRACE=${TRACE:-} QOS_EXTRA=${QOS_EXTRA:-}
[ -n "$TRACE" ] && PEAK=trace
VICTIM_MAC=00:0a:35:06:0b:72          # node 0 = fpga2 (replica-s1) p1
# VICTIM_MACS (2026-10-26): a comma list of p1 MACs instead, with a trace whose fourth column picks one a burst
# (xt_trace.py --ports): every node's port takes the same rate A (Synsus's inbound traffic is the same at every node)
VICTIM_MAC=${VICTIM_MACS:-$VICTIM_MAC}
VICTIM_HOST=replica-s1
SERIES_DIR=/var/tmp/$USER
NODES=$(python3 -c "import configparser,sys; c=configparser.ConfigParser(inline_comment_prefixes=('#',)); c.read('$CFG'); print(' '.join(c[s]['host'] for s in sorted(c.sections()) if s.startswith('node')))")
# S6 has a Synsus card (Synsus's PTP domain) and a ConnectX in the senders' RDMA domain: the offset between them
# (2026-10-25: S3, node 1 of the S1 / S3 / S2 cluster, has both: ConnectX ptp5 in the RDMA domain, its Synsus card ptp6)
OFFSET_HOST=${OFFSET_HOST:-replica-s3} OFFSET_RDMA_PHC=${OFFSET_RDMA_PHC:-/dev/ptp5} OFFSET_SYNSUS_PHC=${OFFSET_SYNSUS_PHC:-/dev/ptp6}
FRAME=1514 PACE_US=2 SEED=${SEED:-7}
QCAP=1999500                          # bytes: 1333 x 1500, apply_qos.py's QCAP_BYTES
# IMC'24, service storage, read off the figures: Fig. 2b (ms : CDF), Fig. 2a (bursts per second : CDF), Fig. 4a
# (queue high watermark as a fraction of the queue's capacity : CDF)
DUR_CDF="1:0.55,2:0.77,3:0.87,4:0.915,5:0.94,6:0.955,7:0.965,8:0.975,10:0.98,12:0.99,15:0.995,20:1"
RATE_CDF="2:0,4.7:0.1,5.6:0.2,7.4:0.4,8.4:0.6,11.4:0.8,13.7:0.85,16.6:0.92,23.7:0.95,28.3:0.98,37:1"
PEAK_CDF="0.265:0,0.297:0.05,0.36:0.1,0.40:0.2,0.45:0.3,0.47:0.4,0.51:0.5,0.56:0.6,0.61:0.7,0.67:0.8,0.72:0.85,0.77:0.9,0.87:0.95,0.93:0.97,1:1"
# Synsus's rate into node 0 at LOAD %: the other nodes x (LOAD x frags_per_round fragments of 1048 B on the wire and
# one 88-B control frame) per round
synsus_gbps() { python3 - "$CFG" "$1" "${SYNSUS_CAP:-}" <<'PY'
import sys, configparser
c = configparser.ConfigParser(inline_comment_prefixes=("#",)); c.read(sys.argv[1]); k = c["cluster"]
T, F, L = float(k["round_ns"]), int(k["frags_per_round"]), float(sys.argv[2]) / 100
n = sum(1 for s in c.sections() if s.startswith("node"))
cap = float(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3] else F * 1e9 / T     # requests/s a node at 100 %
print("%.3f" % ((n - 1) * (L * cap * 1048 * 8 / 1e9 + 88 * 8 / T)))
PY
}
# the senders: the ConnectX ports of S4 and S5 (S6 is Synsus's node 2 since 2026-10-16, S2 being down)
# per role: host, port (--ibdev: a raw-packet QP; --ifname: the kernel), the namespace prefix, the PHC that schedules
# it, source MAC, queue pairs / threads, cores
declare -A GEN=([A]=replica-s4 [B]=replica-s5)
declare -A GEN_DEV=([A]="--ibdev mlx5_1" [B]="--ibdev rocep66s0f1")
declare -A GEN_NS=([A]="sudo -n" [B]="sudo -n")
declare -A GEN_PHC=([A]=/dev/ptp5 [B]=/dev/ptp3)
declare -A GEN_MAC=([A]=e8:eb:d3:ed:c5:3f [B]=e8:eb:d3:ed:c5:ef)
declare -A GEN_Q=([A]=2 [B]=1)
declare -A GEN_CPU=([A]=2,4 [B]=24)
declare -A GEN_PACE=([A]=$PACE_US [B]=$PACE_US)
# XT_B=fpga4 (2026-10-26, the author: no GPU server in a three-node experiment): B from S4's own FPGA card (fpga4 p1,
# not a node) through the kernel, scheduled by S4's ConnectX PHC like A; 8 threads on the card's NUMA node keep a
# trace's worst burst (2 MB in 0.5 ms = 32 Gb/s) on time (6 were up to 0.37 ms late). The manifest must list fpga4:p1
# among the data domain's senders, and the RDMA PTP domain need only hold S4 and S3 (ptp.sh PTP_HOSTS).
if [ "${XT_B:-}" = fpga4 ]; then
    GEN[B]=replica-s4 GEN_DEV[B]="--ifname enp202s0np0" GEN_NS[B]="sudo -n ip netns exec fpga4_p1" GEN_PHC[B]=/dev/ptp5
    GEN_MAC[B]=00:0a:35:06:50:94 GEN_Q[B]=8 GEN_CPU[B]=25,27,29,31,33,35,37,39 GEN_PACE[B]=8   # a sendmmsg() a chain
fi
on() { local h=$1; shift; if [ "$h" = "$(hostname)" ]; then bash -c "$*"; else ssh -o BatchMode=yes "$h" "$*"; fi; }
case $PATTERN in none|incast) ;; *) echo "PATTERN: none | incast"; exit 2 ;; esac
case $QOS in shared|priority) ;; *) echo "QOS: shared | priority"; exit 2 ;; esac
(cd ~/testbed-fabric && QOS_MODE=$QOS,deliver${TC_WORD-,tc}$QOS_EXTRA .venv/bin/python -m ops.tofino_setup --topo synsus-topo.yaml --p4-prog ${P4_PROG:-fabric_qos_tc} \
    --mode qos 2>&1 | grep -E "\[QOS\] mode|ERROR" | sed 's/.*| //') || exit 1
for h in $(printf "%s\n" "${GEN[@]}" | sort -u); do on $h "cp ~/Synsus/bench/bin/xburst /tmp/xburst"; [ -n "$TRACE" ] && on $h "cat > /tmp/xt_trace.txt" < "$TRACE"; done
for LOAD in "$@"; do
    TAG=${S}_${PATTERN}_${QOS}_p${PEAK}${TAG_SUFFIX:-}_l${LOAD}      # TAG_SUFFIX: e.g. _eq (SYNSUS_CAP set) vs _own
    pids=() GL=$(mktemp -d)
    # every point starts on a cluster that runs whole (synsus-bench refuses a halted node)
    "$HERE/../../testbed/synsustb" --cfg "$CFG" up 2>&1 | grep -iE "error|fail" | head -3
    # Synsus first; the cross traffic only once node 0's bench runs (it was started 5 s ahead before and halted
    # node 0 before its bench was up)
    # every node records what it saw committed, round by round (synsus-bench --series; e14_1h.py reads it)
    for h in $NODES; do on $h "mkdir -p $SERIES_DIR; sudo -n rm -f $SERIES_DIR/xt_series.bin"; done
    BENCH_ARGS="--series $SERIES_DIR/xt_series.bin ${BENCH_ARGS:-}" \
        CONTINUE_ON_HALT=1 SYNSUS_CFG=$CFG "$HERE/sweep.sh" $EXP/$TAG $SECS $LOAD > $GL/sweep.out 2>&1 &
    spid=$!
    if [ $PATTERN = incast ]; then
        until on $VICTIM_HOST 'pgrep -x synsus-bench >/dev/null'; do sleep 0.2; kill -0 $spid 2>/dev/null || break; done
        sleep 0.5
        sg=$(synsus_gbps $LOAD)
        ra=$(python3 -c "print('%.3f' % (100 - $sg))")
        # A_GBPS (2026-10-29): A's rate given, e.g. 99.9 for an incast into the control ports (VICTIM_MACS = p2), where
        # Synsus sends nothing of its own
        [ -n "${A_GBPS:-}" ] && ra=$A_GBPS sg=0
        if [ -n "$TRACE" ]; then
            bamount="--trace-peak" bdesc="each burst's peak_bytes from the trace"
        elif [ $PEAK = fig4a ]; then
            bamount="--bytes-cdf $(python3 -c "print(','.join('%d:%s' % (float(f) * $QCAP, p) for f, p in (x.split(':') for x in '$PEAK_CDF'.split(','))))")"
            bdesc="the bytes of a queue peak drawn per burst from IMC'24 Fig. 4a storage ($PEAK_CDF of $QCAP B)"
        else
            bamount="--burst-bytes $(python3 -c "print(int($PEAK / 100 * $QCAP))")"
            bdesc="queue peak $PEAK % of $QCAP B every burst"
        fi
        now=$(on ${GEN[A]} "sudo -n /tmp/xburst --phc ${GEN_PHC[A]} --print-phc 2>/dev/null | tail -1")
        start=$(( now + 500000000 ))
        for role in A B; do
            h=${GEN[$role]}
            if [ $role = A ]; then amount="--rate-gbps $ra"; else amount="$bamount"; fi
            sched="--dur-cdf $DUR_CDF --rate-cdf $RATE_CDF"
            [ -n "$TRACE" ] && sched="--trace /tmp/xt_trace.txt"
            on $h "${GEN_NS[$role]} /tmp/xburst ${GEN_DEV[$role]} --phc ${GEN_PHC[$role]} --dst-mac $VICTIM_MAC --src-mac ${GEN_MAC[$role]} \
                --frame $FRAME $sched $amount --pace-us ${GEN_PACE[$role]} --seconds $((SECS + 5)) \
                --start-phc $start --qps ${GEN_Q[$role]} --cores ${GEN_CPU[$role]} --seed $SEED" > $GL/$role.xburst 2>&1 &
            pids+=($!)
        done
    fi
    wait $spid; tail -1 $GL/sweep.out
    RUN=$(ls -td ${SYNSUS_RESULTS:-$HOME/synsus-results}/$EXP/*_$TAG | head -1)
    for h in $NODES; do on $h "cat $SERIES_DIR/xt_series.bin; sudo -n rm -f $SERIES_DIR/xt_series.bin" > "$RUN/${h}_series.bin"; done
    if [ $PATTERN = incast ]; then
        for h in $(printf "%s\n" "${GEN[@]}" | sort -u); do on $h 'P=$(pgrep -x xburst); [ -n "$P" ] && sudo -n kill $P; true'; done
        wait "${pids[@]}" 2>/dev/null
        cp $GL/A.xburst $GL/B.xburst "$RUN/"
        # the senders' clock (the RDMA PTP domain) against Synsus's, on the host that has a card in each
        echo "phc_offset_synsus_minus_rdma_ns $(on $OFFSET_HOST "sudo -n python3 ~/Synsus/bench/scripts/phc_offset.py $OFFSET_RDMA_PHC $OFFSET_SYNSUS_PHC")" >> "$RUN/meta.txt"
        [ -n "$TRACE" ] && cp "$TRACE" "$RUN/xt_trace.txt"
        echo "xtraffic incast (IMC'24 storage: ${TRACE:+trace $TRACE (}--dur-cdf $DUR_CDF --rate-cdf $RATE_CDF, seed $SEED${TRACE:+)}), $FRAME-B frames," \
             "256 flows a sender; A ${GEN[A]} ${GEN_DEV[A]} at $ra Gb/s (100 - Synsus's $sg), B ${GEN[B]} ${GEN_DEV[B]}: $bdesc;" \
             "both paced over each burst; started at PHC $start" >> "$RUN/meta.txt"
    else
        echo "xtraffic none" >> "$RUN/meta.txt"
    fi
    echo "switch queues $QOS$QOS_EXTRA (queue 0 capped at 2 MB)${SYNSUS_CAP:+; SYNSUS_CAP $SYNSUS_CAP requests/s a node}" >> "$RUN/meta.txt"
    rm -rf $GL
done
