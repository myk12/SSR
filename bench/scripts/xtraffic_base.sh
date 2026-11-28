#!/bin/bash
# xtraffic_base.sh SYSTEM SECONDS LOAD% ... - a baseline under the same incast as SSR's E7 (docs/xtraffic.md)
#
# SYSTEM  mu   Mu (bench/baselines/mu/run_ol.sh: leader inet-p4lab-14 rdma2, followers gpu-01 / gpu-02), 960-B
#              requests at LOAD % of 210000 req/s (E1's capacity), only the leader proposing
#         wvr  Waverunner with its control plane (bench/baselines/waverunner/raft_sweep.sh) on -12 / -13 / gpu-02,
#              960-B requests at LOAD % of 3897000 req/s; node 0 (-12, a Xeon) wins the first election
#              (--prefer-leader 0: gpu-02's EPYC as the leader holds 3.6 M requests/s, a Xeon 3.9 M), and the
#              cross traffic goes to whichever replica leads when the schedule starts (its events file's
#              `schedule_start role=leader`; the start-up elections before it can move the leadership).
#              VICTIM=follower: into the next node's port instead (a follower: the leader's appends to it
#              cross the congested queue; tag wvr_xtf_l<load>); VICTIM=random (2026-10-26): every replica's port,
#              one a burst by the trace's fourth column (xt_trace.py --ports 3; tag wvr_xtr_l<load>)
# The cross traffic: xtraffic_run.sh's (IMC'24 storage: burst rate per second from Fig. 2a, Poisson arrivals,
# durations from Fig. 2b, a queue peak per burst from Fig. 4a; 1514-B frames, 256 flows a sender, seed 7), into
# the LEADER's ToR downlink - the replica that needs the others' replies to commit, the worst place for a
# leader-based protocol (into a follower's, the leader commits with the other one). The switch's queues are
# shared (no queue of their own for a baseline: the author's rule), queue 0 of every port capped at 2 MB as for
# SSR. A fills the link to the line rate (the leader's own inbound traffic - its followers' acknowledgements -
# is a fraction of a Gb/s: A at 99.9 Gb/s), B adds the burst's queue peak in bytes, both paced over the burst.
# Senders: for wvr, A = -14's ConnectX, B = gpu-01's (as for SSR); for mu, whose replicas hold those, A = -13's
# ConnectX (rdma1) and B = -13's FPGA netdev (fpga3 p1, xburst --ifname: the kernel, six threads), one PHC for
# both. NONE=1: the same points without cross traffic (tag <sys>_none_l<load>).
# 2026-10-25 (e14): EXP (default e7_xtraffic) the experiment directory; TRACE=FILE replays a trace drawn once
# (scripts/xt_trace.py) instead of drawing (A over each burst at its rate, B the burst's peak_bytes), the same file
# as SSR's runs; QOS=shared|priority (default shared; priority with QOS_EXTRA=,udp=5555 puts Waverunner's frames in
# the strict-priority queue, as SSR's are); wvr only: WVR_HOSTS / WVR_MACS / WVR_IPS / WVR_CARDS (default -12 / -13 /
# -11, node 0 = -12 leading: the leader's port is SSR's victim port) and A's rate = the line rate minus Waverunner's
# own rate into the victim (VICTIM=follower: the leader's APPENDs, 1112 B on the wire each, at LOAD % of 3897000/s).
# WVR_CAP (default 3897000, the measured capacity): the requests/s LOAD % is of, e.g. 6666667 so that 50 = 50 Mops/s.
# Output: the system's run directory under $SSR_RESULTS/EXP, one per load, + the senders' logs.
set -u
SYS=$1 SECS=$2; shift 2
NONE=${NONE:-0} VICTIM=${VICTIM:-leader}
EXP=${EXP:-e7_xtraffic} TRACE=${TRACE:-} QOS=${QOS:-shared} QOS_EXTRA=${QOS_EXTRA:-}
PAT=$([ "$NONE" = 1 ] && echo none || { [ "$VICTIM" = follower ] && echo xtf || { [ "$VICTIM" = random ] && echo xtr || echo xt; }; })
[ "$NONE" = 1 ] || PAT=${PAT}_$QOS
# RETX_KB=K (2026-11-07, e14_wvr_retx): raft_sweep.sh passes it to wvr-raft --retx-kb K (only K KiB of the 256-KiB
# retransmission buffer); the tag says it (wvr_<pat>_retxK_l<load>)
[ "$SYS" = wvr ] && [ -n "${RETX_KB:-}" ] && PAT=${PAT}_retx$RETX_KB
HERE=$(cd "$(dirname "$0")" && pwd)
QCAP=1999500
DUR_CDF="1:0.55,2:0.77,3:0.87,4:0.915,5:0.94,6:0.955,7:0.965,8:0.975,10:0.98,12:0.99,15:0.995,20:1"
RATE_CDF="2:0,4.7:0.1,5.6:0.2,7.4:0.4,8.4:0.6,11.4:0.8,13.7:0.85,16.6:0.92,23.7:0.95,28.3:0.98,37:1"
PEAK_CDF="0.265:0,0.297:0.05,0.36:0.1,0.40:0.2,0.45:0.3,0.47:0.4,0.51:0.5,0.56:0.6,0.61:0.7,0.67:0.8,0.72:0.85,0.77:0.9,0.87:0.95,0.93:0.97,1:1"
BYTES_CDF=$(python3 -c "print(','.join('%d:%s' % (float(f) * $QCAP, p) for f, p in (x.split(':') for x in '$PEAK_CDF'.split(','))))")
on() { local h=$1; shift; if [ "$h" = "$(hostname)" ]; then bash -c "$*"; else ssh -o BatchMode=yes "$h" "$*"; fi; }
COMMON="--frame 1514 --dur-cdf $DUR_CDF --rate-cdf $RATE_CDF --seed 7"
case $SYS in
mu)
    VICTIM_MAC=e8:eb:d3:ed:c5:3f LEADER_HOST=inet-p4lab-14 LEADER_PROC=main-ol
    [ "$VICTIM" = follower ] && VICTIM_MAC=e8:eb:d3:ed:c5:ef       # process 2, gpu-01 ens5f1np1 (rocep66s0f1)
    # random (2026-10-27, E14 for Mu): every replica's port, one a burst by the trace's fourth column: process 1 -14,
    # 2 gpu-01, 3 gpu-02 (ens5f1np1, mlx5_1)
    [ "$VICTIM" = random ] && VICTIM_MAC=e8:eb:d3:ed:c5:3f,e8:eb:d3:ed:c5:ef,e8:eb:d3:e8:b6:a5
    AH=inet-p4lab-13 BH=inet-p4lab-13 PHC_A=/dev/ptp5 PHC_B=/dev/ptp5
    A_ARGS="--ibdev mlx5_1 --phc $PHC_A --src-mac e8:eb:d3:e8:b6:c5 --qps 2 --cores 36,38 --pace-us 2"
    B_ARGS="--ifname enp202s0np0 --phc $PHC_B --src-mac 00:0a:35:06:0b:84 --qps 6 --cores 24,26,28,30,32,34 --pace-us 8"
    B_NS="sudo -n ip netns exec fpga3_p1"
    run_point() { EXP=$EXP PAYLOAD=960 "$HERE/../baselines/mu/run_ol.sh" mu_${PAT}_l$1 $SECS 210000 $1; } ;;
