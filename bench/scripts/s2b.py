#!/usr/bin/env python3
"""s2b.py - S2b (EVALUATION.md, C8): does the host's load reach the control
plane? F1 (NIC crash) and F4 (two NICs crash, quorum lost) at several loads,
each recovery split into its phases.

  s2b.py [--since STAMP] [--loads 10,50,90,110]

Runs: results/e5_failures/<stamp>_s2b_crash2_l<load> (F1) and
<stamp>_s2b_crash1_2_l<load> (F4), as faults.py --tag writes them. The phases
come from e5_plot.key_points (PHC rounds): detection = fault -> the coordinator
acts, Prepare = acts -> every member prepared, Start = prepared -> Start sent,
activation = Start -> round E (the join margin and the quiet round). Inside
Prepare, ssrd logs on every member "prepare: core X us, state Y us, status Z us";
the table gives the slowest member's "state" (drain the record stream + write
the state file, under the observer's lock).

Writes results/s2b/s2b.{pdf,png} (the phases stacked, median of the runs, a bar
a load, F1 and F4 side by side) and
results/s2b/s2b_table.md. Every run's total is a dot; a run above the axis
(2 ms) a triangle at its top edge, its value in the table.
"""
import argparse
import glob
import os
import re
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import figstyle as fs  # noqa: E402
from e5_plot import RESULTS, load, key_points  # noqa: E402

PHASES = [("detect", "act", "detection"), ("prepare", "prepared", "Prepare"),
          ("start", "start", "Start"), ("activate", "E", "activation")]
SCEN = [("crash2", "F1: one NIC crashes"), ("crash1_2", "F4: two NICs crash")]

ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
ap.add_argument("--since", default="")
ap.add_argument("--loads", default="10,50,90,110")
a = ap.parse_args()
loads = [int(x) for x in a.loads.split(",")]
OUT = os.path.join(RESULTS, "..", "s2b")
YMAX = 2.0      # ms; runs above it are drawn as a triangle at the top (their values: the table)
os.makedirs(OUT, exist_ok=True)


def phases(run):
    """ms of each phase and the total, and the slowest member's Prepare 'state'"""
    r = load(run)
    pts, _ = key_points(r)
    at = {}
    for rr, k, *_ in pts:
        at.setdefault(k, rr)          # the first occurrence (a refused attempt comes before)
    rn = r["round_ns"] / 1e6
    marks = [0] + [at.get(k) for _, k, _ in PHASES]
    if any(m is None for m in marks):
        return None
    d = {name: (marks[i + 1] - marks[i]) * rn for i, (name, _, _) in enumerate(PHASES)}
    d["total"] = marks[-1] * rn
    st = []
    for f in glob.glob(os.path.join(run, "*_ssrd.log")):
        st += [int(x) for x in re.findall(r"prepare: core \d+ us, state (\d+) us", open(f).read())]
    d["state_max"] = max(st) / 1000 if st else float("nan")
    return d


rows, data = [], {}
for tag, title in SCEN:
    for ld in loads:
        runs = sorted(p for p in glob.glob(os.path.join(RESULTS, f"*_s2b_{tag}_l{ld}"))
                      if os.path.basename(p) >= a.since and os.path.exists(os.path.join(p, "timeline.txt")))
        ds = [d for d in (phases(p) for p in runs) if d]
        data[(tag, ld)] = ds
        if not ds:
            continue
        def cell(key):
            v = np.array([d[key] for d in ds])
            return f"{np.median(v):.3f} ({v.min():.3f}-{v.max():.3f})"
        rows.append(f"| {title.split(':')[0]} | {ld} % | {len(ds)} | " +
                    " | ".join(cell(k) for k, _, _ in PHASES) + f" | {cell('total')} | {cell('state_max')} |")

with open(os.path.join(OUT, "s2b_table.md"), "w") as f:
    f.write("Recovery against load (ms from the fault; median (min-max) over the runs). "
            "'state' = the slowest member's drain + state-file write inside Prepare.\n\n")
    f.write("| failure | load | runs | detection | Prepare | Start | activation | total | Prepare 'state' |\n")
    f.write("|---|---|---|---|---|---|---|---|---|\n")
    f.write("\n".join(rows) + "\n")
print(open(os.path.join(OUT, "s2b_table.md")).read())

fig, axs = fs.figure("s2b", 1, 2, sharey=True)
for ax, (tag, title) in zip(axs, SCEN):
    x = np.arange(len(loads))
    bottom = np.zeros(len(loads))
    for i, (key, _, label) in enumerate(PHASES):
        h = np.array([np.median([d[key] for d in data[(tag, ld)]]) if data[(tag, ld)] else 0 for ld in loads])
        ax.bar(x, h, 0.6, bottom=bottom, color=fs.SLOTS[i], label=label if tag == SCEN[0][0] else None)
        bottom += h
    # every run's total as a dot; a run above the axis as a triangle at its top
    for j, ld in enumerate(loads):
        tot = np.array([d["total"] for d in data[(tag, ld)]])
        jit = np.linspace(-0.18, 0.18, len(tot)) if len(tot) > 1 else np.zeros(len(tot))
        inside = tot <= YMAX
        ax.plot(x[j] + jit[inside], tot[inside], "o", ms=2.2, mfc="white", mec=fs.INK, mew=0.6, zorder=3)
        if (~inside).any():   # (an empty unclipped line confuses tight_layout)
            ax.plot(x[j] + jit[~inside], np.full((~inside).sum(), YMAX * 0.97), "^", ms=3, color=fs.INK,
                    zorder=3, clip_on=False)
    ax.set_ylim(0, YMAX)
    ax.set_xlim(-0.5, len(loads) - 0.5)
    ax.set_xticks(x, [f"{ld}" for ld in loads])
    ax.set_xlabel("Load (%)")
    ax.set_title(title.split(":")[0], fontsize=7)
axs[0].set_ylabel("Recovery (ms)")
fig.legend(loc="upper center", ncol=4, fontsize=6, bbox_to_anchor=(0.5, 1.0))
fs.save(fig, OUT, "s2b", rect=(0, 0, 1, 0.88))
print("wrote", os.path.join(OUT, "s2b.pdf"))
