#!/usr/bin/env python3
"""fo_cmp_plot.py - failure recovery, Synsus against Mu (2026-10-27, the author): one replica fails.

    fo_cmp_plot.py [--exp e5_failures] [--name fo_cmp] [--bin-us 50] [--xmax-ms 3]

Left, the timeline of the run with the median recovery of each line: the log's commit rate (per --bin-us, divided
by its mean over the 2 ms before the failure) against the time from the failure.
  Synsus       faults.py crash 2 (tag f1_cmp): the victim's NIC stops mid-round. x = 0 is the victim's first
            uncommitted round (round ids are PHC time: one clock for all). "log" = a survivor's commits (every
            sound replica commits the same rounds); "crashed replica" = the victim's own, back at its rejoin.
  Mu        run_fo.sh (main-fo), the leader on S4 fails. x = 0 is each survivor's last commit as a follower (on
            its own clock; within one 10-us request interval of the failure), "log" = the series of the survivor
            that committed first (before the failure what it saw as follower, after it its own commits; the
            other survivor's commit handler runs when a later slot arrives and catches up in a burst).
Right, per run the time the log stopped (log scale): Synsus, the survivors' longest gap (in rounds; it is the
rejoin's quiet round, none at the failure itself) and the victim's outage; Mu, the earliest first commit of a
survivor after the failure, per configuration; a run without one is drawn at the top ("none in 10 s").
Mu runs whose process 1 did not lead at the failure (start-up leadership churn: fewer than 499000 own commits at
5 s) are left out and counted.
"""
import argparse, glob, os, re
import numpy as np
from runs import exp_dir
import figstyle as fs

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e5_failures")
ap.add_argument("--name", default="fo_cmp")
ap.add_argument("--bin-us", type=float, default=50)
ap.add_argument("--xmax-ms", type=float, default=3.0)
a = ap.parse_args()
out = exp_dir(a.exp)
SYNSUS_C, MU_C = fs.SYSTEMS["Synsus"]["color"], fs.SYSTEMS["Mu"]["color"]
NEVER = 2e7       # us: where a run without recovery is drawn (above every measured point)


def synsus_runs():
    runs = []
    for d in sorted(glob.glob(os.path.join(out, "*_f1_cmp"))):
        hosts = re.search(r"^nodes\s+(.*)$", open(os.path.join(d, "meta.txt")).read(), re.M).group(1).split()
        r = {"dir": d, "nodes": {}}
        for h in hosts:
            log = open(os.path.join(d, h + ".log")).read()
            m = re.search(r"SERIES file=\S+ first_round=(\d+) rounds=(\d+) stride=(\d+) round_ns=(\d+)", log)
            raw = np.fromfile(os.path.join(d, h + "_series.bin"), dtype=np.uint8).reshape(-1, int(m.group(3)))
            done = raw[:, 0] != 0xFF
            node = int(re.search(r"^SUMMARY node=(\d+)", log, re.M).group(1))
            gaps = [(int(n), int(lo)) for n, lo in re.findall(r"^GAP t=\S+ (\d+) rounds not committed \((\d+)\.\.", log, re.M)]
            r["nodes"][node] = dict(first=int(m.group(1)), done=done,
                                    total=np.where(done[:, None], raw[:, 1:], 0).astype(np.int64).sum(1), gaps=gaps)
            r["round_ns"] = int(m.group(4))
        v = r["nodes"][2]
        n, lo = max(v["gaps"])
        r["fail"], r["victim_us"] = lo, n * r["round_ns"] / 1e3
        r["log_us"] = max((g for g, _ in r["nodes"][0]["gaps"] + r["nodes"][1]["gaps"]), default=0) * r["round_ns"] / 1e3
        runs.append(r)
    return runs


def synsus_curve(r, node):
    n, rn = r["nodes"][node], r["round_ns"]
    t_us = (np.arange(len(n["total"])) + n["first"] - r["fail"]) * rn / 1e3
    sel = (t_us >= -2000) & (t_us < a.xmax_ms * 1e3 + 500)
    edges = np.arange(-2000, a.xmax_ms * 1e3 + 500 + a.bin_us, a.bin_us)
    y, _ = np.histogram(t_us[sel], edges, weights=n["total"][sel])
    mid = (edges[:-1] + edges[1:]) / 2
    return mid / 1e3, y / y[mid < 0].mean()


def mu_runs(tag):
    """Every valid run of the tag: dict(first_us = earliest survivor first commit or None, series per survivor).
    A follower victim (MU_VICTIM=3, the fkill tags): first_us = the leader's longest stall of its own commits
    (own_gap_max_us, over its whole run: an upper bound on the failure's), None if it never reported."""
    res, bad = [], 0
    for d in sorted(glob.glob(os.path.join(out, "*_" + tag))):
        for f1 in sorted(glob.glob(os.path.join(d, "node1_*.log"))):
            k = f1.rsplit("_", 1)[1][:-4]
            if "fkill" in tag:
                m = re.search(r"^FAILOVER .*?own_gap_max_us=([0-9.]+)", open(f1).read(), re.M)
                res.append(dict(first_us=float(m.group(1)) if m else None, series=[]))
                continue
            crash = re.search(r"^CRASH id=1 how=\w+ at \S+ s, (\d+) own commits", open(f1).read(), re.M)
            if not crash or int(crash.group(1)) < 499000:
                bad += 1
                continue
            firsts, series = [], []
            for n in (2, 3):
                log = open(os.path.join(d, "node%d_%s.log" % (n, k))).read()
                m = re.search(r"^FAILOVER .*?first_us=([0-9.]+)", log, re.M)
                s = re.search(r"^SERIES id=\d+ ref_s=\S+ bin_us=10 from_us=-2000 v=([0-9,]*)", log, re.M)
                firsts.append(float(m.group(1)) if m else np.inf)
                series.append(np.array([int(x) for x in s.group(1).strip(",").split(",")]) if s else None)
            i = int(np.argmin(firsts))
            res.append(dict(first_us=firsts[i] if firsts[i] < np.inf else None,
                            series=[series[i]] if series[i] is not None else
                            [x for x in series if x is not None][:1]))
    return res, bad


