#!/usr/bin/env python3
"""e4_plot.py - E4, the host data paths: how the host moves requests and decisions is orthogonal
to the protocol, and the host path can be optimised freely (EVALUATION.md E4).

    e4_plot.py [--cmd-bytes N] [--label TEXT]

The only experiment on a path other than zero-copy; every other experiment is
zero-copy. Four paths (synsus-bench --mode, named by runs.PATH_NAME), the kernel
one optimised a step at a time:

  kernel                      copy      write() / read(); write() reads
                                        PROP_PRODUCER, PROP_CONSUMER and
                                        PROP_STATUS on every call; read() is
                                        woken by a poller sleeping 5-10 us
  kernel + lazy TX            copyfast  write() reads a register only when the
                                        ring looks full (SYNSUS_TX_MODE_LAZY)
  kernel + lazy TX + busy RX  copybusy  and the poller spins (poll_us = 0) on a
                                        core of its own
  + batching                  copybatch write() takes every request already due
                                        (one call, one doorbell), read() returns
                                        every round already decided, and the
                                        reader polls read() itself (O_NONBLOCK):
                                        what is left is the copy of the payload
  zero-copy                   zc        the rings are mmap()ed: entries +
                                        doorbell, the verdict ring polled in place

The runs are in results/e4_host_path, tagged PATH_sweep (sweep.sh
e4_host_path/zc_sweep ...; SYNSUS_MODE=copy / copyfast / copybusy / copybatch for copy_sweep /
lazy_sweep / busy_sweep / batch_sweep)
and PATH_cdf (collect.sh e4_host_path/zc_cdf 60 250000, likewise); each figure
takes the newest run of each tag (runs.py):

  e4_sweep   mean latency against the log's throughput (as e1_plot.py), one
             colour a path; saturated points left out
             (runs.sweep_points). From zc_sweep, copy_sweep, lazy_sweep, busy_sweep.
             Where each path saturates is where its single writer does. The
             axis stops at --ymax (80 us).
  e4_cdf     at 4000 req/s per node, where the paths differ: the CDF of each
             path's host time, (t0 -> t_db) + (t5 -> t6), linear x to the
             largest p99.9 (the kernel paths' tail reaches ms; e4_cdf.tsv has
             it). From zc_cdf, copy_cdf, lazy_cdf, busy_cdf. The dataplane (t_db -> t5)
             is identical on every path to 20 ns and is not drawn: e4_cdf.tsv
             and the caption carry it.

Writes e4_sweep.pdf / .png + e4_sweep.tsv and e4_cdf.pdf / .png + e4_cdf.tsv
into results/e4_host_path/ (figstyle SIZES).
"""
import argparse, os
import numpy as np
from runs import exp_dir, run_dir, sweep_points, run_mode, frag_bytes, PATH_NAME
import figstyle as fs
from e3_breakdown import load, col

SWEEPS = ("zc_sweep", "copy_sweep", "lazy_sweep", "busy_sweep", "batch_sweep")
CDFS = ("zc_cdf", "copy_cdf", "lazy_cdf", "busy_cdf", "batch_cdf")

ap = argparse.ArgumentParser()
ap.add_argument("--cmd-bytes", type=int, default=64)
ap.add_argument("--label", default="")
ap.add_argument("--ymax", type=float, default=80.0,
                help="e4_sweep's latency axis limit (us): a path's last point before it saturates runs off the top")
ap.add_argument("--exp", default="e4_host_path", help="the experiment directory under $SYNSUS_RESULTS")
ap.add_argument("--prefix", default="e4", help="the figures' and tables' file names: PREFIX_sweep, PREFIX_cdf")
ap.add_argument("--ccdf", action="store_true", help="PREFIX_ccdf: 1 - CDF of the host time on log axes (the tail to "
                "the max, which the linear CDF cuts at p99.9), instead of PREFIX_cdf")
ap.add_argument("--half", action="store_true", help="PREFIX_sweep at e3_phase's size (figstyle e4_sweep_half), the legend "
                "above the axes in two columns as PREFIX_cdf's (2026-11-28, the author: beside the phase figure in one row)")
a = ap.parse_args()
EXP = a.exp
name_of = lambda d: PATH_NAME.get(run_mode(d), run_mode(d))
# the legends' names: short enough to sit inside the axes; each kernel step adds
# to the one before ("+ lazy TX" = kernel + lazy TX, "+ busy RX" = and busy RX),
# the caption spells them out (the tables keep runs.PATH_NAME)
# (2026-11-22, the author: the first path is "vanilla", not "kernel": the next three go through the kernel too)
SHORT = {"zc": "zero-copy", "copy": "vanilla", "copyfast": "+ lazy TX", "copybusy": "+ busy RX", "copybatch": "+ batching"}
short_of = lambda d: SHORT.get(run_mode(d), run_mode(d))


