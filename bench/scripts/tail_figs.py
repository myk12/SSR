#!/usr/bin/env python3
"""tail_figs.py - the comparison's tail figures (2026-10-15, the author: instead of a CCDF at one load, which
compares systems at very different throughputs).

  e1_slo_bar   for each p99.99 target (<= T us), the highest throughput a system reached with its p99.99
               within it, one bar a system with its value above it, on a linear axis. Only load
               points without overload count (10 .. 95 %; 110 % rejects ~9 % and is left out); a system whose
               p99.99 never meets a target has no bar there.
  e1_tail_load p50 / p99 / p99.9 / p99.99 / max (one panel each) at 10, 30, 70, 90 % and full load (the 110 %
               point), one line a system, on a linear latency axis shared by the panels and cut at --load-ymax
               (default 1000 us; the values above it are written under the top edge); --load-ylog: log. A point a system could not run at (SW-Synsus halts from 80 %) is left out.

Percentiles come from the runs' whole histograms (<host>_<load>.hist, 10 ns bins), all nodes' requests
together; the max is the largest of any node. Throughput: the nodes' committed requests x 15 commands.

    tail_figs.py [--system NAME=[EXP/]TAG ...] [--skip NAME:LOAD ...] [--targets 12,15,20,25,50]

Writes both figures and tail_figs.tsv into results/e1_comparison/.
"""
import argparse, csv, glob, os
import numpy as np
from runs import exp_dir, run_dir
import figstyle as fs

DEFAULT = ["Synsus (2 µs, D=3)=e1_configs/s_r2000d2x32_irq", "Synsus (8 µs, D=2)=e1_configs/s_r8000d1x2932_irq",
           "Waverunner=wvr_e1_long", "Mu=mu_e1", "scarHW=scarhw_e1", "scarHW-P=scarhw_p4_e1", "NOPaxos=nopaxos_e1"]
# SW-Synsus left out (the author, 2026-10-15: at ~300-400 us everywhere and halting from 80 % it says nothing here);
# --system SW-Synsus=swsynsus_e1 brings it back
ap = argparse.ArgumentParser()
ap.add_argument("--system", action="append", default=[])
# Waverunner is wvr_e1_long: its hardware path without the control plane (wvr-bench), the best case Waverunner
# can reach (the author, 2026-10-17). With its control plane in the loop (wvr_raft_e1, bench/wvr_raft.c, the copy into
# the software log off the consumer's path) it is 0.2-0.5 us slower at the median, its p99.99 1-3 us longer to 80 %,
# p99 20 vs 14 us at 90 %, and at 110 % it commits the hardware's 3.91 M requests/s with its producer 81 s behind.
# NOPaxos:110: the replicas stopped committing ~6.5 s into the 20-s point (a replica crashed in a view change,
# HandleStartView), the point measures the stall, not the system at full load (2026-10-15)
ap.add_argument("--skip", action="append", default=["SW-Synsus:50", "SW-Synsus:80", "SW-Synsus:90", "SW-Synsus:95", "SW-Synsus:110", "NOPaxos:110",
                                                     ],
                metavar="NAME:LOAD", help="points a system did not complete (halted)")
ap.add_argument("--targets", default="12,15,20,25,50", help="latency targets in us; inf = unbounded")
ap.add_argument("--loads", default="10,20,30,40,50,60,70,80,90,95,110",
                help="the load points read (2026-11-01, the author: 10,30,50,70,90,95 from now on)")
ap.add_argument("--bar-log", action="store_true", help="e1_slo_bar: log throughput axis and no numbers on the bars "
                "(2026-10-24, the author: the baselines' bars readable without them)")
ap.add_argument("--label-only", default="", help="e1_slo_bar: numbers only on the bars of the systems whose name starts "
                "with one of these (comma-separated; with --bar-log, e.g. Synsus,Waverunner)")
ap.add_argument("--label-below", type=float, help="e1_slo_bar: numbers only on bars below this many Mops/s (the ones "
                "too short to read on the linear axis; 2026-10-24, the author: 1)")
