#!/bin/bash
# sweep.sh CAPACITY_TOTAL [SECONDS] [LOAD% ...]
#
# NOPaxos over SSR's E1 load ladder (~/SSR/bench/EVALUATION.md E1):
# for each load, the replicas are restarted clean (replicas.sh start: stop,
# clear the switch's sequence register, start busy-polling with a 10 ms sync),
# then openloop_point.sh runs every client at LOAD% x CAPACITY_TOTAL / 3
# requests/s for SECONDS. CAPACITY_TOTAL is NOPaxos's own (measured) capacity in
# requests/s over the three clients, so "100 %" means at capacity, as it does
# for SSR.
#
# The run lands where SSR's E1 runs are, as one more system:
#   ~/ssr-results/e1_comparison/<YYYYmmdd_HHMMSS>_nopaxos/
#     <host>_<load>.log, sweep.tsv (SSR's columns, from the SUMMARY lines;
#     peers = the other clients' commits, so committed_rps + peers / seconds is
#     the rate the replicated log grows by, as for SSR), meta.txt
# and e1_plot.py --system SSR=ssr --system NOPaxos=nopaxos draws both.
# A request is BYTES (default 64) = BYTES/64 64-B commands: meta.txt says page
# 64 + BYTES (runs.frag_bytes = page - 64, so the throughput counts commands as
# SSR's does). TAG (default nopaxos) names the run: e1_plot.py --system NAME=TAG.
#   BYTES=1344 TAG=nopaxos_batch sweep.sh CAP   (21 commands a request, the most
#   a 1500-B MTU carries without IP fragmentation)
set -u
BYTES=${BYTES:-64}; TAG=${TAG:-nopaxos}
CAP=${1:?usage: sweep.sh CAPACITY_TOTAL [SECONDS] [LOAD% ...]}; shift
SECS=${1:-20}; [ $# -gt 0 ] && shift
LOADS=${*:-"10 20 30 40 50 60 70 80 90 99 110"}
HERE=$(cd "$(dirname "$0")" && pwd)
NB=$(realpath -m "$HERE/../../build/nopaxos")      # NOPaxos's products: bench/build/nopaxos
OUT=${SSR_RESULTS:-$HOME/ssr-results}/e1_comparison/$(date +%Y%m%d_%H%M%S)_$TAG
mkdir -p "$OUT"
HOSTS="inet-p4lab-14 inet-p4lab-gpu-01 inet-p4lab-gpu-02"
{
	echo "started  $(date -Is)"
	echo "by       $(id -un)@$(hostname)"
	echo "command  $(basename "$0") $CAP $SECS $LOADS"
	echo "system   NOPaxos (SSR bench/baselines/nopaxos), Tofino sequencer, 3 replicas fpga5/fpga7/fpga8 p1,"
	echo "         one open-loop client per replica host on p2; busy-polling replicas, 10 ms sync, forced 10 MB socket buffers"
	echo "capacity $CAP requests/s (all clients); a request is $BYTES B = $((BYTES / 64)) 64-B commands"
	echo "mode     nopaxos"
	echo "page     $((BYTES + 64))"
	echo "tree     $(git -C "$NB/NOPaxos" rev-parse --short HEAD)$(git -C "$NB/NOPaxos" diff --quiet || echo ' + uncommitted changes')"
} > "$OUT/meta.txt"
echo "run: $OUT"

tsv=$OUT/sweep.tsv
: > "$tsv"
for load in $LOADS; do
	rate=$(( CAP * load / 300 ))
	echo "== load $load %: $rate requests/s per client"
	"$HERE/replicas.sh" start > "$OUT/replicas_$load.log" 2>&1 || { echo "replicas did not start"; cat "$OUT/replicas_$load.log"; exit 1; }
	pt=$OUT/point_$load
	BYTES=$BYTES "$HERE/openloop_point.sh" "$rate" "$SECS" "$pt" | sed 's/^/   /'
	for h in $HOSTS; do mv "$pt/$h.log" "$OUT/${h}_${load}.log"; done
	rmdir "$pt"
	# sweep.tsv rows: SUMMARY fields, peers = the other clients' commits
	python3 - "$OUT" "$load" $HOSTS <<'EOF'
import sys, os
out, load, hosts = sys.argv[1], sys.argv[2], sys.argv[3:]
rows = {}
for h in hosts:
    line = [l for l in open(os.path.join(out, "%s_%s.log" % (h, load))) if l.startswith("SUMMARY ")]
    if not line:
        print("   %s: no SUMMARY" % h); continue
    rows[h] = dict(kv.split("=", 1) for kv in line[0].split()[1:])
total = sum(int(r["committed"]) for r in rows.values())
tsv = os.path.join(out, "sweep.tsv")
first = os.path.getsize(tsv) == 0
with open(tsv, "a") as f:
    for h, r in rows.items():
        r["peers"] = str(total - int(r["committed"]))
        if first:
            f.write("load_pct\thost\t" + "\t".join(r.keys()) + "\n"); first = False
        f.write(load + "\t" + h + "\t" + "\t".join(r.values()) + "\n")
EOF
done
"$HERE/replicas.sh" stop > /dev/null 2>&1
echo "done: $OUT"
