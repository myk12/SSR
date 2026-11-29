#!/usr/bin/env python3
"""motiv_hop.py - Section 2's switch-fabric latency against hop count, one quarter-width panel.

  motiv_hop.py CSV [CSV ...] [--name m_hop] [--exp motivation]

Each CSV is one vartest HOPVar run (testbed-fabric experiments/vartest results/hopvar/hopvar_pktsize_<S>B.csv: per packet
ts0 at the first switch ingress and ts1..ts9 after each traversal). Latency at hop k = ts_k - ts0, as in
plot_apsys_hopvar.py. One line a packet size: the mean at every hop, with the linear fit's slope in the legend; the
spread (max - min at each hop) goes to the table, it is ~100-250 ns and invisible at this scale.
Writes $SYNSUS_RESULTS/<exp>/<name>.{pdf,png} and <name>_table.tsv.
"""
import argparse, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import pandas as pd
import figstyle as fs
from runs import RESULTS

ap = argparse.ArgumentParser()
ap.add_argument("csvs", nargs="+")
ap.add_argument("--name", default="m_hop")
ap.add_argument("--exp", default="motivation")
ap.add_argument("--max-hops", type=int, default=9, help="plot hops 1..N (the paper's row: 6, as m_hopdev)")
ap.add_argument("--box", type=float, nargs=4, default=None,
                help="the axes in figure fractions (x0 y0 x1 y1), e.g. Fig. 2's 0.249 0.297 0.978 0.964 so the "
                     "neighbours' frames match (2026-11-15)")
a = ap.parse_args()
out = os.path.join(RESULTS, a.exp)
os.makedirs(out, exist_ok=True)

fig, ax = fs.figure(a.name)
rows = []
for i, path in enumerate(sorted(a.csvs, key=lambda p: int(re.search(r"(\d+)B", p).group(1)))):
    size = int(re.search(r"(\d+)B", path).group(1))
    d = pd.read_csv(path)
    d = d[d["ts0"].notna() & (d["ts0"] != 0)]
    hops, means = [], []
    for k in range(1, a.max_hops + 1):
        c = "ts%d" % k
        if c not in d:
            continue
        v = (d[c] - d["ts0"]).dropna()
        v = v[v > 0].to_numpy()
        if not len(v):
            continue
        hops.append(k); means.append(v.mean())
        rows.append((size, k, len(v), v.mean(), v.min(), np.percentile(v, 99.99), v.max()))
    hops, means = np.array(hops), np.array(means)
    slope, icpt = np.polyfit(hops, means, 1)
    r2 = 1 - np.sum((means - (slope * hops + icpt)) ** 2) / np.sum((means - means.mean()) ** 2)
    ax.plot(hops, means / 1e3, color=fs.SLOTS[i], marker=fs.VARIANT_MARKERS[i], ms=2.5, lw=0.9,
            label="%d B" % size)
    print("%5d B: slope %.0f ns/hop, intercept %.0f ns, R^2 %.5f" % (size, slope, icpt, r2))
ax.set_xlabel("Hop count")
ax.set_ylabel("Latency (µs)")   # the mean; "Mean latency" is longer than a 1.3-in axis
ax.set_xticks(range(1, int(max(r[1] for r in rows)) + 1))
ax.legend(loc="upper left", fontsize=5, frameon=False, handlelength=1.4, borderaxespad=0.2)
fs.save(fig, out, a.name, rect=(0.05, 0, 1, 1), box=a.box)   # tight_layout left the y label 4 px outside the figure
with open(os.path.join(out, a.name + "_table.tsv"), "w") as f:
    f.write("size_B\thop\tn\tmean_ns\tmin_ns\tp9999_ns\tmax_ns\n")
    for r in rows:
        f.write("%d\t%d\t%d" % r[:3] + "".join("\t%.0f" % x for x in r[3:]) + "\n")
print("wrote", os.path.join(out, a.name + ".png"))