ap.add_argument("--label-rotate", type=float, default=0, help="e1_slo_bar: the numbers' angle (90: upright, one a bar, "
                "no overlap between neighbours)")
ap.add_argument("--legend-rows", type=int, help="e1_slo_bar: the legend in this many rows")
ap.add_argument("--pct", choices=("p999", "p9999"), default="p9999",
                help="e1_slo_bar: the percentile the target bounds (2026-10-24, the author: p999 at 10 / 20 / 50 / 100 us)")
ap.add_argument("--host", action="append", default=[], metavar="NAME:HOST",
                help="that system's percentiles from HOST's histogram alone (Synsus on S2, where Waverunner's leader is); "
                     "its throughput stays the cluster's")
ap.add_argument("--load-ylog", action="store_true", help="e1_tail_load: log latency axis (default linear, the author 2026-10-15)")
ap.add_argument("--load-ymax", type=float, default=1000,
                help="e1_tail_load, linear: the latency axis stops here; a point above it is marked at the top edge "
                     "with its value (default 1000 us, the author)")
a = ap.parse_args()
QS = (.5, .99, .999, .9999)


def stats(d, load, host="*"):
    """(p50, p99, p99.9, p99.99, max) in us of every node's histogram of the load point, or None."""
    bins, over, mx = {}, 0, 0
    files = glob.glob(os.path.join(d, "%s_%d.hist" % (host, load)))
    if not files:
        return None
    for f in files:
        for line in open(f):
            if line.startswith("# over"):
                w = line.split()
                over, mx = over + int(w[2]), max(mx, int(w[4]))
                continue
            if line.startswith("#") or not line.strip():
                continue
            lo, c = line.split()
            bins[int(lo)] = bins.get(int(lo), 0) + int(c)
    ks = np.array(sorted(bins))
    cum = np.cumsum([bins[k] for k in ks])
    n = cum[-1] + over
    out = [(ks[min(np.searchsorted(cum, q * n), len(ks) - 1)] + 5) / 1e3 for q in QS]
    return out + [max(mx, ks[-1] + 10) / 1e3]


def mops(d, load):
    rows = [r for r in csv.DictReader(open(os.path.join(d, "sweep.tsv")), delimiter="\t") if int(r["load_pct"]) == load]
    return sum(float(r["committed_rps"]) for r in rows) * 15 / 1e6


systems = []
for spec in a.system or DEFAULT:
    name, _, tag = spec.rpartition("=")
    exp, _, tg = tag.rpartition("/")
    d = run_dir(exp or "e1_comparison", tg)
    skip = {int(x.rpartition(":")[2]) for x in a.skip if x.rpartition(":")[0] == name}
    pts = {}
    for load in [int(x) for x in a.loads.split(",")]:
        st = None if load in skip else stats(d, load, dict(h.rsplit(":", 1) for h in a.host).get(name, "*"))
        if st:
            pts[load] = (mops(d, load), st)
    systems.append(dict(name=name, dir=d, pts=pts))
    print("%-16s %s" % (name, os.path.basename(d)))
out = exp_dir("e1_comparison")
synsus = [s for s in systems if s["name"].startswith("Synsus")]
base = [s for s in systems if not s["name"].startswith("Synsus")]

# ---- e1_slo_bar
targets = [float(t) for t in a.targets.split(",")]
PI = {"p999": 2, "p9999": 3}[a.pct]           # index into stats(): p50 p99 p99.9 p99.99 max
PNAME = {"p999": "P99.9", "p9999": "P99.99"}[a.pct]
best = lambda s, t: max([m for l, (m, st) in s["pts"].items() if l <= 95 and st[PI] <= t] or [0.0])
shown = systems                      # every system keeps its slot and its legend entry, with or without a bar (2026-10-24)
fig, ax = fs.figure("e1_slo_bar")
w = 0.9 / len(shown)                 # wide bars: the numbers above them are about as wide
for i, s in enumerate(shown):
    st = fs.SYSTEMS[s["name"]]
    ys = [best(s, t) for t in targets]
    xs = [g + (i - (len(shown) - 1) / 2) * w for g in range(len(targets))]
    # a system that meets no target keeps its legend entry, named with the reason (no empty bar container: those
    # leave no legend handle)
    lab = s["name"] if any(ys) else "%s (%s > %g µs)" % (s["name"], PNAME.lower(), targets[-1])
    ax.bar([x for x, y in zip(xs, ys) if y > 0] or [xs[0]], [y for y in ys if y > 0] or [0], width=w * 0.92,
           color=st["color"], hatch="////" if st.get("linestyle") else None, edgecolor="white", linewidth=0.3, label=lab)
