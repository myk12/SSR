#!/bin/bash
# measurement/path_delay/run.sh TAG SECONDS [LOAD_GBPS] - one nicmeas run on the testbed (METHOD.md).
#
#   TAG        the run's name: $SYNSUS_RESULTS/nicmeas/<stamp>_<TAG>/
#   SECONDS    how long the measured flow runs
#   LOAD_GBPS  each load card's rate of wire (100 = back to back); 0 or absent = idle (no load)
#
# Runs on replica-s4 (fpga4, the measuring card; S4 refuses ssh to itself, so its tool runs
# locally). The load cards are fpga1/2/3 on S2/S1/S3, reached by ssh; every card is ca:00.0 and
# must carry the nicmeas bitstream, and the switch must have manifest.yaml applied.
#
# Order matters: the measuring card clears its counters and prints READY, and only then do the load
# cards start (each restarts its seq at 0 when enabled; a load frame arriving before the clear would
# make the receiver count a gap). The measured flow starts DELAY_S after READY, when the load runs,
# and the measuring tool waits DRAIN_MS after its own flow stops, long enough for the load cards to
# have stopped too, before it reads the flow counters: then SENT (load_<host>.log) - ARRIVED is the
# switch's loss of that flow exactly.
set -euo pipefail

TAG=${1:?usage: run.sh TAG SECONDS [LOAD_GBPS]}
SECONDS_RUN=${2:?usage: run.sh TAG SECONDS [LOAD_GBPS]}
LOAD_GBPS=${3:-0}
LEN=${LEN:-1024}
PERIOD_NS=${PERIOD_NS:-10000}           # the measured flow: one frame every 10 us (+ jitter)
SAMPLE_LOG2=${SAMPLE_LOG2:-1}           # record every 2nd measured frame: reading ~95k records/s through BAR 2 overflows the FIFO (~3 %)
DELAY_S=${DELAY_S:-2}
DRAIN_MS=${DRAIN_MS:-3000}
BDF=${BDF:-0000:ca:00.0}
MEAS_P2_MAC=${MEAS_P2_MAC:-00:0a:35:06:50:95}   # fpga4:p2, where every flow goes
LOAD_HOSTS=(${LOAD_HOSTS:-replica-s2 replica-s1 replica-s3})

SYNSUS=$(cd "$(dirname "$0")/../.." && pwd)
BIN=$SYNSUS/build/nicmeas/bin/nicmeas
[ -x "$BIN" ] || { echo "no $BIN: make -C $SYNSUS/measurement/path_delay/host" >&2; exit 1; }
OUT=${SYNSUS_RESULTS:-$HOME/synsus-results}/nicmeas/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
{
    echo "started  $(date -Iseconds)"
    echo "by       $USER@$(hostname)"
    echo "command  run.sh $*"
    echo "meas     $(hostname) $BDF port 0 -> $MEAS_P2_MAC, len $LEN, every $PERIOD_NS ns, records 1 in 2^$SAMPLE_LOG2, $SECONDS_RUN s"
    echo "load     ${LOAD_HOSTS[*]} at $LOAD_GBPS Gb/s each (0 = idle)"
    echo "tree     $(git -C "$SYNSUS" rev-parse --short HEAD) $(git -C "$SYNSUS" status --porcelain | grep -q . && echo '+ uncommitted changes')"
} > "$OUT/meta.txt"

# the measuring card: flow 0, records to meas.csv; READY once the counters are cleared
sudo "$BIN" --bdf "$BDF" --role meas --port 0 --rx-port 1 --dst-mac "$MEAS_P2_MAC" --flow 0 --len "$LEN" \
    --period-ns "$PERIOD_NS" --jitter-ns 1000 --seconds "$SECONDS_RUN" --delay-s "$DELAY_S" \
    --drain-ms "$DRAIN_MS" --sample-log2 "$SAMPLE_LOG2" --out "$OUT/meas.csv" > "$OUT/meas.log" 2>&1 &
MEAS_PID=$!
for _ in $(seq 100); do grep -q '^READY' "$OUT/meas.log" 2>/dev/null && break; sleep 0.1; done
grep -q '^READY' "$OUT/meas.log" || { echo "the measuring tool never got READY:" >&2; cat "$OUT/meas.log" >&2; exit 1; }

# the load cards: flows 1, 2, 3, for the measured flow's whole window
PIDS=()
if [ "$LOAD_GBPS" != 0 ]; then
    k=1
    for h in "${LOAD_HOSTS[@]}"; do
        ssh "$h" sudo "$BIN" --bdf "$BDF" --role load --port 0 --dst-mac "$MEAS_P2_MAC" --flow "$k" --len "$LEN" \
            --gbps "$LOAD_GBPS" --seconds "$(echo "$DELAY_S + $SECONDS_RUN" | bc)" > "$OUT/load_$h.log" 2>&1 &
        PIDS+=($!)
        k=$((k + 1))
    done
fi

wait "$MEAS_PID"
for p in "${PIDS[@]}"; do wait "$p" || true; done
grep -h '^SUMMARY\|^FLOW' "$OUT"/*.log
echo "results in $OUT"