def legend_zc_last(ax, **kw):
    """The legend with zero-copy in the last row (2026-11-22, the author: the kernel path and its steps first, in the
    order they are added, zero-copy as the last step); the colours stay with the paths."""
    h, l = ax.get_legend_handles_labels()
    order = [k for k in range(len(l)) if l[k] != SHORT["zc"]] + [k for k in range(len(l)) if l[k] == SHORT["zc"]]
    top = kw.pop("top", None)
    if kw.pop("inside", False):    # Fig. 16 inside again (2026-11-28, the author), rows as on top
        hh, ll = fs.row_major([h[k] for k in order], [l[k] for k in order], kw["ncol"])
        return fs.in_legend(ax, hh, ll, **kw)
    if top is not None:     # rows vanilla / + lazy TX / + busy RX, then + batching / + zero-copy (2026-11-23)
        hh, ll = fs.row_major([h[k] for k in order], [l[k] for k in order], kw["ncol"])
        fs.top_legend(top, hh, ll, **kw)
    else:
        ax.legend([h[k] for k in order], [l[k] for k in order], **kw)

# ---- e4_sweep: latency against throughput, one colour a path ---------------
fig, ax = fs.figure("e4_sweep_half" if a.half else "e4_sweep")       # the size table keeps the old names
xmax = ymax = 0.0
rows = []
for i, e in enumerate(SWEEPS):
    d = run_dir(EXP, e)
    print("run:", d)
    name = name_of(d)
    cmds_per_frag = frag_bytes(d) // a.cmd_bytes
    allp = sweep_points(d)[0]
    pts = [p for p in allp if not p["saturated"] and p["nodes"]]
    xs = [p["frag"] * cmds_per_frag / 1e6 for p in pts]
    # 2026-11-28 (the author): the vanilla path as in the CDF, a grey line without a legend entry, named beside it
    van = run_mode(d) == "copy"
    if van:
        line, = ax.plot(xs, [p["mean"] for p in pts], color=fs.GRID, linewidth=1.4, label="_" + short_of(d))
    else:
        line, = fs.variant_line(ax, xs, [p["mean"] for p in pts], i, "mean", label=short_of(d))
    # A path that saturated within its sweep: past its last sustained point the
    # producer falls behind for good and the latency grows without bound, so the
    # curve goes straight up there (clipped by the axis) instead of stopping.
    if pts and any(p["saturated"] for p in allp if p["load"] > pts[-1]["load"]):
        ax.plot([xs[-1], xs[-1]], [pts[-1]["mean"], 1e6], color=line.get_color(),
                linestyle=line.get_linestyle(), linewidth=line.get_linewidth())
    xmax, ymax = max([xmax] + xs), max([ymax] + [p["mean"] for p in pts])
    if van and pts:     # along its vertical line, on its right (2026-11-28, the author), turned: the lazy-TX line is close
        ax.text(xs[-1] + 1.5, 23.5, "Vanilla", color=fs.GRID, fontsize=6, ha="left", va="center", rotation=90)
    rows += [(name, p, cmds_per_frag) for p in pts]
unit = "Mops/s, %d-B commands" % a.cmd_bytes if cmds_per_frag > 1 else "M fragments/s"
ax.set_xlabel("Throughput (%s)%s" % (unit, ("  " + a.label) if a.label else ""))
ax.set_ylabel("Mean latency (µs)")
ax.set_xlim(0, xmax * 1.08)
ax.set_ylim(0, min(ymax * 1.45, a.ymax))   # room for the legend above the curves
# upper right, clear of the vertical lines of the paths that saturate (all left of ~125 Mops/s)
if a.half:     # inside, above the curves, on a white box the saturating paths' vertical lines run behind
    ax.set_xlabel("Throughput (Mops/s)")
    ax.set_ylim(0, 50)
    legend_zc_last(ax, loc="upper center", ncol=2, fontsize=6, handlelength=1.6, columnspacing=0.8, borderpad=0.3,
                   frameon=True, framealpha=1.0, edgecolor="none", facecolor="white")
else:
    legend_zc_last(ax, loc="upper left", bbox_to_anchor=(0.6, 1.0), ncol=1, fontsize=6.5, handlelength=1.8)
out = exp_dir(EXP)
fs.save(fig, out, a.prefix + "_sweep")
with open(os.path.join(out, a.prefix + "_sweep.tsv"), "w") as f:
    f.write("path\tload_pct\tlog_Mops_s_%dB\tmean_us\tp50_us\tp99_us\tp999_us\tnodes_counted\n" % a.cmd_bytes)
    for name, p, cmds_per_frag in rows:
        f.write("%s\t%d\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%d\n" % (name, p["load"], p["frag"] * cmds_per_frag / 1e6,
                                                             p["mean"], p["p50"], p["p99"], p["p999"], p["nodes"]))