wvr)
    read -r -a WVR_HOSTS <<< "${WVR_HOSTS:-inet-p4lab-12 inet-p4lab-13 inet-p4lab-11}"
    WVR_MACS=${WVR_MACS:-00:0a:35:06:0b:72,00:0a:35:06:0b:84,00:0a:35:06:09:3c}
    WVR_IPS=${WVR_IPS:-177.0.2.1,177.0.3.1,177.0.1.1} WVR_CARDS=${WVR_CARDS:-fpga2 fpga3 fpga1}
    AH=inet-p4lab-14 BH=inet-p4lab-gpu-01 PHC_A=/dev/ptp5 PHC_B=/dev/ptp3
    A_ARGS="--ibdev mlx5_1 --phc $PHC_A --src-mac e8:eb:d3:ed:c5:3f --qps 2 --cores 2,4 --pace-us 2"
    B_ARGS="--ibdev rocep66s0f1 --phc $PHC_B --src-mac e8:eb:d3:ed:c5:ef --qps 1 --cores 24 --pace-us 2"
    B_NS="sudo -n"
    # XT_B=fpga4 (2026-10-26, the author: no GPU server in a three-node experiment): B from -14's own FPGA card through
    # the kernel, scheduled by -14's ConnectX PHC like A (xtraffic_run.sh's); the RDMA PTP then holds -14 and -13 only
    if [ "${XT_B:-}" = fpga4 ]; then
        BH=inet-p4lab-14 PHC_B=/dev/ptp5 B_NS="sudo -n ip netns exec fpga4_p1"
        B_ARGS="--ifname enp202s0np0 --phc $PHC_B --src-mac 00:0a:35:06:50:94 --qps 8 --cores 25,27,29,31,33,35,37,39 --pace-us 8"
    fi
    run_point() { PREFER=0 HOSTS="${WVR_HOSTS[*]}" CARDS="$WVR_CARDS" MACS=$WVR_MACS IPS=$WVR_IPS \
        "$HERE/../baselines/waverunner/raft_sweep.sh" $EXP/wvr_${PAT}_l$1 ${WVR_CAP:-3897000} $1:$SECS; } ;;
