#!/usr/bin/env python3
"""e89_plot.py - E8 (bursty arrivals) and E9 (a slow node): latency CCDFs of Synsus and Waverunner (2026-10-17).

    e89_plot.py [--loads 15,30,45] [--bursts 1,4,16,64] [--stalls 0,0.5,1,2,5]

E8, results/e8_burst/<stamp>_{synsus,wvr}_k<K>: the same mean load in Mops/s (15 commands a request) offered as a
compound Poisson process, K requests at each arrival instant (synsus-bench / wvr-bench --burst K); every Synsus node
proposes a third of it, Waverunner's leader all of it (wvr-bench, no control plane, as E1). One panel a load;
Synsus is every node's own requests together, Waverunner the leader's.
E9, results/e9_slow_node/<stamp>_{synsus,wvr}_d<D>: 30 Mops/s, Poisson; one replica's host software (S3: Synsus's
synsus-bench + synsusd, Waverunner's wvr-raft, a follower) frozen D ms every 100 ms (stall_inject.py). The latency is
the OTHER replicas': Synsus's nodes on S1 and S4, Waverunner's leader (S1). Waverunner runs with its control plane
(wvr-raft): without it a hardware halt is never recovered. Synsus runs E1's configuration (watchdog_ms 5: a host
silent for 5 ms leaves and is brought back); synsus_d5_wd50 is the 5-ms stall with watchdog_ms 50.
Latencies above a histogram's range count at the run's maximum (the CCDF's last step). Writes e8_burst.{pdf,png}
and e9_slow_node.{pdf,png} into each experiment's directory and e89_table.tsv into e9's.
"""
import argparse, glob, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import figstyle as fs
from runs import RESULTS

ap = argparse.ArgumentParser()
ap.add_argument("--loads", default="15,30,45")
ap.add_argument("--bursts", default="1,4,16,64")
ap.add_argument("--stalls", default="0,0.5,1,2,5")
a = ap.parse_args()
LOADS = [int(x) for x in a.loads.split(",")]
BURSTS = [int(x) for x in a.bursts.split(",")]
STALLS = a.stalls.split(",")
COL = {"Synsus": fs.SYSTEMS["Synsus"]["color"], "Waverunner": fs.SYSTEMS["Waverunner"]["color"]}


def newest(exp, tag):
    ds = sorted(glob.glob(os.path.join(RESULTS, exp, "2026*_" + tag)))
    return ds[-1] if ds else None


def hist(files):
    """(latency in us, counts) of the merged histograms, the overflow at the largest maximum"""
    bins, over, mx = {}, 0, 0
    for f in files:
        for line in open(f):
            if line.startswith("#"):
                w = line.split()
                if "over" in w:
                    over += int(w[w.index("over") + 1]); mx = max(mx, int(w[w.index("max") + 1]))
                continue
            if line.strip():
                lo, n = line.split()
                bins[int(lo)] = bins.get(int(lo), 0) + int(n)
    if not bins:
        return None
    if over:
        bins[max(mx, max(bins))] = bins.get(max(mx, max(bins)), 0) + over
    k = np.array(sorted(bins), dtype=float)
    return k / 1e3, np.array([bins[x] for x in sorted(bins)], dtype=float)


def rejected(d, load, hosts=None):
    rows = [l.rstrip("\n").split("\t") for l in open(os.path.join(d, "sweep.tsv"))]
    head, rows = rows[0], [dict(zip(rows[0], r)) for r in rows[1:]]
    rows = [r for r in rows if r["load_pct"] == str(load) and (hosts is None or r["host"] in hosts)]
    # not committed: 1 - committed / offered (rejected at a full ring, or lost to a halt); the benches' own
    # `proposed` columns differ (wvr-raft's includes the rejected requests, synsus-bench's and wvr-bench's do not)
    off = sum(float(r["offered_rps"]) for r in rows)
    com = sum(float(r["committed_rps"]) for r in rows)
    return max(0.0, 100 * (1 - com / max(1.0, off)))


def q(x, w, p):
    c = np.cumsum(w) / w.sum()
    return x[min(np.searchsorted(c, p), len(x) - 1)]


def ccdf(ax, h, **kw):
    x, w = h
    y = 1 - np.cumsum(w) / w.sum()
    ax.step(x, np.maximum(y, 1e-9), where="post", **kw)


table = []


def row(exp, sysname, cond, load, d, h, rej):
    x, w = h
    table.append((exp, sysname, cond, load, "%.2f" % ((x * w).sum() / w.sum()),
                  "%.2f" % q(x, w, .5), "%.2f" % q(x, w, .99), "%.2f" % q(x, w, .999), "%.2f" % q(x, w, .9999),
                  "%.1f" % x[-1], "%.3f" % rej, "%.0f" % w.sum(), os.path.basename(d)))


