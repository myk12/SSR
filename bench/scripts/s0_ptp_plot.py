#!/usr/bin/env python3
"""s0_ptp_plot.py - the clock figure of the Motivation: every replica's PTP offset from the grandmaster over time.

  s0_ptp_plot.py RUN_DIR [--name s0_ptp] [--guard 50] [--per-second] [--seconds S] [--hist | --cdf [--spread]] [--extremes]

RUN_DIR is one ptp_precision.sh run (node<i>_<host>.csv: seconds, master_offset ns, gmPresent; the grandmaster's
file reads 0 and is drawn as the solid line at 0). One scatter colour a replica, the time in minutes; the dashed
lines are the protocol's guard (+-guard ns). --per-second plots, for every second, the replica's sample of the
largest |offset| with its sign (one point a replica a second whatever the sampling rate); --seconds S keeps only
the first S seconds (to compare runs of different lengths). Writes RUN_DIR/../<name>.{pdf,png} and <name>_table.tsv (per replica: samples,
mean, sd, p50 / p99 / p99.9 / max of |offset|, samples without a grandmaster).
"""
import argparse, glob, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import figstyle as fs

ap = argparse.ArgumentParser()
ap.add_argument("run"); ap.add_argument("--name", default="s0_ptp"); ap.add_argument("--guard", type=float, default=50)
ap.add_argument("--per-second", action="store_true",
                help="plot each replica's sample of the largest |offset| in every second, signed, instead of every sample")
ap.add_argument("--seconds", type=float, default=0, help="only the first SECONDS of the run (0: all)")
ap.add_argument("--hist", action="store_true",
                help="a histogram of the offsets (1-ns bins, log y, a line a replica) instead of offset against time; dashed at the extremes (2026-10-30: Section 2's quarter-width panel, where 150k points over time read as a block)")
ap.add_argument("--cdf", action="store_true",
                help="the CDF of the signed offsets (a line a replica), dashed at the extremes (2026-10-31: the author's choice for Section 2's panel over --hist)")
ap.add_argument("--spread", action="store_true",
                help="with --cdf: one curve, the largest offset between any two replicas (the grandmaster at 0) per Sync; the "
                     "replicas' samples of one Sync are paired by their PHC stamp (column 4, nearest within half a period)")
ap.add_argument("--extremes", action="store_true",
                help="dashed lines at the largest positive and negative offset of any replica, labelled, instead of the guard")
a = ap.parse_args()
files = sorted(glob.glob(os.path.join(a.run, "node*_*.csv")), key=lambda f: int(re.search(r"node(\d+)_", f).group(1)))
data = []
for f in files:
    d = np.loadtxt(f, comments="#", ndmin=2)
    if not len(d) or not np.any(d[:, 1]):
        continue                                   # the grandmaster: 0 by definition
    if a.seconds:
        d = d[d[:, 0] < a.seconds]
    data.append((int(re.search(r"node(\d+)_", f).group(1)), d))