print(open(os.path.join(out, a.prefix + "_sweep.tsv")).read())

# ---- e4_cdf: where the paths differ - the host's time ------------------------
# The dataplane (t_db -> t5) is the same on every path to 20 ns (e4_cdf.tsv);
# drawn, its three curves were one line and said nothing, so the figure shows
# only the host side and the caption carries the dataplane's numbers.
paths = []
for e in CDFS:
    d = run_dir(EXP, e)
    print("run:", d)
    t = np.concatenate([load(os.path.join(d, f)) for f in sorted(os.listdir(d)) if f.endswith(".csv")])
    paths.append(dict(name=name_of(d), short=short_of(d),
                      host_tx=(col(t, "db") - col(t, "t0")) / 1e3,
                      host_rx=(col(t, "t6") - col(t, "t5")) / 1e3,
                      dataplane=(col(t, "t5") - col(t, "db")) / 1e3,
                      host=((col(t, "db") - col(t, "t0")) + (col(t, "t6") - col(t, "t5"))) / 1e3,
                      total=(col(t, "t6") - col(t, "t0")) / 1e3))
out = exp_dir(EXP)
with open(os.path.join(out, a.prefix + "_cdf.tsv"), "w") as f:
    f.write("path\tside\tn\tmean\tsd\tp50\tp99\tp99.99\tmax\n")
    for p in paths:
        for side in ("host_tx", "host_rx", "host", "dataplane", "total"):
            v = p[side]
            f.write("%s\t%s\t%d\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\n" % (
                p["name"], side, len(v), v.mean(), v.std(), *np.percentile(v, [50, 99, 99.99]), v.max()))

if a.ccdf:
    fig, ax = fs.figure("e4_cdf")
    for i, p in enumerate(paths):
        v = np.sort(p["host"])
        y = 1.0 - np.arange(len(v)) / len(v)
        k = np.unique(np.geomspace(1, len(v), 2000).astype(int)) - 1      # every decade of the tail, ~2000 points a curve
        k = np.union1d(k, len(v) - 1 - k)
        ax.plot(v[k], y[k], color=fs.VARIANT_SLOTS[i], linewidth=1.4, linestyle=fs.VARIANT_STYLES[i], label=p["short"])
    ax.set_xscale("log")
    ax.set_yscale("log")
    ax.set_ylim(1e-5, 1.2)
    ax.set_xlabel("Host latency (\u00b5s)" + ("  " + a.label if a.label else ""))
    ax.set_ylabel("CCDF")
    legend_zc_last(ax, loc="upper right", fontsize=6.5, handlelength=2.0)   # the tails stay left of 30 us except lazy TX below 1e-4
    fs.save(fig, out, a.prefix + "_ccdf", rect=(0.04, 0, 1, 1))
    print(open(os.path.join(out, a.prefix + "_cdf.tsv")).read())
    raise SystemExit
fig, ax = fs.figure("e4_cdf")
probs = np.linspace(0.0, 0.999, 801)     # to p99.9: the last 0.1 % would draw a flat line to the max (ms, the tsv has it)
for i, p in enumerate(paths):
    # 2026-11-23 (the author): the vanilla path as a grey line without a legend entry (the text says what it is)
    van = p["short"] == SHORT["copy"]
    ax.plot(np.quantile(p["host"], probs), probs, color=fs.GRID if van else fs.VARIANT_SLOTS[i], linewidth=1.4,
            linestyle="-" if van else fs.VARIANT_STYLES[i], label="_" + p["short"] if van else p["short"])
    if van:     # named beside the line, in grey (2026-11-23, the author)
        fs.line_label(ax, np.quantile(p["host"], probs), probs, "Vanilla", np.quantile(p["host"], 0.3), below=True)   # below: the lazy-TX line runs above it
ax.set_xlim(0, max(np.quantile(p["host"], 0.99) for p in paths) * 1.3)    # 1.05 before the legend moved inside (2026-11-28)   # p99.9 until 2026-11-23 (the author: shorter): the last 1 % is flat at the top
ax.set_ylim(0, 1.0)
ax.set_xlabel("Host latency (\u00b5s)" + ("  " + a.label if a.label else ""))
ax.set_ylabel("CDF")
# inside, lower right: the kernel curves reach the top only past ~15 us
legend_zc_last(ax, inside=True, loc="lower right", ncol=1, handlelength=1.3, handletextpad=0.3, borderaxespad=0.2)   # one column in the blank lower right, as Fig. 14 (2026-11-28, the author; the x axis runs further for it)   # one column, right of the vanilla line   # two columns, two rows, centred (2026-11-23, the author: three columns ran into Fig. 15's legend)
fs.save(fig, out, a.prefix + "_cdf", rect=(0.04, 0, 1, 1))   # left: tight_layout cuts the y label otherwise

print(open(os.path.join(out, a.prefix + "_cdf.tsv")).read())