def mu_curve(r):
    v = r["series"][0]                                                    # 10-us bins from -2000 us
    k = int(a.bin_us // 10)
    v = v[:len(v) // k * k].reshape(-1, k).sum(1)
    mid = -2000 + (np.arange(len(v)) + 0.5) * a.bin_us
    return mid / 1e3, v / v[mid < 0].mean()


def median_run(rs, key):
    vals = [r[key] if r[key] is not None else np.inf for r in rs]
    return rs[int(np.argsort(vals)[len(vals) // 2])]


synsus = synsus_runs()
MU = [  # (tag(s), label on the right panel, timeline label or None)
    (["mu_fo_pause_s15_busy"], "Mu:\nleader\npaused", None),
    (["mu_fo_kill_s15_busy", "mu_fo_stop_s15_busy", "mu_fo_kill_released_series"], "Mu:\nleader\ncrash",
     "Mu"),
    (["mu_fo_fkill_released"], "Mu:\nfollower\ncrash", None),
    (["mu_fo_kill_s15_busy_fix", "mu_fo_stop_s15_busy_fix", "mu_fo_kill_s15_busy_fix_series"], "Mu+fix:\nleader\ncrash",
     "Mu+fix"),
    (["mu_fo_fkill_s15_busy_fix"], "Mu+fix:\nfollower\ncrash", None),
]

fig, (ax, bx) = fs.figure("fo_cmp", 1, 2, gridspec_kw=dict(width_ratios=[1.25, 1]))
# the timeline
r = median_run(synsus, "victim_us")
ax.plot(*synsus_curve(r, 0), color=SYNSUS_C, lw=1.2, label="Synsus, a survivor")
ax.plot(*synsus_curve(r, 2), color=SYNSUS_C, lw=1.0, ls="--", label="Synsus, the crashed replica")
for tags, _, tl in MU:
    if not tl:
        continue
    rs = [x for t in tags for x in mu_runs(t)[0] if x["series"]]
    if rs:
        ax.plot(*mu_curve(median_run(rs, "first_us")), color=MU_C, lw=1.2 if "fix" in tl else 1.0,
                ls="-" if "fix" in tl else ":", label=tl + ", leader crash")
ax.axvline(0, color=fs.INK_MUTED, lw=0.7, ls=":")
ax.set_xlim(-0.5, a.xmax_ms)
ax.set_ylim(0, 2.1)          # the new Mu leader drains the requests due during its slow path (~90 us) at ~2x
ax.set_xlabel("Time from the failure (ms)")
ax.set_ylabel("Commit rate / before")
ax.legend(loc="upper right", fontsize=6, frameon=False)

# the recovery times
cats = [("Synsus:\nreplica\ncrash", [x["log_us"] for x in synsus], SYNSUS_C),
        ("Synsus:\nrejoin", [x["victim_us"] for x in synsus], SYNSUS_C)]
for tags, lab, _ in MU:
    rs, bad = [], 0
    for t in tags:
        x, b = mu_runs(t)
        rs += x
        bad += b
    vals = [x["first_us"] if x["first_us"] is not None else NEVER for x in rs]
    cats.append((lab, vals, MU_C))
    print("%-28s %2d valid runs (%d left out): %s" % (lab.replace("\n", " "), len(vals), bad,
          " ".join("never" if v == NEVER else "%.0f" % v for v in sorted(vals))))
for x, (lab, vals, col) in enumerate(cats):
    vals = np.array(vals, float)
    jit = (np.arange(len(vals)) - (len(vals) - 1) / 2) * min(0.05, 0.5 / max(len(vals), 1))
    ok = vals < NEVER
    bx.scatter(x + jit[ok], vals[ok], s=9, color=col, zorder=3, lw=0)
    if (~ok).any():
        bx.scatter(x + jit[~ok], vals[~ok], s=14, color=col, marker="^", zorder=3, lw=0)
    if ok.any():
        med = np.median(vals[ok])
        bx.hlines(med, x - 0.3, x + 0.3, color=col, lw=1.0)
        bx.annotate(("%.0f µs" % med) if med < 1000 else ("%.2f ms" % (med / 1e3)), (x, med), xytext=(0, -3),
                    textcoords="offset points", fontsize=5.5, ha="center", va="top", color=fs.INK_MUTED)
    print("%-28s median %s" % (lab.replace("\n", " "), "%.1f us" % np.median(vals[ok]) if ok.any() else "-"))
bx.axhline(NEVER, color=fs.INK_MUTED, lw=0.5, ls=":")
bx.annotate("never (10 s)", (-0.4, NEVER), fontsize=5.5, ha="left", va="bottom", color=fs.INK_MUTED)
bx.set_yscale("log")
bx.set_ylim(1, 6e7)
bx.set_xlim(-0.5, len(cats) - 0.5)
bx.set_xticks(range(len(cats)))
bx.set_xticklabels([c[0] for c in cats], fontsize=5.5)
bx.set_ylabel("Log stalled / outage (µs)")
fs.save(fig, out, a.name, rect=(0.012, 0, 1, 1))
print("wrote", os.path.join(out, a.name + ".png"))
