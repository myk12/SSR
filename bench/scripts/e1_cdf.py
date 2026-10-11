#!/usr/bin/env python3
"""e1_cdf.py - E1's tail: the latency distribution of every system at a few loads.

    e1_cdf.py [--system NAME=[EXP/]TAG[@STAMP] ...] [--loads 30,50,70,90] [--by load|system]
              [--ccdf] [--xmax US] [--mops] [--split | --pair]

THE CLAIM: SSR's tail is short and stays where it is as the load grows; a baseline's
tail stretches with the load. The distribution shows it whole, not three of its
quantiles: one panel a load (--by load, default: every system in each) or one
panel a system (--by system: its loads in each, light to dark), latency on a log
axis. --ccdf draws 1 - CDF on a log axis instead (the tail's decades readable).

The data are the sweeps' --hist files (<host>_<load>.hist next to the logs: the
whole 10 ns histogram of a node's own commit latency, the same definition as
e1_plot.py); a multi-proposer system's nodes are merged (every request counts
once). Latency over the histogram's range (4 ms) counts at the run's maximum.

--mops: the runs' "loads" are the cluster's throughput in Mops/s (the equal-
throughput runs, tags *_eqtp: each system offered the same absolute rate, the
sweeps' CAPACITY set so that LOAD = Mops/s); a panel is one throughput, a system
whose capacity is below it is absent there. Writes e1_ccdf_eqtp (or e1_cdf_eqtp).

--split: one figure a panel, <name>_<load> (e1_ccdf_eqtp_5, ...), figstyle SIZES["e1_cdf_one"].
--pair: the panels side by side with one legend in a row above them, <name>_<load>_<load>
(e1_ccdf_eqtp_5_60), SIZES["e1_cdf_pair"].

Writes e1_cdf.pdf / .png (or e1_ccdf) into results/e1_comparison/ (figstyle
SIZES["e1_cdf"]).
"""
import argparse, glob, os
import numpy as np
from runs import exp_dir, run_dir
import figstyle as fs

EXP = "e1_comparison"
ap = argparse.ArgumentParser()
ap.add_argument("--system", action="append", default=[], metavar="NAME=[EXP/]TAG[@STAMP]")
ap.add_argument("--loads", default="30,50,70,90")
ap.add_argument("--by", choices=("load", "system"), default="load")
ap.add_argument("--ccdf", action="store_true")
ap.add_argument("--xmax", type=float, default=None, help="latency axis limit (us)")
ap.add_argument("--mops", action="store_true", help="loads are Mops/s (equal-throughput runs)")
ap.add_argument("--split", action="store_true", help="one figure a panel")
ap.add_argument("--pair", action="store_true", help="the panels side by side, one legend in a row on top")
ap.add_argument("--legend-at", default=None, metavar="X,Y", help="the legend's lower left corner in axes fractions (where the curves leave room)")
a = ap.parse_args()
loads = [int(x) for x in a.loads.split(",")]


def read_hist(path):
    """{bin_lo_ns: count} and the overflow / maximum of one --hist file."""
    bins, over, mx = {}, 0, 0
    for line in open(path):
        if line.startswith("#"):
            f = line.split()
            if "over" in f:
                over = int(f[f.index("over") + 1])
                mx = int(f[f.index("max") + 1])
            continue
        lo, n = line.split()
        bins[int(lo)] = bins.get(int(lo), 0) + int(n)
    return bins, over, mx


def distribution(run, load):
    """Latency (us) and CDF of every request of a run's load point (nodes merged), or None."""
    files = sorted(glob.glob(os.path.join(run, "*_%d.hist" % load)))
    if not files:
        return None
    bins, over, mx = {}, 0, 0
    for f in files:
        b, o, m = read_hist(f)
        for k, v in b.items():
            bins[k] = bins.get(k, 0) + v
        over += o
        mx = max(mx, m)
    if over:
        bins[mx] = bins.get(mx, 0) + over
    xs = np.array(sorted(bins)) + 5          # the bin's centre (10 ns bins)
    c = np.cumsum([bins[k] for k in sorted(bins)])
    return xs / 1e3, c / c[-1]