fig, ax = fs.figure(a.name)
rows = []
if a.cdf and a.spread:
    # one row per Sync of the first replica; the others' samples of the same Sync are the nearest by PHC time (they
    # sample ~0.6 ms apart at 128 Hz, a period of 7.8 ms), read as integers (float64 holds the PHC only to 256 ns)
    phc = [np.loadtxt(f, comments="#", usecols=3, dtype=np.int64, ndmin=1) for f in files]
    phc = {int(re.search(r"node(\d+)_", f).group(1)): p for f, p in zip(files, phc)}
    t0 = data[0][1]; p0 = phc[data[0][0]][:len(t0)]
    hi = t0[:, 1].copy(); lo = t0[:, 1].copy(); ok = np.ones(len(t0), bool)
    half = np.median(np.diff(p0)) / 2
    for node, d in data[1:]:
        p = phc[node][:len(d)]
        i = np.clip(np.searchsorted(p, p0), 1, len(p) - 1)
        j = np.where(np.abs(p[i] - p0) < np.abs(p[i - 1] - p0), i, i - 1)
        ok &= np.abs(p[j] - p0) < half
        hi = np.maximum(hi, d[j, 1]); lo = np.minimum(lo, d[j, 1])
    sp = (np.maximum(hi, 0) - np.minimum(lo, 0))[ok]           # the grandmaster's offset is 0
    v = np.sort(sp)
    ax.plot(v, np.arange(1, len(v) + 1) / len(v), drawstyle="steps-post", color=fs.SLOTS[0], lw=1.2)
    ax.axvline(v[-1], color=fs.INK_MUTED, linewidth=0.6, linestyle="--", zorder=1)
    ax.text(v[-1], 0.10, "max %.0f ns " % v[-1], transform=ax.get_xaxis_transform(), ha="right", va="top", fontsize=5,
            color=fs.INK_MUTED)
    ax.set_xlim(0, v[-1] + 3); ax.set_ylim(0, 1); ax.set_yticks([0, 0.25, 0.5, 0.75, 1], ["0", "", "0.5", "", "1"])
    ax.set_xlabel("Max offset (ns)"); ax.set_ylabel("CDF")
    print("spread: Syncs %d (unpaired %d) mean %.1f p50 %.0f p99 %.0f p99.9 %.0f max %.0f"
          % (len(v), (~ok).sum(), v.mean(), *np.percentile(v, [50, 99, 99.9]), v[-1]))
    for node, d in data:
        m = np.abs(d[:, 1])
        rows.append((node, len(m), d[:, 1].mean(), d[:, 1].std(), np.percentile(m, 50), np.percentile(m, 99),
                     np.percentile(m, 99.9), m.max(), int((d[:, 2] == 0).sum())))
elif a.cdf:
    allo = np.concatenate([d[:, 1] for _, d in data])
    lim = np.abs(allo).max() + 3
    for k, (node, d) in enumerate(data):
        v = np.sort(d[:, 1])
        ax.plot(v, np.arange(1, len(v) + 1) / len(v), drawstyle="steps-post", color=fs.SLOTS[k], lw=1.4 - 0.6 * k,
                linestyle="-" if k == 0 else (0, (3, 1.5)), label="replica %d" % node)   # the replicas coincide: wide solid under narrow dashed
        m = np.abs(d[:, 1])
        rows.append((node, len(m), d[:, 1].mean(), d[:, 1].std(), np.percentile(m, 50), np.percentile(m, 99),
                     np.percentile(m, 99.9), m.max(), int((d[:, 2] == 0).sum())))
    for x, ha, y in ((allo.min(), "left", 0.97), (allo.max(), "right", 0.10)):
        ax.axvline(x, color=fs.INK_MUTED, linewidth=0.6, linestyle="--", zorder=1)
        ax.text(x, y, " %+.0f ns " % x, transform=ax.get_xaxis_transform(), ha=ha, va="top", fontsize=5,
                color=fs.INK_MUTED)
    ax.set_xlim(-lim, lim); ax.set_ylim(0, 1); ax.set_yticks([0, 0.25, 0.5, 0.75, 1], ["0", "", "0.5", "", "1"])
    ax.set_xlabel("Offset from GM (ns)"); ax.set_ylabel("CDF")
    ax.legend(loc="upper left", bbox_to_anchor=(0.0, 0.88), fontsize=5, frameon=False, handlelength=1.2, borderaxespad=0.1)
elif a.hist:
    allo = np.concatenate([d[:, 1] for _, d in data])
    lim = np.abs(allo).max() + 5
    bins = np.arange(-lim - 0.5, lim + 1.5, 1)
    for k, (node, d) in enumerate(data):
        h, e = np.histogram(d[:, 1], bins)
        ax.step((e[:-1] + e[1:]) / 2, h / h.sum(), where="mid", color=fs.SLOTS[k], lw=0.9, label="replica %d" % node)
        m = np.abs(d[:, 1])
        rows.append((node, len(m), d[:, 1].mean(), d[:, 1].std(), np.percentile(m, 50), np.percentile(m, 99),
                     np.percentile(m, 99.9), m.max(), int((d[:, 2] == 0).sum())))
    for x, ha in ((allo.min(), "left"), (allo.max(), "right")):
        ax.axvline(x, color=fs.INK_MUTED, linewidth=0.6, linestyle="--", zorder=1)
        ax.text(x, 0.97, " %+.0f ns " % x, transform=ax.get_xaxis_transform(), ha=ha, va="top", fontsize=5,
                color=fs.INK_MUTED)
    ax.set_yscale("log")
    ax.set_ylim(0.5 / max(len(d) for _, d in data), 1)
    ax.set_xlim(-lim, lim)
    ax.set_xlabel("Offset from GM (ns)"); ax.set_ylabel("Fraction of samples")
    ax.legend(loc="lower center", fontsize=5, frameon=False, handlelength=1.2, borderaxespad=0.1)
