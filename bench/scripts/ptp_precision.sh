#!/bin/bash
# ptp_precision.sh TAG [SECONDS] [HZ]: every node's PTP offset from the grandmaster, sampled at HZ for SECONDS
# (ptp_sample.py on each host of $SYNSUS_MANIFEST's cluster, all started together), into
# $SYNSUS_RESULTS (default ~/synsus-results)/s0_ptp/<stamp>_TAG/<host>.csv. The cluster must be up (synsustb up):
# the samples come from the ptp4l synsusd runs on each FPGA's control port. Plot: s0_ptp_plot.py RUN_DIR.
# SAMPLE_ARGS: more ptp_sample.py options, e.g. "--phc auto" (each sample stamped with the card's PHC).
set -u
TAG=${1:?usage: ptp_precision.sh TAG [SECONDS] [HZ]}
SECS=${2:-1800}; HZ=${3:-16}
CFG=${SYNSUS_CFG:-$HOME/Synsus/bench/cfg/synsus5.cfg}
OUT=${SYNSUS_RESULTS:-$HOME/synsus-results}/s0_ptp/$(date +%Y%m%d_%H%M%S)_$TAG
HOSTS=$(python3 - "$CFG" <<'PY'
import sys, re
s = open(sys.argv[1]).read()
for m in re.finditer(r"^\[node(\d+)\](.*?)(?=^\[|\Z)", s, re.M | re.S):
    h = re.search(r"^host\s*=\s*(\S+)", m.group(2), re.M)
    print(m.group(1), h.group(1) if h else "")
PY
)
mkdir -p "$OUT"
ME=$(hostname)
on() { if [ "$1" = "$ME" ]; then bash -c "$2"; else ssh -n -o BatchMode=yes "$1" "$2"; fi; }
{ echo "started $(date -Is)"; echo "cfg $CFG"; echo "manifest ${SYNSUS_MANIFEST:-}"; echo "seconds $SECS hz $HZ"; echo "nodes"; echo "$HOSTS"; } > "$OUT/meta.txt"
pids=()
while read -r id h; do
	[ -z "$h" ] && continue
	on "$h" "sudo -n python3 $HOME/Synsus/bench/scripts/ptp_sample.py /var/tmp/\$USER/ptp_sample.csv $SECS --hz $HZ ${SAMPLE_ARGS:-}" &
	pids+=($!)
done <<< "$HOSTS"
wait "${pids[@]}"
while read -r id h; do
	[ -z "$h" ] && continue
	on "$h" "cat /var/tmp/\$USER/ptp_sample.csv; sudo -n rm -f /var/tmp/\$USER/ptp_sample.csv" > "$OUT/node${id}_${h}.csv"
	echo "  node$id $h: $(grep -vc '^#' "$OUT/node${id}_${h}.csv") samples"
done <<< "$HOSTS"
echo "done: $OUT"
