#!/usr/bin/env python3
"""scal_ratio_plot.py - Synsus's peak throughput over Waverunner's against the number of replicas N (2026-10-24, the
author: the scalability result as one ratio). The dashed line is the ratio of the two port bounds under unicast,
N B/(N-1) for Synsus (every replica's receive port takes the other N-1 replicas' share) over B/(N-1) for Waverunner (the
leader's send port carries N-1 copies of every entry): exactly N. The measured ratio lies above it because Synsus runs at
88-92 % of its bound and Waverunner at less of its own.

    scal_ratio_plot.py [--exp e6_scal_cmp] [--name e6_scal_ratio]

Reads results/EXP/e6_scal_cmp.tsv (scal_cmp_plot.py: each system's peak a run) and writes NAME.{pdf,png} there.
"""
import argparse, csv, os
from runs import exp_dir
import figstyle as fs

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e6_scal_cmp")
ap.add_argument("--name", default="e6_scal_ratio")
ap.add_argument("--bars", action="store_true", help="grouped bars of both peaks (Mops/s, labelled), the ratio of the two bars "
                "drawn over Waverunner's (2026-11-03, the author)")
a = ap.parse_args()
out = exp_dir(a.exp)
peak, synsus_bound = {}, {}
for r in csv.DictReader(open(os.path.join(out, "e6_scal_cmp.tsv")), delimiter="\t"):
    peak[(r["system"], int(r["N"]))] = float(r["peak_Mops_s"])
    synsus_bound[int(r["N"])] = float(r["port_bound_Mops_s"])          # N B/(N-1), the same column for every system
ns = sorted(n for s, n in peak if s == "Synsus" and ("Waverunner", n) in peak)
ratio = [peak[("Synsus", n)] / peak[("Waverunner", n)] for n in ns]

if a.bars:
    W = 0.34
    fig, ax = fs.figure("e6_scal_norm")
    for sysname, dx in (("Synsus", -W / 2), ("Waverunner", W / 2)):
        col = fs.SYSTEMS[sysname]["color"]
        for i, n in enumerate(ns):
            v = peak[(sysname, n)]
            ax.bar(n + dx, v, W, color=col, label=sysname if i == 0 else None, zorder=2)
            # since the print-size text (2026-11-23): upright in Synsus's tall bars ("246" level was wider than its bar),
            # level and a little smaller in Waverunner's short ones (upright did not fit their height)
            up = sysname == "Synsus"
            ax.annotate("%.0f" % v, (n + dx, v), xytext=(0, -2), textcoords="offset points", ha="center", va="top",
                        fontsize=5.5, color="white", rotation=90 if up else 0, gid=None if up else "dense")
    # the ratio of the two bars, drawn over Waverunner's (2026-11-03, the author; the port bounds dropped): a thin grey
    # line from Waverunner's top to the height of Synsus's, short ticks at both ends, the ratio on the line
    for n, r in zip(ns, ratio):
        hi, lo, x = peak[("Synsus", n)], peak[("Waverunner", n)], n + W / 2
        g = "0.55"
        ax.plot([x, x], [lo, hi], color=g, lw=0.6, zorder=3)
        for y in (lo, hi):
            ax.plot([x - W / 5, x + W / 5], [y, y], color=g, lw=0.6, zorder=3)
        ax.text(x, (hi + lo) / 2, "%.1f×" % r, ha="center", va="center", fontsize=5.5, color=fs.INK, zorder=4,
                bbox=dict(boxstyle="square,pad=0.05", fc="white", ec="none"))
    ax.set_xticks(ns)
    ax.grid(axis="x", visible=False)
    ax.set_xlim(ns[0] - 0.55, ns[-1] + 0.55)
    ax.set_ylim(0, max(peak[("Synsus", n)] for n in ns) * 1.25)    # room for the legend inside (2026-11-28; 1.08 while it was on top)
    ax.set_xlabel("Replicas (N)")
    ax.set_ylabel("Throughput (Mops/s)")          # 2026-11-21 (the author): not "Peak"; was short for the axes' width (e3_cdf, e2_phase)
    h, l = ax.get_legend_handles_labels()
    fs.in_legend(ax, h, l, ncol=2, loc="upper right", handlelength=1.0, columnspacing=1.2)   # inside again (2026-11-28, the author)
    fs.save(fig, out, a.name)
    print("wrote", os.path.join(out, a.name + ".png"))
    raise SystemExit

fig, ax = fs.figure("e6_scal_norm")
ax.plot(ns, ns, color=fs.INK_MUTED, linestyle=(0, (4, 2)), linewidth=1.0, label="Bound ratio (N)")
fs.line(ax, ns, ratio, "Synsus", "mean", label="Measured")
for n, r in zip(ns, ratio):
    ax.annotate("%.1f×" % r, (n, r), textcoords="offset points", xytext=(0, 5), ha="center", fontsize=6,
                color=fs.SYSTEMS["Synsus"]["color"])
ax.set_xticks(ns)
ax.set_xlim(ns[0] - 0.3, ns[-1] + 0.3)
ax.set_ylim(0, max(ratio) * 1.25)
ax.set_xlabel("Replicas (N)")
ax.set_ylabel("Synsus / Waverunner")
ax.legend(loc="lower right", fontsize=6, handlelength=1.8)
fs.save(fig, out, a.name)
for n, r in zip(ns, ratio):
    print("N=%d  Synsus %.1f  Waverunner %.1f  ratio %.2f" % (n, peak[("Synsus", n)], peak[("Waverunner", n)], r))
print("wrote", os.path.join(out, a.name + ".png"))