top = max(best(s, t) for s in systems for t in targets)
if a.bar_log:
    low = min(best(s, t) for s in systems for t in targets if best(s, t) > 0)
    ax.set_yscale("log")
    ax.set_ylim(low / 2, top * 5)       # room above the tallest bars for their numbers (two rows where they collide)
    import math
    ax.set_yticks([10.0 ** k for k in range(math.floor(math.log10(low / 2)) + 1, math.ceil(math.log10(top * 2)))])
else:
    ax.set_ylim(0, top * 1.3)   # 1.2 until 2026-11-23: the upright numbers at print size (7 pt) need the room
    from matplotlib.ticker import MultipleLocator
    ax.yaxis.set_major_locator(MultipleLocator(100))   # 0, 100, 200, 300 (auto gave only 0 and 200)
# every bar's value above it, in its system's colour (the author, 2026-10-15: no ratios, horizontal numbers; on the
# linear axis the baselines' small bars would otherwise be slivers without a readable height). A number is wider
# than its bar: where two neighbours' numbers would overlap, the right one goes up above the left one.
labels = {}
only = tuple(x for x in a.label_only.split(",") if x)
for i, s in enumerate(shown):
    if (a.bar_log and not only) or (only and not s["name"].startswith(only)):
        continue
    for g, t in enumerate(targets):
        y = best(s, t)
        if y > 0 and (a.label_below is None or y < a.label_below):
            yt = y
            if a.label_rotate:      # upright: start above the taller of the two neighbouring bars, so the text is
                                    # wider than its own bar without running into a neighbour
                # (only the short neighbours: beside a tall one the text fits in its own slot)
                yt = max([y] + [best(shown[j], t) for j in (i - 1, i + 1) if 0 <= j < len(shown) and best(shown[j], t) < 0.2 * top])
            labels.setdefault(g, []).append(ax.text(g + (i - (len(shown) - 1) / 2) * w, yt * 1.12 if a.bar_log else yt + 0.015 * top,
                                                    "%.1f" % y if y < 10 else "%.0f" % y, ha="center", va="bottom",
                                                    fontsize=4.5, rotation=a.label_rotate, color=fs.SYSTEMS[s["name"]]["color"], gid="dense"))
fig.canvas.draw()
inv = ax.transData.inverted()
for ts in (labels.values() if not a.label_rotate else []):     # upright numbers sit one a bar: no stacking
    for prev, cur in zip(ts, ts[1:]):
        bp, bc = prev.get_window_extent().expanded(1.1, 1.05), cur.get_window_extent()
        if bc.x0 < bp.x1 and bc.y0 < bp.y1 and bc.y1 > bp.y0:
            x, y = cur.get_position()
            cur.set_y(y + inv.transform((0, bp.y1))[1] - inv.transform((0, bc.y0))[1])
ax.set_xticks(range(len(targets)))
# inf: no target, the system's highest unsaturated throughput (2026-11-02, the author: every baseline gets a bar)
ax.set_xticklabels(["unbounded" if t == float("inf") else "≤ %g ms" % (t / 1000) if t >= 1000 else "≤ %g µs" % t
                    for t in targets])