systems = []
for spec in a.system or ["SSR=ssr"]:
    name, _, tag = spec.partition("=")
    tag, _, stamp = tag.partition("@")
    exp, _, tg = tag.rpartition("/")
    d = run_dir(exp or EXP, tg, stamp or None)
    print("run:", name, d)
    systems.append(dict(name=name, dir=d, dist={l: distribution(d, l) for l in loads}))

panels = loads if a.by == "load" else [s["name"] for s in systems]
shades = np.linspace(0.35, 1.0, len(loads))
name = "e1_ccdf" if a.ccdf else "e1_cdf"
if a.by == "system":
    name += "_by_system"
if a.mops:
    name += "_eqtp"


def draw(ax, key, legend_size=6, legend=True):
    if a.by == "load":
        curves = [(s["name"], s["dist"][key], s["name"], 1.0) for s in systems]
        ax.set_title(("%d Mops/s" if a.mops else "%d %% load") % key, fontsize=fs.plt.rcParams["axes.titlesize"])
    else:
        s = next(x for x in systems if x["name"] == key)
        curves = [(("%d Mops/s" if a.mops else "%d %%") % l, s["dist"][l], key, sh) for l, sh in zip(loads, shades)]
        ax.set_title(key, fontsize=fs.plt.rcParams["axes.titlesize"])
    for label, dist, sysname, shade in curves:
        if dist is None:
            continue
        x, cdf = dist
        style = fs.SYSTEMS[sysname]
        y = 1.0 - cdf + 1e-12 if a.ccdf else cdf
        ax.plot(x, y, color=style["color"], alpha=shade, linewidth=1.2,
                linestyle=style.get("linestyle", "-"), label=label)
    ax.set_xscale("log")
    if a.ccdf:
        ax.set_yscale("log")
        ax.set_ylim(1e-5, 1.2)
    else:
        ax.set_ylim(0, 1.02)
    if a.xmax:
        ax.set_xlim(right=a.xmax)
    ax.set_xlabel("Latency (µs)")
    if not legend:
        return
    if a.legend_at:
        ax.legend(loc="lower left", bbox_to_anchor=tuple(float(v) for v in a.legend_at.split(",")),
                  fontsize=legend_size - 0.5, handlelength=1.4, labelspacing=0.25, borderaxespad=0.2)
    else:
        ax.legend(loc="lower right" if not a.ccdf else "lower left", fontsize=legend_size)


if a.pair:
    fig, axes = fs.figure("e1_cdf_pair", 1, len(panels), squeeze=False, sharey=True)
    axes = axes[0]
    for ax, key in zip(axes, panels):
        draw(ax, key, legend=False)
    axes[0].set_ylabel("CCDF" if a.ccdf else "CDF")
    # every system once, in --system order, from whichever panel drew it
    seen = {}
    for ax in axes:
        for h, l in zip(*ax.get_legend_handles_labels()):
            seen.setdefault(l, h)
    order = [x["name"] for x in systems if x["name"] in seen] if a.by == "load" else list(seen)
    fig.legend([seen[l] for l in order], order, loc="upper center", ncol=len(order), bbox_to_anchor=(0.5, 1.0),
               fontsize=6, frameon=False, handlelength=1.6, columnspacing=1.0)
    out = "%s_%s" % (name, "_".join(str(k) for k in panels))
    fs.save(fig, exp_dir(EXP), out, rect=(0, 0, 1, 0.88))
    print("wrote", os.path.join(exp_dir(EXP), out + ".png"))
elif a.split:
    for key in panels:
        fig, ax = fs.figure("e1_cdf_one")
        draw(ax, key, legend_size=5)
        ax.set_ylabel("CCDF" if a.ccdf else "CDF")
        fs.save(fig, exp_dir(EXP), "%s_%s" % (name, key))
        print("wrote", os.path.join(exp_dir(EXP), "%s_%s.png" % (name, key)))
else:
    fig, axes = fs.figure("e1_cdf", 1, len(panels), squeeze=False, sharey=True, sharex=True)
    axes = axes[0]
    for ax, key in zip(axes, panels):
        draw(ax, key)
    axes[0].set_ylabel("CCDF" if a.ccdf else "CDF")
    fs.save(fig, exp_dir(EXP), name)
    print("wrote", os.path.join(exp_dir(EXP), name + ".png"))
