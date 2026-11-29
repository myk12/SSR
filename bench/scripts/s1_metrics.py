#!/usr/bin/env python3
"""s1_metrics.py - S1 beyond the latency CCDF (EVALUATION.md S1a): how often a
timing bound breaks (per second), and in a table where the lateness went, the loops, the clock.

  s1_metrics.py RUN_DIR [--bounds 10,50,100,500] [--merge-us 1000]

RUN_DIR is one swsynsus/selfint.sh run of selfint with LATE / LOST / GAP lines.
Writes into results/s1_selfint/ (tag = the run directory's name after its stamp):

  s1_<tag>_violations  bound violations per second against the load, a line a
                       bound B, and s1_<tag>_violations.tsv (with the mean time
                       between them). A synchronous round halts at its first
                       late message, so what decides is how often B is broken,
                       not by how many probes: the probes later than B (LATE)
                       and the lost ones (LOST, both directions pooled) are
                       sorted by their scheduled time, and two of them less
                       than --merge-us apart are one violation (one stall makes
                       50 late probes a ms). A point with none is censored:
                       hollow, at 1 / window (an upper bound). Grey: a load the
                       hosts did not sustain.
  s1_<tag>_metrics.tsv everything per load (and per host for the clock and the
                       loops): violations and mean time between them per bound,
                       where the late probes' lateness went (probes later than
                       the smallest bound: the sender started late, the receiver
                       was not polling, it was polling and the completion was
                       not there, NIC TX + network; fractions of the summed
                       lateness), loop gaps > 5 us per second and the longest,
                       PHC read window p50 / p99 / max, clk_err p99 / max,
                       dropped clock samples, PTP worst offset.
"""
import argparse
import glob
import os
import re
import sys
from collections import defaultdict

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import figstyle as fs  # noqa: E402
from runs import RESULTS  # noqa: E402

ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
ap.add_argument("run")
ap.add_argument("--bounds", default="10,50,100,500", help="us")
ap.add_argument("--merge-us", type=float, default=1000)   # ~ one recovery (E5 F1: 1.06 ms): later breaks fall into it
a = ap.parse_args()
OUT = os.path.join(RESULTS, "s1_selfint")
bounds = [float(x) for x in a.bounds.split(",")]
tag = re.sub(r"^\d{8}_\d{6}_", "", os.path.basename(os.path.normpath(a.run)))
short = lambda h: h.replace("replica-s", "")


def hq(hist, q):
    if not hist:
        return float("nan")
    b = np.array(sorted(hist)); c = np.array([hist[x] for x in b])
    cum = np.cumsum(c)
    return (b[min(np.searchsorted(cum, q * cum[-1]), len(b) - 1)] + 5) / 1e3


runs = defaultdict(dict)          # load -> host -> parsed
for f in glob.glob(os.path.join(a.run, "*_*.log")):
    m = re.match(r"(.+)_(\d+)\.log$", os.path.basename(f))
    if not m:
        continue
    d = dict(late=[], lost=[], gap={"rx": [], "tx": []}, hist=defaultdict(lambda: defaultdict(int)), summ={})
    for line in open(f):
        w = line.split()
        if not w:
            continue
        if w[0] == "LATE":
            d["late"].append([int(x) for x in w[1:6]])
        elif w[0] == "LOST":
            d["lost"].append(int(w[1]))
        elif w[0] == "GAP":
            if int(w[3]) < 1 << 62:      # older selfint: a step back of the mapped clock wrapped round
                d["gap"][w[1]].append((int(w[2]), int(w[3])))
        elif w[0] == "HIST":
            d["hist"][w[1]][int(w[2])] += int(w[3])
        elif w[0] == "SUMMARY":
            d["summ"] = dict(kv.split("=", 1) for kv in w[1:])
    runs[int(m.group(2))][m.group(1)] = d
loads = sorted(runs)
hosts = sorted({h for ld in loads for h in runs[ld]})
secs = {}
for ld in loads:   # the counted window: the e2e samples of one direction x the probe period
    n = sum(runs[ld][hosts[0]]["hist"]["e2e"].values()) + int(runs[ld][hosts[0]]["summ"].get("lost", 0))
    secs[ld] = n * 20e-6
ptp = {}
for ld in loads:
    p = os.path.join(a.run, f"ptp_{ld}.txt")
    vals = [int(x) for x in re.findall(r" max +(\d+)", open(p).read())] if os.path.exists(p) else []
    ptp[ld] = max(vals) if vals else None


def episodes(ld, B):
    """bound violations of the pooled directions, merged into episodes"""
    t = [e[0] for h in hosts for e in runs[ld][h]["late"] if e[1] > B * 1e3]
    t += [x for h in hosts for x in runs[ld][h]["lost"]]
    t = np.sort(np.array(t, dtype=np.int64))
    if len(t) == 0:
        return 0, 0
    return int(1 + np.sum(np.diff(t) > a.merge_us * 1e3)), len(t)


ep = {(ld, B): episodes(ld, B) for ld in loads for B in bounds}

# where the late probes' lateness went: sender late, receiver not polling,
# delivery to memory, NIC TX + network (sums over the probes later than the smallest bound)
causes = {}
for ld in loads:
    s = np.zeros(4)
    for h in hosts:
        for t, e2e, htx, hrx, rxth in runs[ld][h]["late"]:
            if e2e <= bounds[0] * 1e3:
                continue
            s += [htx, rxth, hrx - rxth, max(e2e - htx - hrx, 0)]
    causes[ld] = s / s.sum() if s.sum() > 0 else s