*) echo "SYSTEM: mu | wvr"; exit 2 ;;
esac
(cd ~/ncs-fabric && QOS_MODE=$QOS,deliver${TC_WORD-,tc}$QOS_EXTRA .venv/bin/python -m ops.tofino_setup --topo ssr-topo.yaml --p4-prog ${P4_PROG:-fabric_qos_tc} \
    --mode qos 2>&1 | grep -E "\[QOS\] mode|ERROR" | sed 's/.*| //') || exit 1
for h in $AH $BH; do on $h "cp ~/SSR/bench/bin/xburst /tmp/xburst"; [ -n "$TRACE" ] && on $h "cat > /tmp/xt_trace.txt" < "$TRACE"; done
for LOAD in "$@"; do
    GL=$(mktemp -d)
    [ $SYS = wvr ] && for h in ${WVR_HOSTS[@]}; do on $h "sudo -n rm -f /tmp/wvr_raft_out.*"; done
    run_point $LOAD > $GL/run.out 2>&1 &
    rpid=$!
    # the cross traffic once the leader runs (both systems spend a few seconds connecting first)
    if [ $NONE = 1 ]; then
        wait $rpid
        RUN=$(ls -td ${SSR_RESULTS:-$HOME/ssr-results}/$EXP/*_${SYS}_none_l$LOAD | head -1)
        cp $GL/run.out "$RUN/"; echo "xtraffic none; switch queues shared (queue 0 capped at 2 MB)" >> "$RUN/meta.txt"
        tail -2 $GL/run.out | cut -c1-200; rm -rf $GL; continue
    fi
    if [ $SYS = mu ]; then
        # the leader's schedule starts once its log is allocated and registered and the start-up sleep is over (with
        # MU_LOG_GIB = 24, ~20 s after the process starts): wait for main-ol's SCHEDULE line, then start the senders
        # 0.5 s later (2026-10-27; before, the senders started a second after the process, and the first bursts
        # met no load)
        until RUN=$(ls -td ${SSR_RESULTS:-$HOME/ssr-results}/$EXP/*_${SYS}_${PAT}_l$LOAD 2>/dev/null | head -1) && \
              [ "$RUN" -nt $GL ] && grep -q '^SCHEDULE' "$RUN/${LEADER_HOST}_$LOAD.log" 2>/dev/null; do
            sleep 0.1; kill -0 $rpid 2>/dev/null || break
        done
    else    # the leader at the schedule's start, or the node after it
        VICTIM_MAC=
        while [ -z "$VICTIM_MAC" ] && kill -0 $rpid 2>/dev/null; do
            for i in 0 1 2; do
                on ${WVR_HOSTS[$i]} "grep -q 'schedule_start role=leader' /tmp/wvr_raft_out.events 2>/dev/null" || continue
                v=$([ "$VICTIM" = follower ] && echo $(((i + 1) % 3)) || echo $i)
                VICTIM_MAC=$(echo $WVR_MACS | cut -d, -f$((v + 1)))
                # random (2026-10-26): every replica's port, one a burst by the trace's fourth column (xt_trace.py --ports 3)
                [ "$VICTIM" = random ] && VICTIM_MAC=$WVR_MACS
                echo "leader: node $i ${WVR_HOSTS[$i]}; victim $VICTIM_MAC ($VICTIM)"; break
            done
            sleep 0.1
        done
    fi
    # the card's PHC against the senders' (RDMA) domain, before and after the run (they drift apart ~0.5 ppm),
    # on -13, which has a card in each; meaningful only while the Waverunner cards run PTP among themselves
    [ $SYS = wvr ] && OFF0=$(on inet-p4lab-13 "sudo -n python3 ~/SSR/bench/scripts/phc_offset.py /dev/ptp5 /dev/ptp6")
    now=$(on $AH "sudo -n /tmp/xburst --phc $PHC_A --print-phc 2>/dev/null | tail -1")
    start=$(( now + 500000000 ))
    # A leaves room for the system's own traffic into the victim: a leader receives only acknowledgements (a fraction
    # of a Gb/s); a Waverunner follower the leader's APPENDs (1112 B on the wire each, at LOAD % of 3897000/s)
    RA=99.9
    # random: a follower's rate for every port - once the leadership leaves the client's host, the leader takes the
    # client's forwarded requests at about the same rate, so only the first leader's port is the exception
    [ $SYS = wvr ] && [ "$VICTIM" != leader ] && RA=$(python3 -c "print('%.3f' % (100 - $LOAD / 100 * ${WVR_CAP:-3897000} * 1112 * 8 / 1e9))")
    # Mu, random: a follower takes the leader's 1-KiB slot writes (1086 B on the wire) at LOAD % of 210000/s
    [ $SYS = mu ] && [ "$VICTIM" = random ] && RA=$(python3 -c "print('%.3f' % (100 - $LOAD / 100 * 210000 * 1086 * 8 / 1e9))")
    if [ -n "$TRACE" ]; then SA="--frame 1514 --trace /tmp/xt_trace.txt" SB="--frame 1514 --trace /tmp/xt_trace.txt --trace-peak"
    else SA="$COMMON" SB="$COMMON --bytes-cdf $BYTES_CDF"; fi
    on $AH "sudo -n /tmp/xburst $A_ARGS --dst-mac $VICTIM_MAC $SA --rate-gbps $RA --seconds $((SECS + 20)) --start-phc $start" > $GL/A.xburst 2>&1 &
    apid=$!
    on $BH "$B_NS /tmp/xburst $B_ARGS --dst-mac $VICTIM_MAC $SB --seconds $((SECS + 20)) --start-phc $start" > $GL/B.xburst 2>&1 &
    bpid=$!
    wait $rpid
    for h in $AH $BH; do on $h 'P=$(pgrep -x xburst); [ -n "$P" ] && sudo -n kill $P; true'; done
    wait $apid $bpid 2>/dev/null
    RUN=$(ls -td ${SSR_RESULTS:-$HOME/ssr-results}/$EXP/*_${SYS}_${PAT}_l$LOAD | head -1)
    cp $GL/A.xburst $GL/B.xburst $GL/run.out "$RUN/"
    [ -n "$TRACE" ] && cp "$TRACE" "$RUN/xt_trace.txt"
    echo "xtraffic incast into the $VICTIM's port $VICTIM_MAC (IMC'24 storage, ${TRACE:+trace $TRACE, }seed 7, 1514-B frames, 256 flows a sender):" \
         "A $AH at $RA Gb/s, B $BH the burst's queue peak from Fig. 4a ($PEAK_CDF of $QCAP B), paced; switch queues $QOS$QOS_EXTRA" \
         "(queue 0 capped at 2 MB); started at PHC $start" >> "$RUN/meta.txt"
    [ $SYS = wvr ] && { echo "phc_offset_start_card_minus_rdma_ns $OFF0"; echo "phc_offset_ssr_minus_rdma_ns $(on inet-p4lab-13 "sudo -n python3 ~/SSR/bench/scripts/phc_offset.py /dev/ptp5 /dev/ptp6")"; } >> "$RUN/meta.txt"
    tail -2 $GL/run.out | cut -c1-200
    rm -rf $GL
done
