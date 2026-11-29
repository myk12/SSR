#!/usr/bin/env python3
"""motiv_hopscale.py - Section 2's Fig. 5: the switch latency grows linearly with the hop count while its spread
barely grows (the author and advisor, 2026-11-16: one packet size, no size in any figure; replaces motiv_hop.py's
size-by-hop lines).

  motiv_hopscale.py CSV [--max-hops 6] [--style stack|cdf] [--name m_hop] [--exp motivation]

CSV: one vartest HOPVar run (as motiv_hopdev.py). Latency at hop k = ts_k - ts0 on the switch's one clock.
  stack  two panels on one hop axis: the median in us with its least-squares line, and the standard deviation in
         ns. Two panels, not two y axes on one: the two quantities differ by 300x, and each panel's unit says so.
  box    as stack, the lower panel a box plot of each hop's deviation from its median (quartiles; whiskers = the
         smallest and largest of all packets). On the latency's own axis a box would be 0.3 % of the range: a line.
  cdf    the CDF of the latency itself at every hop count on one us axis: evenly spaced, nearly vertical lines
         (m_hopdev is this figure's zoom). Hop colours as m_hopdev.
Writes $SYNSUS_RESULTS/<exp>/<name>.{pdf,png} and prints the per-hop table and the fit.
"""
import argparse, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import pandas as pd
import matplotlib
import figstyle as fs
from runs import RESULTS

ap = argparse.ArgumentParser()
ap.add_argument("csv")
ap.add_argument("--max-hops", type=int, default=6)
ap.add_argument("--style", choices=("stack", "box", "cdf"), default="stack")
ap.add_argument("--name", default="m_hop")
ap.add_argument("--exp", default="motivation")
a = ap.parse_args()
out = os.path.join(RESULTS, a.exp)
os.makedirs(out, exist_ok=True)

hops = list(range(1, a.max_hops + 1))
d = pd.read_csv(a.csv, usecols=["ts0"] + ["ts%d" % h for h in hops], dtype="Int64").dropna()
lat = {}
for h in hops:
    v = (d["ts%d" % h] - d["ts0"]).to_numpy(np.int64)
    lat[h] = v[(d["ts0"] != 0).to_numpy() & (v > 0)]
med = np.array([np.median(lat[h]) for h in hops])
sd = np.array([lat[h].std() for h in hops])
slope, icpt = np.polyfit(hops, med, 1)
r2 = 1 - np.sum((med - (slope * np.array(hops) + icpt)) ** 2) / np.sum((med - med.mean()) ** 2)
print("hop\tmedian_ns\tsd_ns\tmin\tmax")
for h, m, s in zip(hops, med, sd):
    print("%d\t%.0f\t%.1f\t%d\t%d" % (h, m, s, lat[h].min(), lat[h].max()))
print("fit: %.0f ns/hop, intercept %.0f ns, R^2 %.6f; largest residual %.0f ns" %
      (slope, icpt, r2, np.abs(med - (slope * np.array(hops) + icpt)).max()))

blue = fs.SLOTS[0]
if a.style in ("stack", "box"):
    fig, (top, bot) = fs.figure("m_hop", 2, 1, sharex=True, gridspec_kw=dict(height_ratios=[3, 2]))
    xs = np.array([0.6, a.max_hops + 0.4])
    top.plot(xs, (slope * xs + icpt) / 1e3, color=blue, lw=0.7, alpha=0.45, zorder=1)
    top.plot(hops, med / 1e3, color=blue, marker="o", ms=2.6, lw=0, zorder=2)
    top.set_ylabel("Median\n(µs)", fontsize=6.5)
    top.set_ylim(0, med.max() / 1e3 * 1.15)
    top.text(0.05, 0.86, "%.2f µs per hop" % (slope / 1e3), transform=top.transAxes, fontsize=5.5, va="top")
    if a.style == "stack":
        bot.plot(hops, sd, color=blue, marker="o", ms=2.6, lw=0.7)
        bot.set_ylabel("Std. dev.\n(ns)", fontsize=6.5)
        bot.set_ylim(0, 40)
        bot.set_yticks([0, 20, 40])
    else:
        # the deviation from each hop's median: box = quartiles, whiskers = the smallest and largest of all packets
        bot.boxplot([lat[h] - m for h, m in zip(hops, med)], positions=hops, widths=0.5, whis=(0, 100),
                    showfliers=False, patch_artist=True, manage_ticks=False,
                    boxprops=dict(facecolor=blue, edgecolor=blue, alpha=0.35, lw=0.6),
                    medianprops=dict(color=blue, lw=0.9), whiskerprops=dict(color=blue, lw=0.6),
                    capprops=dict(color=blue, lw=0.6))
        bot.set_ylabel("Deviation\n(ns)", fontsize=6.5)
        bot.set_ylim(-150, 150)
        bot.set_yticks([-100, 0, 100])
    bot.set_xlabel("Hop count")
    bot.set_xticks(hops)
    bot.set_xlim(xs[0], xs[1])
    fig.align_ylabels([top, bot])
    fig.set_layout_engine("tight", pad=0.3, h_pad=0.4)
else:
    fig, ax = fs.figure("m_hop")
    cmap = matplotlib.colormaps["Blues"]
    for i, h in enumerate(hops):
        v = np.sort(lat[h]) / 1e3
        color = cmap(0.35 + 0.65 * i / max(1, len(hops) - 1))
        ax.plot(v, np.arange(1, len(v) + 1) / len(v), color=color, lw=0.9, drawstyle="steps-post")
        ax.text(med[i] / 1e3, 1.06, "%d" % h, ha="center", va="bottom", fontsize=5)   # ink, not the curve's
        # colour: the light end of the ramp is too faint for text
    ax.text(med[0] / 1e3 - 0.45, 1.06, "Hops", ha="right", va="bottom", fontsize=5)
    ax.set_xlabel("Switch latency (µs)")
    ax.set_ylabel("CDF")
    ax.set_ylim(0, 1.22)
    ax.set_yticks([0, 0.5, 1])
    ax.set_yticklabels(["0", "0.5", "1"])
    ax.set_xlim(0, med.max() / 1e3 * 1.08)
fs.save(fig, out, a.name)
print("wrote", os.path.join(out, a.name + ".png"))