else:
    # all replicas' points in one random order: drawn replica by replica, the last one covered the others
    T, Y, C = [], [], []
    for k, (node, d) in enumerate(data):
        if a.per_second:
            sec = d[:, 0].astype(int)
            o = np.lexsort((np.abs(d[:, 1]), sec))      # by second, then |offset|: each second's last is its extreme
            last = np.r_[sec[o][1:] != sec[o][:-1], True]
            t_k, y_k = (sec[o][last] + 0.5) / 60, d[o, 1][last]
        else:
            t_k, y_k = d[:, 0] / 60, d[:, 1]
        T.append(t_k); Y.append(y_k); C += [fs.SLOTS[k]] * len(t_k)
        ax.scatter([], [], s=6, color=fs.SLOTS[k], label="replica %d" % node)
    T, Y, C = np.concatenate(T), np.concatenate(Y), np.array(C)
    o = np.random.default_rng(1).permutation(len(T))
    ax.scatter(T[o], Y[o], s=1.2 if a.per_second else 0.5, c=C[o], linewidths=0, alpha=0.8 if a.per_second else 0.6, rasterized=True)
    for k, (node, d) in enumerate(data):
        off, gm = d[:, 1], d[:, 2]
        m = np.abs(off)
        rows.append((node, len(off), off.mean(), off.std(), np.percentile(m, 50), np.percentile(m, 99),
                     np.percentile(m, 99.9), m.max(), int((gm == 0).sum())))
    if a.extremes:
        hi, lo = max(d[:, 1].max() for _, d in data), min(d[:, 1].min() for _, d in data)
        for y, va in ((hi, "bottom"), (lo, "top")):
            ax.axhline(y, color=fs.INK_MUTED, linewidth=0.6, linestyle="--", zorder=1)
            ax.text(0.995, y, "max %+.0f ns " % y if y > 0 else "min %+.0f ns " % y, transform=ax.get_yaxis_transform(),
                    ha="right", va=va, fontsize=6, color=fs.INK_MUTED)
    else:
        for y in (a.guard, -a.guard):
            ax.axhline(y, color=fs.INK_MUTED, linewidth=0.6, linestyle="--", zorder=1)
        ax.text(0.995, a.guard, "guard ", transform=ax.get_yaxis_transform(), ha="right", va="bottom", fontsize=6, color=fs.INK_MUTED)
    ax.axhline(0, color=fs.INK, linewidth=0.8, zorder=3, label="grandmaster")
    lim = max(r[7] for r in rows) * 1.25 if a.extremes else max(a.guard * 1.3, max(r[7] for r in rows) * 1.1)
    ax.set_ylim(-lim, lim)
    ax.set_xlim(0, max(d[:, 0].max() for _, d in data) / 60)
    ax.set_xlabel("Time (min)"); ax.set_ylabel("Offset from GM (ns)")
    leg = ax.legend(loc="lower center", ncol=len(rows) + 1, fontsize=5.5, markerscale=1, handletextpad=0.1, columnspacing=0.8,
                    frameon=False, bbox_to_anchor=(0.5, 1.0))
out = os.path.dirname(os.path.abspath(a.run.rstrip("/")))
fs.save(fig, out, a.name)
with open(os.path.join(out, a.name + "_table.tsv"), "w") as f:
    f.write("replica\tsamples\tmean_ns\tsd_ns\tp50_abs_ns\tp99_abs_ns\tp999_abs_ns\tmax_abs_ns\tno_gm\n")
    for r in rows:
        f.write("%d\t%d\t%.2f\t%.2f\t%.0f\t%.0f\t%.0f\t%.0f\t%d\n" % r)
        print("replica %d: n %d mean %.1f sd %.1f |off| p50 %.0f p99 %.0f p99.9 %.0f max %.0f no-gm %d" % r)
print(os.path.join(out, a.name + ".png"))
