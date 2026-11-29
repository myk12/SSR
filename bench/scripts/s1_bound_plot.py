#!/usr/bin/env python3
"""s1_bound_plot.py - how much load SW-Synsus keeps at each round length (2026-10-14).

    s1_bound_plot.py [--set PREFIX=LABEL ...]

SW-Synsus (bench/baselines/swsynsus) at round lengths T from 50 us to 2 ms, prop =
ctrl_prop = T/2, loads 10..90 % of each T's capacity in ascending order, SECS a
point; a T's ladder stops at its first halt (the scratchpad's swsynsus_bound.sh;
runs results/s1_swsynsus/<stamp>_<prefix>_r<T>us_l<load>). The highest load that
ran without a halt is that T's sustainable load. The point the figure makes: in
software the round only stays short at low load; to carry more, the round (and
with it the commit latency) must grow towards milliseconds. Synsus's dataplane
holds 2-8 us rounds at 200-245 Mops/s (E1) for comparison.

Two host sets were probed (2026-10-14): bound = S4 / S3 / S6, bound2 = S4 / S3 /
S5 (S6's 0.35-0.9 ms stalls halted every round >= 1 ms; S5 has its own,
0.6 ms at 200 us rounds). A set is one curve; a round length that did not even hold its
lowest load (10 %) is an x at the bottom.

  s1_bound      the highest halt-free throughput (Mops/s of 64-B commands, the
                three nodes' commits) against T, SW-Synsus's points labelled with
                the load they held; Synsus's E1 peaks at 2 and 8 us.
  s1_bound.tsv  every point: T, load, halted, throughput, mean and max latency,
                the halted node and its cause.
"""
import argparse, csv, glob, os, re
from runs import exp_dir
import figstyle as fs

ap = argparse.ArgumentParser()
ap.add_argument("--set", action="append", default=[], metavar="PREFIX=LABEL")
ap.add_argument("--cmds", type=int, default=15, help="64-B commands a request (1-KiB frames)")
a = ap.parse_args()
sets = [x.split("=", 1) for x in a.set] or [["bound", "S4, S3, S6"], ["bound2", "S4, S3, S5"]]
R = exp_dir("s1_swsynsus")


def load_set(prefix):
    pts = {}
    for d in sorted(glob.glob(os.path.join(R, "*_%s_r*us_l*" % prefix))):
        m = re.search(r"_r(\d+)us_l(\d+)$", d)
        T, L = int(m.group(1)), int(m.group(2))
        halted, why = [], ""
        for f in glob.glob(os.path.join(d, "*.log")):
            text = open(f).read()
            h = re.search(r"^HALTED: (.*)$", text, re.M)
            if h:
                halted.append(os.path.basename(f).rsplit("_", 1)[0])
                rx = re.search(r"^rx: .*$", text, re.M)
                why = h.group(1) + " | " + (rx.group(0)[:160] if rx else "")
        rows = list(csv.DictReader(open(os.path.join(d, "sweep.tsv")), delimiter="\t"))
        if not rows:
            continue
        thr = sum(float(r["committed_rps"]) for r in rows) * a.cmds / 1e6
        mean = sum(float(r["lat_mean"]) for r in rows) / len(rows)
        mx = max(float(r["lat_max"]) for r in rows)
        pts[(T, L)] = (halted, thr, mean, mx, why)        # the newest run of a (T, load) wins
    return pts


fig, ax = fs.figure("e4_cdf")
rows = []
for i, (prefix, label) in enumerate(sets):
    pts = load_set(prefix)
    Ts = sorted({T for T, _ in pts})
    best = {}
    for T in Ts:
        ok = [(L, pts[(T, L)]) for (t, L) in sorted(pts) if t == T and not pts[(T, L)][0]]
        if ok:
            best[T] = ok[-1]
    xs = [T for T in Ts if T in best]
    # markers only: a line across a round length that halted (an x) would claim the points between
    st = dict(color=[fs.SYSTEMS["SW-Synsus"]["color"], fs.SLOTS[1]][i % 2])
    ax.plot(xs, [best[T][1][1] for T in xs], marker="os"[i % 2], markersize=fs.MARKER_SIZE + 0.5, linestyle="none",
            markerfacecolor="white" if i else st["color"], label="SW-Synsus (%s)" % label, **st)
    for T in xs:
        ax.annotate("%d%%" % best[T][0], (T, best[T][1][1]), textcoords="offset points", xytext=(0, 3 if i == 0 else -8),
                    ha="center", fontsize=5, color=st["color"])
    for T in Ts:
        if T not in best:           # not even the lowest load held
            ax.plot([T], [3.2 if i == 0 else 4.2], marker="x", linestyle="none", color=st["color"])
    rows += [(label, T, L) + pts[(T, L)] for (T, L) in sorted(pts)]
ax.plot([2, 8], [200, 245], linestyle="none", marker="^", markersize=fs.MARKER_SIZE, color=fs.SYSTEMS["Synsus"]["color"],
        label="Synsus (2 / 8 µs)")
ax.set_xscale("log")
ax.set_yscale("log")
ax.set_ylim(2.5, 500)
ax.set_xlabel("Round length (µs)")
ax.set_ylabel("Halt-free (Mops/s)")
ax.set_xlim(1, 4000)
ax.legend(loc="center left", fontsize=5, handlelength=1.2)
fs.save(fig, R, "s1_bound", rect=(0.04, 0, 1, 1))
with open(os.path.join(R, "s1_bound.tsv"), "w") as f:
    f.write("hosts\tround_us\tload_pct\thalted\tMops_s\tmean_us\tmax_us\thalt\n")
    for label, T, L, h, thr, mean, mx, why in rows:
        f.write("%s\t%d\t%d\t%s\t%.2f\t%.1f\t%.1f\t%s\n" % (label, T, L, ",".join(h) or "-", thr, mean, mx, why))
print(open(os.path.join(R, "s1_bound.tsv")).read())
