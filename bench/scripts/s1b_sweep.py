#!/usr/bin/env python3
"""s1b_sweep.py - S1b: SW-SSR's throughput and latency at the rounds it can keep, against SSR's.

    s1b_sweep.py [--swssr TAG ...] [--ssr EXP/TAG] [--stat mean|p50|p99]

One curve a round length of SW-SSR (the runs named by --swssr in results/s1_swssr,
default its 1.4-ms ladder with the 16-bit counts, 299 fragments a round; the
10-minute runs before it were capped at SSR's 64 a round) and SSR's E1 run (4-us
rounds), the same axes as E1: the log's throughput in 64-B commands (every node's
own committed requests plus the peers' it delivered, 31 commands a 1984-B request)
against the nodes' mean latency of their own requests (runs.sweep_points). A point
where any node halted is left out: its latency is that of the nodes still running.

Writes s1b_sweep.pdf / .png into results/s1_swssr/ (figstyle SIZES["s1b_sweep"]).
"""
import argparse, csv, os
import figstyle as fs
from runs import exp_dir, run_dir, sweep_points, frag_bytes

ap = argparse.ArgumentParser()
ap.add_argument("--swssr", nargs="*", default=["r1400us_f1024"])   # 1.4 ms, up to 1024 fragments a round
ap.add_argument("--ssr", default="e1_comparison/ssr4")
ap.add_argument("--stat", choices=("mean", "p50", "p99"), default="mean")
a = ap.parse_args()
EXP = "s1_swssr"


def curve(d):
    pts, _ = sweep_points(d)
    halted = {int(r["load_pct"]) for r in csv.DictReader(open(os.path.join(d, "sweep.tsv")), delimiter="\t")
              if int(r.get("halted", 0))}
    cmds = frag_bytes(d) // 64
    keep = [p for p in pts if p["load"] not in halted and not p["saturated"] and p["nodes"]]
    return [p["frag"] * cmds / 1e6 for p in keep], [p[a.stat] for p in keep]


fig, ax = fs.figure("s1b_sweep")
d = run_dir(*a.ssr.split("/"))
x, y = curve(d)
fs.line(ax, x, y, "SSR", "mean", label="SSR (4 µs)")
print("SSR", os.path.basename(d))
for i, tag in enumerate(a.swssr):
    d = run_dir(EXP, tag)
    T = [l.split()[2] for l in open(os.path.join(d, "meta.txt")) if l.startswith("timing")][0]
    x, y = curve(d)
    v = fs.variant(i + 1)
    ax.plot(x, y, color=fs.SYSTEMS["SW-SSR"]["color"], alpha=1.0 - 0.25 * i, linestyle=v["linestyle"],
            marker="o", markersize=fs.MARKER_SIZE, linewidth=1.2, label="SW-SSR (%g ms)" % (int(T) / 1e6))
    print("SW-SSR", os.path.basename(d), ["%.2f Mops/s %.0f us" % p for p in zip(x, y)])
ax.set_xscale("log"); ax.set_yscale("log")
ax.set_xlabel("Throughput (Mops/s)")
ax.set_ylabel({"mean": "Mean", "p50": "P50", "p99": "P99"}[a.stat] + " latency (µs)")
ax.legend(fontsize=6, loc="center right")
fs.save(fig, exp_dir(EXP), "s1b_sweep")
print("wrote", os.path.join(exp_dir(EXP), "s1b_sweep.png"))