ax.set_xlabel(PNAME + " latency target")
ax.set_ylabel("Throughput (Mops/s)")
h, l = ax.get_legend_handles_labels()
ncol = len(l) if fig.get_figwidth() > 4 else 3        # one row at page width, three columns at one column
if a.legend_rows:
    ncol = -(-len(l) // a.legend_rows)
fig.legend(h, l, loc="upper center", ncol=ncol, fontsize=6, bbox_to_anchor=(0.5, 1.0), handlelength=1.5, columnspacing=0.8)
rows = -(-len(l) // ncol)
fs.save(fig, out, "e1_slo_bar", rect=(0, 0, 1, 1 - (0.02 + 0.15 * rows) / fig.get_figheight()), center_legend=True)   # 0.12 in a row before the print-size text

# ---- e1_tail_load
LOADS = (10, 30, 70, 90, 110)
PANELS = (("P50", 0), ("P99", 1), ("P99.9", 2), ("P99.99", 3), ("Max", 4))   # index into stats(): p50 p99 p99.9 p99.99 max
fig, axes = fs.figure("e1_tail_load", 1, len(PANELS), sharey=True)
for ax, (nm, k) in zip(axes, PANELS):
    for s in systems:
        xs = [i for i, l in enumerate(LOADS) if l in s["pts"]]
        ys = [s["pts"][LOADS[i]][1][k] for i in xs]
        fs.line(ax, xs, ys, s["name"], "mean", label=s["name"])
    if a.load_ylog:
        ax.set_yscale("log")
    else:
        # points above the cut: a triangle in the system's colour on the top edge, and their values
        # stacked under it (largest first), the lines themselves run off the top
        ax.set_ylim(0, a.load_ymax)
        above = {}
        for s in systems:
            for i, l in enumerate(LOADS):
                if l in s["pts"] and s["pts"][l][1][k] > a.load_ymax:
                    above.setdefault(i, []).append((s["pts"][l][1][k], fs.SYSTEMS[s["name"]]["color"]))
        step = 0.075 * a.load_ymax
        for i, vs in above.items():
            vs = sorted(vs, reverse=True)
            # the label column starts under the top edge, or under an in-range point it would cover
            inrange = [s["pts"][LOADS[i]][1][k] for s in systems if LOADS[i] in s["pts"]
                       and s["pts"][LOADS[i]][1][k] <= a.load_ymax]
            y0 = 0.93 * a.load_ymax
            hit = [v for v in inrange if y0 - len(vs) * step - 0.03 * a.load_ymax < v]
            if hit:
                y0 = min(hit) - 0.06 * a.load_ymax
            for j, (v, c) in enumerate(vs):
                dx = (j - (len(vs) - 1) / 2) * 0.13          # the triangles side by side on the top edge
                ax.plot([i + dx], [a.load_ymax], marker="^", color=c, markersize=3.5, clip_on=False, zorder=5)
                ax.text(i, y0 - j * step, "%.0f" % v, color=c, ha="center", va="top", fontsize=5.5)
        ax.set_xlim(-0.45, len(LOADS) - 0.55)
    ax.set_title(nm, fontsize=fs.plt.rcParams["axes.titlesize"], pad=3)
    ax.set_xticks(range(len(LOADS)))
    ax.set_xticklabels(["10%", "30%", "70%", "90%", "full"])
    ax.set_xlabel("Load")
axes[0].set_ylabel("Latency (µs)")
h, l = axes[0].get_legend_handles_labels()
fig.legend(h, l, loc="upper center", ncol=len(l), fontsize=6, bbox_to_anchor=(0.5, 1.0), handlelength=1.8)
fs.save(fig, out, "e1_tail_load", rect=(0, 0, 1, 1 - 0.16 / fig.get_figheight()))

with open(os.path.join(out, "tail_figs.tsv"), "w") as f:
    f.write("system\tload_pct\tMops_s\tp50_us\tp99_us\tp999_us\tp9999_us\tmax_us\trun\n")
    for s in systems:
        for l, (m, st) in sorted(s["pts"].items()):
            f.write("%s\t%d\t%.2f\t%s\t%s\n" % (s["name"], l, m, "\t".join("%.2f" % v for v in st), os.path.basename(s["dir"])))
    f.write("# throughput under a " + PNAME.lower() + " target (load points 10-95 %%)\n# target_us\t%s\n" % "\t".join(s["name"] for s in systems))
    for t in targets:
        f.write("# %g\t%s\n" % (t, "\t".join("%.1f" % best(s, t) for s in systems)))
print("wrote", os.path.join(out, "e1_slo_bar.png"), os.path.join(out, "e1_tail_load.png"))