with open(os.path.join(OUT, f"s1_{tag}_metrics.tsv"), "w") as f:
    f.write("run\tload_pct\t" + "\t".join(f"episodes_{B:g}us\tper_s_{B:g}us\tmtbv_s_{B:g}us" for B in bounds)
            + "\tfrac_sender_late\tfrac_receiver_not_polling\tfrac_delivery_to_memory\tfrac_nic_tx_network" + "\tptp_worst_ns\n")
    for ld in loads:
        row = [os.path.basename(a.run), str(ld)]
        for B in bounds:
            n = ep[(ld, B)][0]
            row += [str(n), "%.3g" % (n / secs[ld]), "%.3g" % (secs[ld] / n) if n else "inf"]
        row += ["%.3f" % x for x in causes[ld]] + [str(ptp[ld])]
        f.write("\t".join(row) + "\n")
    f.write("\nrun\tload_pct\thost\tgaps_rx_per_s\tgap_rx_max_us\tgaps_tx_per_s\tgap_tx_max_us\trx_loop_p99999_us\t"
            "phc_window_p50_us\tphc_window_p99_us\tphc_window_max_us\tclk_err_p99_us\tclk_err_max_us\tclk_samples\tclk_dropped\n")
    for ld in loads:
        for h in hosts:
            d = runs[ld][h]
            g = d["gap"]
            f.write("\t".join([os.path.basename(a.run), str(ld), short(h),
                               "%.2f" % (len(g["rx"]) / secs[ld]), "%.1f" % (max([x[1] for x in g["rx"]], default=0) / 1e3),
                               "%.2f" % (len(g["tx"]) / secs[ld]), "%.1f" % (max([x[1] for x in g["tx"]], default=0) / 1e3),
                               "%.3f" % hq(d["hist"]["rx_loop"], .99999),
                               "%.3f" % hq(d["hist"]["phc_window"], .5), "%.3f" % hq(d["hist"]["phc_window"], .99),
                               d["summ"].get("phcw_max", ""), "%.3f" % hq(d["hist"]["clk_err"], .99),
                               d["summ"].get("clkerr_max", ""), d["summ"].get("clk_samples", ""),
                               d["summ"].get("clk_dropped", "")]) + "\n")

# ---- violations per second, and the table -----------------------------------
# A point with no violation is censored: fewer than one in the counted window;
# drawn hollow at 1 / window (an upper bound), "<" in the table. Loads the
# hosts did not sustain carry a grey band.
sustained = lambda ld: min(float(runs[ld][h]["summ"].get(k, 0)) for h in hosts for k in ("tx_gbps", "rx_gbps")) >= 0.98 * ld
with open(os.path.join(OUT, f"s1_{tag}_violations.tsv"), "w") as f:
    f.write("load_pct\tbulk_gbps_min\t" + "\t".join(f"violations_{B:g}us\tper_s_{B:g}us\tmtbv_s_{B:g}us" for B in bounds) + "\n")
    for ld in loads:
        bulk = min(float(runs[ld][h]["summ"].get(k, 0)) for h in hosts for k in ("tx_gbps", "rx_gbps"))
        cells = []
        for B in bounds:
            n = ep[(ld, B)][0]
            cells += [str(n), "%.3g" % (n / secs[ld]) if n else "<%.2g" % (1 / secs[ld]),
                      "%.3g" % (secs[ld] / n) if n else ">%.0f" % secs[ld]]
        f.write("%d\t%.1f\t" % (ld, bulk) + "\t".join(cells) + "\n")
fig, ax = fs.figure("s1_violations")
for i, B in enumerate(bounds):
    ys = [ep[(ld, B)][0] / secs[ld] if ep[(ld, B)][0] else 1 / secs[ld] for ld in loads]
    c, m = fs.SLOTS[i], fs.VARIANT_MARKERS[i]
    ax.plot(loads, ys, color=c, linestyle=fs.VARIANT_STYLES[i], linewidth=1.2, marker=m, markersize=fs.MARKER_SIZE,
            label=f"{B:g} µs")
    cens = [(ld, y) for ld, y in zip(loads, ys) if not ep[(ld, B)][0]]       # censored: hollow
    if cens:
        ax.plot(*zip(*cens), marker=m, markersize=fs.MARKER_SIZE, color=c, markerfacecolor="white", linestyle="none")
step = loads[1] - loads[0] if len(loads) > 1 else 10
for ld in loads:
    if not sustained(ld):
        ax.axvspan(ld - step / 2, ld + step / 2, color=fs.GRID, alpha=0.35, linewidth=0, zorder=0)
ax.set_yscale("log")
ax.set_xlim(loads[0] - step / 2, loads[-1] + step / 2)
ax.set_xticks(loads)
ax.set_xlabel("Load (% of 100 Gb/s)")
ax.set_ylabel("Violations per second")
ax.set_ylim(top=max(ep[(ld, B)][0] / secs[ld] for ld in loads for B in bounds) * 60)    # room for the legend above
ax.legend(loc="upper left", ncol=2, fontsize=6, handlelength=1.6, columnspacing=0.5, handletextpad=0.3,
          borderaxespad=0.2)
fs.save(fig, OUT, f"s1_{tag}_violations")
print(open(os.path.join(OUT, f"s1_{tag}_violations.tsv")).read())
