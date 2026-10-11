#!/usr/bin/env python3
"""e5_paper.py - E5 for the paper: committed throughput through one failure,
the moments that matter numbered on it, one figure a failure; what the numbers
mean goes in a table (median and range over the runs), not in the figure.

  e5_paper.py [--since STAMP] [TAG ...]

TAG: crash2 (F1), crash1_2 (F4), watchdog2 (F1w), leave2 (F3), clock2 (F5) by
default; every run of a tag in results/e5_failures/ whose stamp is not before
STAMP is used. The figure shows the run with the median recovery time (fault
to the new configuration's first round); the table gives each moment's time
from the fault as the median and the range over all of them.

Writes results/e5_failures/e5_<name>.{pdf,png} and e5_tables.md. The data and
the moments come from e5_plot.py (load, key_points): the bench's per-round
series, its HALT / LEAVE / JOIN records and ssrd's log stamps, all in PHC rounds.
Throughput is in 64-B commands, 31 to a 2 KiB fragment, as in E1.
"""
import argparse
import os
import sys

import numpy as np
from matplotlib.ticker import MaxNLocator

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import figstyle as fs  # noqa: E402
from e5_plot import RESULTS, load, key_points, throughput  # noqa: E402

CMDS = 31       # 64-B commands in a fragment's 1984-B payload (e1_plot's unit)

SCEN = {
    "crash2": ("f1_crash", "F1: NIC crash"),
    "crash1_2": ("f4_quorum", "F4: two NICs crash (quorum lost)"),
    "watchdog2": ("f1w_watchdog", "F1w: host crash (ssrd killed; restarted after 1 s)"),
    "leave2": ("f3_leave", "F3: planned leave, rejoin after 1 s"),
    "clock2": ("f5_clock", "F5: clock step (PHC +1 us)"),
}
WHAT = {
    "fault": {"crash": "the victim's NIC crashes (core stops mid-round)", "watchdog": "ssrd on the victim killed",
              "leave": "leave requested (Hold + Stop)", "clock": "the victim's PHC stepped by 1 us; its core detects "
              "the time fault and halts"},
    "record": {"watchdog": "the watchdog fires: the victim leaves at a round boundary",
               "leave": "the victim leaves at a round boundary"},
    "drop": "the survivors commit without the victim (dataplane)",
    "survivor_halt": "the remaining replica halts: no quorum (dataplane)",
    "repair": {"watchdog": "ssrd restarted", "leave": "rejoin requested (Hold off)"},
    "ready": "the victim is ready again (link up, PTP locked)",
    "refused": "a restart refused by the recovery rule",
    "act": {"crash": "the control plane starts the reconfiguration", "default": "the control plane starts the reconfiguration"},
    "prepared": "Prepare acknowledged by every member",
    "start": "Start sent (the new configuration's first round E chosen)",
    "E": "the new configuration in effect (round E)",
}

ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
ap.add_argument("tags", nargs="*", default=list(SCEN))
ap.add_argument("--since", default="", help="only runs stamped at or after this (YYYYmmdd_HHMMSS)")
a = ap.parse_args()


def what(key, scenario, n_victims):
    w = WHAT.get(key, key)
    if isinstance(w, dict):
        w = w.get(scenario, w.get("default", key))
    if key == "fault" and scenario == "crash" and n_victims > 1:
        w = "the NICs of two replicas crash"
    if key == "act" and scenario == "crash" and n_victims > 1:
        w = "the control plane starts the restart"
    return w


def runs_of(tag):
    out = []
    for d in sorted(os.listdir(RESULTS)):
        p = os.path.join(RESULTS, d)
        if d.endswith("_" + tag) and d >= a.since and os.path.exists(os.path.join(p, "timeline.txt")):
            out.append(p)
    return out


SEQ = ["fault", "record", "drop", "survivor_halt", "repair", "ready", "refused", "act", "prepared", "start", "E"]


def points(run):
    """(round from the fault, key) of one run, in time order; moments at the
    same round in the order things happen (the fault before what it causes)"""
    r = load(run)
    pts = [(rr, k) for rr, k, _ in key_points(r)[0] if "_" not in k or k == "survivor_halt"]
    return r, sorted(pts, key=lambda p: (p[0], SEQ.index(p[1])))


def broken(ax_l, ax_r):
    """the two panels as one axis broken in the middle: no spine between them,
    the usual diagonal marks"""
    ax_l.spines["right"].set_visible(False)
    ax_r.spines["left"].set_visible(False)
    ax_l.yaxis.tick_left()
    ax_r.tick_params(left=False, labelleft=False)
    d = 0.02
    kw = dict(color=fs.INK, clip_on=False, linewidth=0.6)
    ax_l.plot((1 - d, 1 + d), (-d * 2, d * 2), transform=ax_l.transAxes, **kw)
    ax_l.plot((1 - d, 1 + d), (1 - d * 2, 1 + d * 2), transform=ax_l.transAxes, **kw)
    ax_r.plot((-d, d), (-d * 2, d * 2), transform=ax_r.transAxes, **kw)
    ax_r.plot((-d, d), (1 - d * 2, 1 + d * 2), transform=ax_r.transAxes, **kw)