def style_axes(ax, title):
    ax.set_xscale("log"); ax.set_yscale("log"); ax.set_ylim(1e-6, 1.5)
    ax.set_xlabel("Commit latency (µs)"); ax.set_title(title, fontsize=8)


# ---- E8: bursts ----
fig, axs = fs.figure("e1_cdf", 1, len(LOADS), sharey=True, squeeze=False)
for j, L in enumerate(LOADS):
    ax = axs[0][j]
    for sysname, tag in (("Synsus", "synsus_k%d"), ("Waverunner", "wvr_k%d")):
        for i, K in enumerate(BURSTS):
            d = newest("e8_burst", tag % K)
            if not d:
                continue
            files = glob.glob(os.path.join(d, "*_%d.hist" % L))
            h = hist(files)
            if not h:
                continue
            ccdf(ax, h, color=COL[sysname], linestyle=fs.VARIANT_STYLES[i % 5], linewidth=1.0,
                 label="%s, K = %d" % (sysname, K))
            row("E8", sysname, "K=%d" % K, L, d, h, rejected(d, L))
    style_axes(ax, "%d Mops/s" % L)
axs[0][0].set_ylabel("CCDF")
hs, ls = axs[0][0].get_legend_handles_labels()
fig.legend(hs, ls, loc="upper center", ncol=len(BURSTS), fontsize=6, bbox_to_anchor=(0.5, 1.0))
d8 = os.path.join(RESULTS, "e8_burst")
fs.save(fig, d8, "e8_burst", rect=(0, 0, 1, 0.80))

# ---- E9: a slow node ----
fig, axs = fs.figure("e1_cdf_pair", 1, 2, sharey=True, squeeze=False)
for j, (sysname, tag, hosts) in enumerate((("Synsus", "synsus_d%s", ("replica-s1", "replica-s4")),
                                           ("Waverunner", "wvr_d%s", ("replica-s1",)))):
    ax = axs[0][j]
    for i, D in enumerate(STALLS):
        d = newest("e9_slow_node", tag % D.replace(".", "p"))      # run_dir.sh takes no dot in a tag: 0.5 -> 0p5
        if not d:
            continue
        files = [f for f in glob.glob(os.path.join(d, "*_30.hist")) if os.path.basename(f).split("_")[0] in hosts]
        h = hist(files)
        if not h:
            continue
        ccdf(ax, h, color=COL[sysname], linestyle=fs.VARIANT_STYLES[i % 5], linewidth=1.0,
             label="no stall" if D == "0" else "%s ms / 100 ms" % D)
        row("E9", sysname, "D=%sms" % D, 30, d, h, rejected(d, 30, hosts))
    if sysname == "Synsus":       # the 5-ms stall with the host watchdog above it (no leave / rejoin a stall)
        d = newest("e9_slow_node", "synsus_d5_wd50")
        files = d and [f for f in glob.glob(os.path.join(d, "*_30.hist")) if os.path.basename(f).split("_")[0] in hosts]
        h = files and hist(files)
        if h:
            ccdf(ax, h, color="#7fa7dc", linestyle="-", linewidth=1.0, label="5 ms / 100 ms, watchdog 50 ms")
            row("E9", sysname, "D=5ms,wd50", 30, d, h, rejected(d, 30, hosts))
    style_axes(ax, sysname + (" (nodes on S1, S4)" if sysname == "Synsus" else " (leader, S1)"))
axs[0][0].set_ylabel("CCDF")
# one legend for both panels: the line style is the stall, the colour the system
from matplotlib.lines import Line2D
hs = [Line2D([], [], color=fs.INK, linestyle=fs.VARIANT_STYLES[i % 5], linewidth=1.0) for i in range(len(STALLS))]
ls = ["no stall" if D == "0" else "%s ms" % D for D in STALLS]
hs.append(Line2D([], [], color="#7fa7dc", linewidth=1.0)); ls.append("Synsus, 5 ms, watchdog 50 ms")
fig.legend(hs, ls, loc="upper center", ncol=3, fontsize=6, bbox_to_anchor=(0.5, 1.0), title="stall every 100 ms on S3",
           title_fontsize=6)
d9 = os.path.join(RESULTS, "e9_slow_node")
fs.save(fig, d9, "e9_slow_node", rect=(0, 0, 1, 0.72))

with open(os.path.join(d9, "e89_table.tsv"), "w") as f:
    f.write("exp\tsystem\tcondition\tload_mops\tmean\tp50\tp99\tp999\tp9999\tmax\tnot_committed_pct\tn\trun\n")
    for r in table:
        f.write("\t".join(map(str, r)) + "\n")
        print("%-3s %-10s %-8s %3s Mops/s  mean %8s p50 %8s p99 %8s p99.9 %9s p99.99 %9s max %10s lost %7s%%" % r[:11])
