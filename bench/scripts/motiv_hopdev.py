#!/usr/bin/env python3
"""motiv_hopdev.py - Section 2's switch-fabric latency deviation as CDFs, one quarter-width panel (Fig. 4).

  motiv_hopdev.py CSV [CSV ...] [--hop 1] [--name m_hopdev] [--exp motivation]      one curve a packet size, one hop
  motiv_hopdev.py CSV --hops 1 2 3 4 5 6 7                                           one curve a hop count, one size

Each CSV is one vartest HOPVar run (testbed-fabric experiments/vartest results/hopvar/hopvar_pktsize_<S>B.csv, 1 M packets
sent every 1 us, ts0 at the first switch ingress and ts1..ts7 after each traversal, all on the switch's one clock, so
no clock offset enters). Latency at hop k = ts_k - ts0; its deviation = latency - the median of that curve.
The median, not the mean, so that a curve crosses 0.5 at 0 whatever its tail does.
By size (the author, 2026-11-15): the packet size sets the median (store-and-forward), not the spread.
By hop (the author, 2026-11-16: the paper's figure, 1024 B at 1-7 hops): how the spread grows along a path. The hop
count is an ordered quantity, so the curves take one hue from light to dark, not the categorical slots.
Writes $SYNSUS_RESULTS/<exp>/<name>.{pdf,png} and <name>_table.tsv.
"""
import argparse, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import pandas as pd
import matplotlib
import figstyle as fs
from runs import RESULTS

ap = argparse.ArgumentParser()
ap.add_argument("csvs", nargs="+")
ap.add_argument("--hop", type=int, default=1)
ap.add_argument("--hops", type=int, nargs="+", help="one curve a hop count (one CSV); overrides --hop")
ap.add_argument("--xlim", type=float, nargs=2)
ap.add_argument("--xticks", type=float, nargs="+", help="tick positions (the paper's 1400-B figure: --xlim -120 110 --xticks -80 0 80)")
ap.add_argument("--name", default="m_hopdev")
ap.add_argument("--exp", default="motivation")
ap.add_argument("--box", type=float, nargs=4, default=[0.249, 0.297, 0.978, 0.964],
                help="the axes in figure fractions (x0 y0 x1 y1); default = Fig. 2's old frame (m_ptp_incast with its "
                     "legend inside), so the neighbours' frames match")
a = ap.parse_args()
out = os.path.join(RESULTS, a.exp)
os.makedirs(out, exist_ok=True)


def size_of(path):
    return int(re.search(r"(\d+)B", path).group(1))


def deviations(d, hop):
    v = (d["ts%d" % hop] - d["ts0"]).to_numpy(np.int64)
    v = v[(d["ts0"] != 0).to_numpy() & (v > 0)]
    med = np.median(v)
    return v, med, np.sort(v - med)


fig, ax = fs.figure(a.name)
rows = []
if a.hops:
    if len(a.csvs) != 1:
        sys.exit("--hops takes one CSV")
    size = size_of(a.csvs[0])
    d = pd.read_csv(a.csvs[0], usecols=["ts0"] + ["ts%d" % h for h in a.hops], dtype="Int64").dropna()
    cmap = matplotlib.colormaps["Blues"]
    for i, hop in enumerate(a.hops):
        v, med, dev = deviations(d, hop)
        # light (few hops) to dark (many); the ramp starts at 0.35 so the lightest curve still reads on white
        color = cmap(0.35 + 0.65 * i / max(1, len(a.hops) - 1))
        ax.plot(dev, np.arange(1, len(dev) + 1) / len(dev), color=color, lw=0.9, drawstyle="steps-post",
                label="%d hop%s" % (hop, "" if hop == 1 else "s"))
        q = np.percentile(dev, [0.01, 1, 99, 99.99])
        rows.append((size, hop, len(v), med, v.std(), *q, dev[0], dev[-1]))
    # lower right: the curves leave that corner free (the upper left holds the low hop counts' left tails)
    leg = dict(title="Hops", ncol=2, columnspacing=0.8, loc="lower right")
else:
    for i, path in enumerate(sorted(a.csvs, key=size_of)):
        size = size_of(path)
        d = pd.read_csv(path, usecols=["ts0", "ts%d" % a.hop], dtype="Int64").dropna()
        v, med, dev = deviations(d, a.hop)
        ax.plot(dev, np.arange(1, len(dev) + 1) / len(dev), color=fs.SLOTS[i], lw=0.9, drawstyle="steps-post",
                label="%d B" % size)
        q = np.percentile(dev, [0.01, 1, 99, 99.99])
        rows.append((size, a.hop, len(v), med, v.std(), *q, dev[0], dev[-1]))
    leg = {}
ax.set_xlabel("Deviation from median (ns)")
ax.set_ylabel("CDF")
ax.set_ylim(0, 1.02)
if a.xlim:
    ax.set_xlim(*a.xlim)
elif not a.hops:
    ax.set_xlim(-60, 50)
    ax.set_xticks([-40, 0, 40])        # a tick at the right edge (50) is cut off by the figure's border
if a.xticks:
    ax.set_xticks(a.xticks)
ax.set_yticks([0, 0.5, 1])
ax.set_yticklabels(["0", "0.5", "1"])   # "0.0" / "1.0" widened the tick column and pushed the frame right
if a.hops:   # 2026-11-23 (the author): the legend above the axes in two rows, the axes' top where Fig. 2's is (rect 0.83)
    h, l = ax.get_legend_handles_labels()
    fig.legend(h, l, loc="upper center", ncol=3, fontsize=5, frameon=False, handlelength=1.2, handletextpad=0.3,
               columnspacing=0.6, labelspacing=0.15, borderaxespad=0.1)
    fs.save(fig, out, a.name, rect=(0, 0, 1, 1 - 0.22 / fig.get_figheight()), center_legend=True)   # two legend rows = 0.22 in
else:
    ax.legend(**{**dict(loc="upper left", fontsize=5, title_fontsize=5, frameon=False, handlelength=1.4,
                        borderaxespad=0.2, labelspacing=0.25), **leg})
    fs.save(fig, out, a.name, box=a.box)
with open(os.path.join(out, a.name + "_table.tsv"), "w") as f:
    f.write("size_B\thop\tn\tmedian_ns\tsd_ns\tp0.01\tp1\tp99\tp99.99\tmin\tmax\n")
    for r in rows:
        f.write("%d\t%d\t%d" % r[:3] + "".join("\t%.1f" % x for x in r[3:]) + "\n")
print(open(os.path.join(out, a.name + "_table.tsv")).read())
print("wrote", os.path.join(out, a.name + ".png"))
