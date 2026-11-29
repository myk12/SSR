#!/usr/bin/env python3
"""scal_lat_table.py - the appendix's scalability latency table (2026-11-28): Synsus's commit latency
for N = 3..6 at the same fraction of each N's own capacity, from the runs Fig. e1-scal plots.

    scal_lat_table.py [--exp e6_scal_cmp] [--tag synsus] [--loads 10 50 90 95] [--out PAPER_TABLE]

Replaces scal_plot.py's e4_scal_latency table (the 2026-10-13 rev107p runs at the same load PER
REPLICA, 5..25 Mops/s: at 30 N = 6 already queued, so that table only covered the bottom of N = 3's
range, and it came from other runs than the figure). Each cell: the mean over the nodes of their
mean latency, and the worst node's p99 (us). The newest <stamp>_<tag>_nN run of each N is used.
"""
import argparse, csv, os, re
from runs import exp_dir

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e6_scal_cmp")
ap.add_argument("--tag", default="synsus")
ap.add_argument("--loads", type=int, nargs="+", default=[10, 50, 90, 95])
ap.add_argument("--out", default=os.path.expanduser("~/Synsus/paper/tables/e4_scal_latency.tex"))
a = ap.parse_args()

out = exp_dir(a.exp)
runs = {}
for r in sorted(os.listdir(out)):
    m = re.fullmatch(r"\d{8}_\d{6}_%s_n(\d+)" % re.escape(a.tag), r)
    if m:
        runs[int(m.group(1))] = os.path.join(out, r)      # sorted by stamp: the newest wins
ns = sorted(runs)
lat = {}
for n in ns:
    print("N=%d: %s" % (n, runs[n]))
    for r in csv.DictReader(open(os.path.join(runs[n], "sweep.tsv")), delimiter="\t"):
        lat.setdefault((n, int(r["load_pct"])), []).append((float(r["lat_mean"]), float(r["lat_p99"])))

with open(a.out, "w") as f:
    f.write("%% scal_lat_table.py: %s\n" % " ".join(os.path.basename(runs[n]) for n in ns))
    f.write("\\begin{tabular}{c%s}\n\\toprule\n" % ("rr" * len(ns)))
    f.write("Load & " + " & ".join("\\multicolumn{2}{c}{$N=%d$}" % n for n in ns) + " \\\\\n")
    f.write(" ".join("\\cmidrule(lr){%d-%d}" % (2 + 2 * i, 3 + 2 * i) for i in range(len(ns))) + "\n")
    f.write("(\\%) & " + " & ".join("Mean & P99" for _ in ns) + " \\\\\n\\midrule\n")
    for load in a.loads:
        cells = []
        for n in ns:
            v = lat.get((n, load))
            cells += ["%.1f" % (sum(m for m, _ in v) / len(v)), "%.1f" % max(p for _, p in v)] if v else ["--", "--"]
        f.write("%d & %s \\\\\n" % (load, " & ".join(cells)))
    f.write("\\bottomrule\n\\end{tabular}\n")
print(open(a.out).read())
