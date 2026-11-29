#!/usr/bin/env python3
"""s1_selfint_plot.py - S1 self-interference (EVALUATION.md, C8): the CCDF of a
probe's latency at each load of the hosts' own data path.

  s1_selfint_plot.py RUN_DIR [--part e2e|host_tx|nic_tx|network|host_rx] [--loads 20,40,...]

RUN_DIR is one swsynsus/selfint.sh run (<host>_<load>.log: the probes that host
received, with each part's histogram in 10 ns bins). Both directions are
pooled into one distribution a load: the tail comes from the same host
(S3) in both, its sending thread in one and its receiving thread in the
other, and two panels said the same thing twice.

A LOST probe counts as infinitely late: dropped probes are the ones that met
the worst of the overload, and leaving them out made the overloaded points'
tails look shorter than the sustained ones' (the CCDF of a load with loss
runs flat at the lost fraction to a "lost" column right of the axis and drops
there; the table says "lost" for a quantile that falls on them). Loads the hosts did not sustain (a bulk
direction below 98 % of the offered rate) carry a "*" in the legend.
The x axis of the CCDF is logarithmic, unlike E3's: the range is 2 us to ms.

Writes into results/s1_selfint/ (tag = the run directory's name after its stamp):
  s1_<tag>_<part>_ccdf   the CCDF (log x, log y), one curve a load
  s1_<tag>_table.tsv     per load and part: n, lost, min, p50, p99, p99.9, p99.99, max,
                         and the achieved bulk rates (the lower host's)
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

PARTS = ["e2e", "host_tx", "nic_tx", "network", "host_rx"]
ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
ap.add_argument("run")
ap.add_argument("--part", default="e2e", choices=PARTS)
ap.add_argument("--loads", help="comma-separated subset of the run's loads")
ap.add_argument("--xmax", type=float, help="CCDF x axis limit, us")
ap.add_argument("--size", default="s1_ccdf", help="figstyle size (m_selfint: Section 2's row of four)")
ap.add_argument("--name", help="output name instead of s1_<tag>_<part>_ccdf")
a = ap.parse_args()
OUT = os.path.join(RESULTS, "s1_selfint")


def load(path):
    """{part: {bin_ns: count}}, the SUMMARY dict"""
    h = defaultdict(lambda: defaultdict(int))
    summ = {}
    for line in open(path):
        if line.startswith("HIST "):
            _, part, b, n = line.split()
            h[part][int(b)] += int(n)
        elif line.startswith("SUMMARY "):
            summ = dict(kv.split("=", 1) for kv in line.split()[1:])
    return h, summ


# pooled over the receiving hosts: load -> part -> (bins_us, counts), lost, rates
pool = defaultdict(lambda: defaultdict(lambda: defaultdict(int)))
lost, rates = defaultdict(int), defaultdict(list)
for f in glob.glob(os.path.join(a.run, "*_*.log")):
    m = re.match(r"(.+)_(\d+)\.log$", os.path.basename(f))
    if not m:
        continue
    ld = int(m.group(2))
    h, s = load(f)
    for p, bins in h.items():
        for b, n in bins.items():
            pool[ld][p][b] += n
    lost[ld] += int(s.get("lost", 0))
    rates[ld] += [float(s.get("tx_gbps", 0)), float(s.get("rx_gbps", 0))]
loads = sorted(pool)
if a.loads:
    loads = [ld for ld in loads if ld in {int(x) for x in a.loads.split(",")}]
tag = re.sub(r"^\d{8}_\d{6}_", "", os.path.basename(os.path.normpath(a.run)))
sustained = lambda ld: min(rates[ld]) >= 0.98 * ld


def dist(ld, part):
    """bin centres (us), counts, and the number of probes that never arrived"""
    d = pool[ld][part]
    b = np.array(sorted(d))
    return (b + 5) / 1e3, np.array([d[x] for x in b]), (lost[ld] if part in ("e2e", "network", "host_rx") else 0)


def quant(x, c, nlost, q):
    """quantile q with the lost probes at +inf; None if it falls on them"""
    cum = np.cumsum(c)
    want = q * (cum[-1] + nlost)
    if want > cum[-1]:
        return None
    return x[np.searchsorted(cum, want)]


table = os.path.join(OUT, f"s1_{tag}_table.tsv")
with open(table, "w") as f:
    f.write("run\tload_pct\tpart\tbulk_gbps_min\tsustained\tn\tlost\tmin_us\tp50_us\tp99_us\tp999_us\tp9999_us\tmax_us\n")
    for ld in loads:
        for p in PARTS:
            if p not in pool[ld]:
                continue
            x, c, nl = dist(ld, p)
            qs = [quant(x, c, nl, q) for q in (.5, .99, .999, .9999)]
            f.write("\t".join([os.path.basename(a.run), str(ld), p, "%.1f" % min(rates[ld]), str(int(sustained(ld))),
                               str(c.sum()), str(nl), "%.3f" % x[0]] + ["lost" if v is None else "%.3f" % v for v in qs]
                              + ["lost" if nl else "%.3f" % x[-1]]) + "\n")

# ---- the CCDF: one curve a load, E3's look (but log x: 2 us to ms) ---------
# Lost probes go to a column of their own right of the axis ("lost", past a
# shaded break): a curve with loss runs flat at the lost fraction to that
# column and drops there, so every delivered latency keeps its place on the
# axis and the loss is still counted in the CCDF.
fig, ax = fs.figure(a.size)
n_all = max(dist(ld, a.part)[1].sum() + dist(ld, a.part)[2] for ld in loads)
floor = 0.5 / n_all
xmax = max(dist(ld, a.part)[0][-1] for ld in loads)
x_cap = a.xmax or 10 ** np.ceil(np.log10(xmax * 1.1))      # the axis proper ends at the next decade
x_lost = x_cap * 3.0
for i, ld in enumerate(loads):
    x, c, nl = dist(ld, a.part)
    tot = c.sum() + nl
    ccdf = 1.0 - np.cumsum(c) / tot           # P(latency > x), lost probes never arrive
    style = dict(linewidth=1.6, **fs.variant(i))
    tail = [x_lost] if nl else []
    ax.step(np.concatenate([[x[0]], x, tail]), np.clip(np.concatenate([[1.0], ccdf, [ccdf[-1]] if nl else []]),
            floor, None), where="post", label=f"{ld}%" + ("" if sustained(ld) else "*"), **style)
    if nl:
        ax.plot([x_lost, x_lost], [nl / tot, floor], **style)
ax.set_xscale("log")
ax.set_yscale("log")
ax.set_ylim(1.0 / n_all, 1.3)
ax.set_xlim(1, x_lost * 1.5)
ax.axvspan(x_cap * 1.25, x_lost / 1.25, color=fs.GRID, alpha=0.35, linewidth=0, zorder=0)
decades = [10.0 ** k for k in range(0, int(np.log10(x_cap)) + 1)]
ax.set_xticks(decades + [x_lost])
labels = [f"$10^{{{k}}}$" for k in range(len(decades))]
if a.size != "s1_ccdf":
    labels[-1] = ""            # a quarter-width panel: the last decade's label runs into "lost"
ax.set_xticklabels(labels + ["lost"])
ax.xaxis.set_minor_locator(__import__("matplotlib").ticker.LogLocator(subs="auto", numticks=20))
ax.set_xlabel("Latency (µs)")
ax.set_ylabel("CCDF")
ax.legend(loc="upper right", ncol=2, fontsize=6 if a.size == "s1_ccdf" else 5, handlelength=1.4, columnspacing=0.6, handletextpad=0.3,
          borderaxespad=0.2)   # the empty corner: past 10 us every curve is below 1e-2
name = f"s1_{tag}_{a.part}"
out_name = a.name or name + "_ccdf"
fs.save(fig, OUT, out_name)

print("wrote", os.path.join(OUT, out_name + ".pdf"), "and", table)
print(open(table).read())