def draw(ax, r, lo, hi, marks):
    """throughput of a survivor and the victim(s) over [lo, hi) rounds from the
    fault; marks: (round from the fault, number), along the top in axes
    coordinates (the y range is set by the caller from every panel's peak).
    Returns the peak drawn."""
    inj, rn = r["inject"], r["round_ns"]
    bucket = max(5, (hi - lo) // 60)
    surv = min(k for k in r["nodes"] if k not in r["victims"])
    peak = 0.0
    for k in [surv] + r["victims"]:
        xs, ys = throughput(r["nodes"][k], inj + lo, inj + hi, bucket, rn)
        peak = max(peak, np.nanmax(ys) * CMDS / 1e6)
        victim = k in r["victims"]
        ax.plot((xs - inj) * rn / 1e6, ys * CMDS / 1e6, color=fs.SLOTS[1] if victim else fs.SLOTS[0],
                linestyle="--" if victim else "-", linewidth=1.0,
                label=None if (victim and k != r["victims"][0]) else ("Victim" if victim else "Survivor"))
    ax.set_xlim(lo * rn / 1e6, hi * rn / 1e6)
    placed = []
    for rr, num in marks:
        if not lo <= rr <= hi:
            continue
        x = rr * rn / 1e6
        ax.axvline(x, color=fs.INK_MUTED, linewidth=0.5, linestyle=":", zorder=0)
        level = sum(1 for px in placed if abs(px - x) < (hi - lo) * rn / 1e6 * 0.06)
        placed.append(x)
        ax.annotate(str(num), (x, 0.9 - 0.13 * level), xycoords=ax.get_xaxis_transform(), ha="center", va="center",
                    fontsize=5.5, color="white", bbox=dict(boxstyle="circle,pad=0.12", fc=fs.INK, ec="none"))
    return peak


tables = []
for tag in a.tags:
    name, title = SCEN[tag]
    runs = runs_of(tag)
    if not runs:
        print(f"{tag}: no runs")
        continue
    loaded = [points(run) for run in runs]
    loaded = [(r, pts) for r, pts in loaded if any(k == "E" for _, k in pts)]
    totals = [dict((k, rr) for rr, k in pts)["E"] for _, pts in loaded]
    order = np.argsort(totals)
    r, pts = loaded[order[len(order) // 2]]
    rn = r["round_ns"]
    # the table: every moment of the shown run, median and range over all runs
    rows = []
    for num, (rr, k) in enumerate(pts, 1):
        vals = [dict((kk, x) for x, kk in p)[k] * rn / 1e6 for _, p in loaded if k in dict((kk, x) for x, kk in p)]
        rows.append((num, k, np.median(vals), min(vals), max(vals), len(vals)))
    marks = [(rr, num) for num, (rr, _) in enumerate(pts, 1)]
    E = dict((k, rr) for rr, k in pts)["E"]
    surv = min(k for k in r["nodes"] if k not in r["victims"])
    i0 = r["inject"] - r["nodes"][surv]["first"]
    ytop = r["nodes"][surv]["total"][max(0, i0 - 125000):i0].mean() / (rn * 1e-9) * CMDS / 1e6
    if E * rn <= 50e6:
        fig, ax = fs.figure("e5_paper")
        span = E
        peak = draw(ax, r, -max(int(0.4e6 / rn), span // 6), E + max(int(0.6e6 / rn), span // 6), marks)
        ax.set_ylim(0, peak * 1.45)
        ax.set_xlabel("Time from the fault (ms)")
        ax.set_ylabel("Throughput (Mops/s)")
        axes = [ax]
    else:
        fig, axes = fs.figure("e5_paper", 1, 2, sharey=True, gridspec_kw=dict(wspace=0.08))
        early = [rr for rr, k in pts if rr * rn <= 200e6]
        act = [rr for rr, k in pts if k == "act"][0]
        late = [rr for rr, k in pts if act - int(5e6 / rn) <= rr]
        e_hi = max(early)
        pad = max(int(0.5e6 / rn), e_hi // 5)
        p0 = draw(axes[0], r, -pad, e_hi + 2 * pad, marks)
        l_lo, l_hi = min(late), max(late)
        pad = max(int(0.5e6 / rn), (l_hi - l_lo) // 5)
        p1 = draw(axes[1], r, l_lo - pad, l_hi + pad, marks)
        axes[0].set_ylim(0, max(p0, p1) * 1.45)
        broken(*axes)
        axes[0].set_ylabel("Throughput (Mops/s)")
        for ax in axes:
            ax.xaxis.set_major_locator(MaxNLocator(nbins=3, steps=[1, 2, 5, 10]))
        # one label under both panels; tight_layout cannot place broken axes
        # (it skips them with a warning), so the margins are set here
        fig.text(0.56, 0.07, "Time from the fault (ms)", ha="center", va="bottom")
        fig.subplots_adjust(left=0.15, right=0.98, bottom=0.27, top=0.8, wspace=0.08)
    axes[0].yaxis.set_major_locator(MaxNLocator(nbins=4, steps=[1, 2, 5, 10]))
    handles, labels = axes[0].get_legend_handles_labels()
    fig.legend(handles, labels, loc="upper center", ncol=2, bbox_to_anchor=(0.5, 1.0), frameon=False)
    if len(axes) > 1:
        for ext in ("pdf", "png"):
            fig.savefig(os.path.join(RESULTS, f"e5_{name}.{ext}"))
        fs.plt.close(fig)
    else:
        fs.save(fig, RESULTS, f"e5_{name}", rect=(0, 0, 1, 0.84))
    lines = [f"### {title} (`e5_{name}`; {len(loaded)} runs, the median one shown)", "",
             "| # | moment | time from the fault, median (min-max) |", "|---|---|---|"]
    for num, k, med, lo_, hi_, n in rows:
        rng = (f"{med:.3f} ({lo_:.3f}-{hi_:.3f})" if n > 1 else f"{med:.3f}") + " ms"
        lines.append(f"| {num} | {what(k, r['scenario'], len(r['victims']))} | {rng} |")
    tables.append("\n".join(lines))
    print("\n".join(lines) + "\n")

with open(os.path.join(RESULTS, "e5_tables.md"), "w") as f:
    f.write("# E5: failures - the moments in the figures\n\n" + "\n\n".join(tables) + "\n")
