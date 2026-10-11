#!/usr/bin/env python3
"""s1b_plot.py - S1b: how long SW-SSR keeps its rounds, against the round length.

    s1b_plot.py [--exp s1_swssr] [--ssr e1_comparison/ssr4]

Every run of the experiment (swssr/run.sh) is one round length T with its prop /
ctrl_prop and three load points. Left: the time from the start to the FIRST node's
halt (the cluster then has no fault left to tolerate), one marker a load; a point
with no halt sits at the run's length, hollow; a halt in the first round is drawn at
one round (T). Dotted lines: the runs' lengths (10 s, 10 min). When several runs have the same T
(other prop / ctrl_prop), the one that lasted longest is drawn: the bound is what
SW-SSR can do at its best. Right: the own commit latency p50 against T (the 50 %
point, the median over the nodes), with SSR's 4-us round (its E1 run) for scale.

Writes s1b.pdf / .png into results/EXP/ (figstyle SIZES["s1b"]).
"""
import argparse, glob, os, re
import figstyle as fs
from runs import exp_dir, run_dir

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="s1_swssr")
ap.add_argument("--ssr", default="e1_comparison/ssr4", help="SSR's run for the latency reference (EXP/TAG)")
a = ap.parse_args()
LOADS = (10, 50, 90)


def summary(path):
    for l in open(path):
        if l.startswith("SUMMARY "):
            return dict(kv.split("=", 1) for kv in l.split()[1:])
    return {}


def run(d):
    """{load: (first halt s or None, run length s, p50 us)} and T of one run."""
    meta = open(os.path.join(d, "meta.txt")).read()
    T = int(re.search(r"^timing\s+round (\d+)", meta, re.M).group(1))
    out = {}
    for load in LOADS:
        logs = glob.glob(os.path.join(d, "*_%d.log" % load))
        if not logs:
            continue
        halts, secs, p50 = [], 0.0, []
        for f in logs:
            m = re.search(r"^HALTED: .*\((\d+) rounds after the start\)", open(f).read(), re.M)
            if m:
                halts.append(max(int(m.group(1)), 1) * T / 1e9)     # a halt in round 0 drawn at one round
            s = summary(f)
            secs = max(secs, float(s.get("seconds", 0)))
            if float(s.get("lat_p50", 0)) > 0:
                p50.append(float(s["lat_p50"]))
        if secs == 0:                       # a point still running (no SUMMARY yet)
            continue
        p50.sort()
        out[load] = (min(halts) if halts else None, secs, p50[len(p50) // 2] if p50 else None)
    return T, out


best = {}                                   # T -> (score, {load: ...}, dir)
for d in sorted(glob.glob(os.path.join(exp_dir(a.exp), "2*"))):
    if not os.path.exists(os.path.join(d, "meta.txt")):
        continue
    T, res = run(d)
    if not res:
        continue
    # how long it lasted: a survived point counts its whole length
    score = sum((h if h is not None else s) for h, s, _ in res.values())
    if T not in best or score > best[T][0]:
        best[T] = (score, res, d)
for T in sorted(best):
    print("T %8.0f us: %s" % (T / 1e3, os.path.basename(best[T][2])))

fig, (ax, bx) = fs.figure("s1b", 1, 2)
colors = {10: fs.SLOTS[0], 50: fs.SLOTS[2], 90: fs.SLOTS[3]}
for load in LOADS:
    xs, ys, filled = [], [], []
    for T in sorted(best):
        r = best[T][1].get(load)
        if r is None:
            continue
        h, s, _ = r
        xs.append(T / 1e3); ys.append(h if h is not None else s); filled.append(h is not None)
    ax.plot(xs, ys, color=colors[load], linewidth=0.8, alpha=0.5)
    ax.scatter([x for x, f in zip(xs, filled) if f], [y for y, f in zip(ys, filled) if f], color=colors[load],
               s=14, zorder=3, label="%d %%" % load)
    ax.scatter([x for x, f in zip(xs, filled) if not f], [y for y, f in zip(ys, filled) if not f],
               facecolors="none", edgecolors=colors[load], s=18, zorder=3)
for secs, txt in sorted({(r[1], "%g-s runs" % r[1] if r[1] < 60 else "%g-min runs" % (r[1] / 60))
                         for b in best.values() for r in b[1].values()}):
    ax.axhline(secs, color=fs.INK_MUTED, linestyle=":", linewidth=0.7)
    ax.annotate(txt, xy=(0.02, secs), xycoords=("axes fraction", "data"), xytext=(0, -1.5),
                textcoords="offset points", fontsize=5.5, color=fs.INK_MUTED, va="top")
ax.set_xscale("log"); ax.set_yscale("log")
ax.set_ylim(top=4 * max(r[1] for b in best.values() for r in b[1].values()))
ax.set_xlabel("Round length (µs)")
ax.set_ylabel("Time to first halt (s)")
ax.legend(fontsize=6, loc="lower right", title="hollow: no halt", title_fontsize=5.5)

xs = sorted(best)
p = [best[T][1].get(50, (None, 0, None))[2] for T in xs]
bx.plot([T / 1e3 for T, v in zip(xs, p) if v], [v for v in p if v], color=fs.SYSTEMS["SW-SSR"]["color"],
        marker="o", markersize=3, linewidth=1.2, label="SW-SSR")
try:
    d = run_dir(*a.ssr.split("/"))
    s = [summary(f) for f in glob.glob(os.path.join(d, "*_50.log"))]
    v = sorted(float(x["lat_p50_us"] if "lat_p50_us" in x else x.get("lat_p50", 0)) for x in s)
    m = re.search(r"round_ns=(\d+)", open(os.path.join(d, "meta.txt")).read())
    if v and v[len(v) // 2] > 0 and m:
        bx.plot([int(m.group(1)) / 1e3], [v[len(v) // 2]], color=fs.SYSTEMS["SSR"]["color"], marker="*",
                markersize=7, linestyle="none", label="SSR")
except Exception as e:                      # the reference is optional
    print("no SSR reference:", e)
bx.set_xscale("log"); bx.set_yscale("log")
bx.set_xlabel("Round length (µs)")
bx.set_ylabel("Commit latency p50 (µs)")
bx.legend(fontsize=6, loc="upper left")
fs.save(fig, exp_dir(a.exp), "s1b")
print("wrote", os.path.join(exp_dir(a.exp), "s1b.png"))
