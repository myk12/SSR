#!/usr/bin/env python3
"""e13_tput_plot.py - E13 (2026-10-24): five replicas, 2 h a point under the hosts' natural noise: the log's
throughput against time, Synsus and Waverunner at the same offered rate, and Synsus at 95 % of its own capacity.

    e13_tput_plot.py [--exp e13_long5] [--name e13_tput]

Runs (the newest of each tag): synsus_eqwvr (sweep.sh, SYNSUS_CAP = Waverunner's 2.45 M req/s over 5 nodes; loads 50, 95),
synsus_own (Synsus's own capacity; load 95), wvr (Waverunner's sweep.sh with LEAD_ARGS=--series; loads 50, 95).
Synsus: every node's own commits a second from its per-second report lines, summed over the nodes (each proposes a
fifth). Waverunner: the leader's SEC lines (--series: the requests scheduled in that second that committed), the
leader alone proposes. Throughput in Mops/s = requests/s x 15 commands (a 960-B request). One panel a load: Synsus and
Waverunner at the same rate, then Synsus alone at its own 95 %. Prints each curve's per-second minimum / mean / maximum
and its seconds below 99 % of its mean. Writes <name>.{pdf,png} into results/EXP/.
"""
import argparse, glob, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import figstyle as fs
from runs import run_dir, exp_dir

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e13_long5")
ap.add_argument("--name", default="e13_tput")
a = ap.parse_args()
CMDS = 15
REPORT = re.compile(r"^\s*(\d+) \|\s+(\d+)\s+(\d+)\s+(\d+)\s")      # s | req/s commit/s rej/s ...
SEC = re.compile(r"^SEC (\d+) n=(\d+)")


def synsus_series(run, load):
    """Sum over the nodes of each node's commits in second s."""
    tot = {}
    for f in sorted(glob.glob(os.path.join(run, "*_%s.log" % load))):
        for line in open(f, errors="replace"):
            m = REPORT.match(line)
            if m:
                s = int(m.group(1))
                tot[s] = tot.get(s, 0) + int(m.group(3))
    s = np.array(sorted(tot))
    return s, np.array([tot[k] for k in s]) * CMDS / 1e6


def wvr_series(run, load):
    f = [p for p in glob.glob(os.path.join(run, "*_%s.log" % load))
         if any(l.startswith("SEC ") for l in open(p, errors="replace"))][0]
    pts = [(int(m.group(1)), int(m.group(2))) for m in map(SEC.match, open(f, errors="replace")) if m]
    s = np.array([p[0] for p in pts])
    return s, np.array([p[1] for p in pts]) * CMDS / 1e6


synsus_eq, synsus_own, wvr = run_dir(a.exp, "synsus_eqwvr"), run_dir(a.exp, "synsus_own"), run_dir(a.exp, "wvr")
panels = [("50 % of Waverunner's capacity", [("Synsus", synsus_series(synsus_eq, 50)), ("Waverunner", wvr_series(wvr, 50))]),
          ("95 % of Waverunner's capacity", [("Synsus", synsus_series(synsus_eq, 95)), ("Waverunner", wvr_series(wvr, 95))]),
          ("95 % of Synsus's capacity", [("Synsus", synsus_series(synsus_own, 95))])]
fig, axes = fs.figure("e13_tput", 3, 1, sharex=True)
for ax, (title, curves) in zip(axes, panels):
    for name, (s, y) in curves:
        s, y = s[1:-1], y[1:-1]             # the first and last seconds are partial
        ax.plot(s / 60.0, y, color=fs.SYSTEMS[name]["color"], linewidth=0.8, label=name)
        m = y.mean()
        print("%-32s %-10s seconds %5d  min %8.3f  mean %8.3f  max %8.3f Mops/s  below 99 %% of the mean: %d s" % (
            title, name, len(y), y.min(), m, y.max(), (y < 0.99 * m).sum()))
    ax.set_title(title, fontsize=fs.plt.rcParams["axes.titlesize"], pad=3)
    lo = min(y[1:-1].min() for _, (_, y) in curves)
    hi = max(y[1:-1].max() for _, (_, y) in curves)
    ax.set_ylim(0, hi * 1.15)
    ax.set_ylabel("Mops/s")
    ax.legend(loc="lower right", fontsize=6, ncol=2)
axes[-1].set_xlabel("Time (min)")
fs.save(fig, exp_dir(a.exp), a.name)
print("wrote", os.path.join(exp_dir(a.exp), a.name + ".png"))
