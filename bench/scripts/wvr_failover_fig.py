#!/usr/bin/env python3
"""wvr_failover_fig.py - Waverunner's failure test (failover.sh, the paper's 6.4) for the paper: one row a run
(an election timeout), two panels a row: around the leader's halt and around its return.

    wvr_failover_fig.py LABEL=RUN_DIR [LABEL=RUN_DIR ...] [--bin-ms 10] [--name e5_wvr]

y: the log's throughput (entries applied per second at the busier of the replicas that were never halted, x 15
commands, Mops/s: the returning replica's catch-up is not the cluster's throughput);
x: ms from the halt (left) and from the resume (right), PHC time. Marks: the new leader (elected in software),
the hardware enabled (the leader's hw_on), and in the right panel the last hw_on. Writes
results/e5_failures/<name>.{png,pdf}.
"""
import argparse
import glob
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import figstyle as fs  # noqa: E402
from runs import RESULTS, wvr_tl  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("runs", nargs="+")
ap.add_argument("--bin-ms", type=float, default=10, help="a multiple of the runs' .tl bin (1 ms before 2026-11-03, then 100 us)")
ap.add_argument("--name", default="e5_wvr")
a = ap.parse_args()


def load(run):
    ev, tl = [], []
    for f in glob.glob(os.path.join(run, "*.events")):
        head = [l for l in open(f) if l.startswith("# node")][0].split()
        node, start = int(head[2]), int(head[head.index("schedule") + 1])
        for l in open(f):
            if l.startswith("EV "):
                w = l.split()
                ev.append((int(w[1]), node, w[3], " ".join(w[4:])))
        t = wvr_tl(f[:-len(".events")] + ".tl")
        tl.append((node, start + t["t_ms"].to_numpy() * 1e6, t["log_applied"].to_numpy(float)))
    return sorted(ev), tl


def rate(tl, t0, lo, hi, bin_ms, skip):
    """the busier survivor's applied entries per bin, as Mops/s, over [lo, hi) ms from t0"""
    edges = np.arange(lo, hi + bin_ms, bin_ms)
    best = np.zeros(len(edges) - 1)
    for node, ts, applied in tl:
        if node == skip:
            continue
        x = (ts - t0) / 1e6
        h, _ = np.histogram(x, bins=edges, weights=applied)
        best = np.maximum(best, h)
    return edges[:-1], best / (bin_ms / 1e3) * 15 / 1e6


rows = [r.split("=", 1) for r in a.runs]
fig, axes = fs.figure("e5_wide", len(rows), 2, squeeze=False)
for (label, run), ax2 in zip(rows, axes):
    ev, tl = load(run)
    halts = [(t, n, r.split()[0].split("=")[1]) for t, n, k, r in ev if k == "halted"]
    if halts:
        halt, victim, who = halts[0]
        res = next((t for t, n, k, r in ev if k == "resumed"), None)
    else:                                                        # a view change: removed, then added back
        halt, rest = next((t, r) for t, n, k, r in ev if k == "leave")
        victim, who = int(rest.split()[0].split("=")[1]), "follower removed"
        res = next((t for t, n, k, r in ev if k == "rejoin"), None)
    for ax, t0, title in ((ax2[0], halt, who if not halts else who + " halted"),
                          (ax2[1], res, "added back" if not halts else who + " back")):
        if t0 is None:
            continue
        limit = res if t0 == halt and res else float("inf")      # the left panel ends before the return
        after = [(t, n, k, r) for t, n, k, r in ev if t0 <= t < limit]
        hw = [t for t, n, k, r in after if k == "hw_on" and "as=leader" in r and t > t0 + 5e6]
        lead = [t for t, n, k, r in after if k == "leader" and "fpga=0" in r]
        end = ((hw[-1] - t0) / 1e6 if hw else 4000) * 1.15 + 50
        if t0 == halt and res:                                   # nothing after the return in the left panel
            end = min(end, (res - t0) / 1e6)
        x, y = rate(tl, t0, -0.1 * end, end, a.bin_ms, victim)
        ax.step(x, y, where="post", color=fs.SYSTEMS["Waverunner"]["color"], lw=0.9)
        ax.axvline(0, color=fs.INK, lw=0.6)
        marks = [(0, title)]
        if lead:
            marks.append(((lead[0] - t0) / 1e6, "new leader (software)"))
        if hw:
            marks.append(((hw[0] - t0) / 1e6, "hardware on"))
            if len(hw) > 1:
                marks.append(((hw[-1] - t0) / 1e6, "hardware on (last)"))
        top = max(y.max(), 1) * 1.25
        ax.set_ylim(0, top)
        for i, (mx, lab) in enumerate(marks):
            if mx:
                ax.axvline(mx, color=fs.INK_MUTED, lw=0.5, ls=":")
            ax.text(mx, top * (0.97 - 0.12 * i), " %s (%.0f ms)" % (lab, mx) if mx else " " + lab, fontsize=5.5,
                    color=fs.INK_MUTED, va="top", ha="left")
        ax.set_xlim(x[0], x[-1] + a.bin_ms)
        ax.set_xlabel("Time from the %s (ms)" % (("halt" if t0 == halt else "resume") if halts else
                                                 ("removal" if t0 == halt else "re-add")))
    ax2[0].set_ylabel("%s\nApplied (Mops/s)" % label)
fs.save(fig, os.path.join(RESULTS, "e5_failures"), a.name)
print("wrote", os.path.join(RESULTS, "e5_failures", a.name + ".png"))
