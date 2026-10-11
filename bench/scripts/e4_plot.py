#!/usr/bin/env python3
"""e4_plot.py - E4, the host data paths: how the host moves requests and decisions is orthogonal
to the protocol, and the host path can be optimised freely (EVALUATION.md E4).

    e4_plot.py [--cmd-bytes N] [--label TEXT]

The only experiment on a path other than zero-copy; every other experiment is
zero-copy. Four paths (ssr-bench --mode, named by runs.PATH_NAME), the kernel
one optimised a step at a time:

  kernel                      copy      write() / read(); write() reads
                                        PROP_PRODUCER, PROP_CONSUMER and
                                        PROP_STATUS on every call; read() is
                                        woken by a poller sleeping 5-10 us
  kernel + lazy TX            copyfast  write() reads a register only when the
                                        ring looks full (SSR_TX_MODE_LAZY)
  kernel + lazy TX + busy RX  copybusy  and the poller spins (poll_us = 0) on a
                                        core of its own
  zero-copy                   zc        the rings are mmap()ed: entries +
                                        doorbell, the verdict ring polled in place

The runs are in results/e4_host_path, tagged PATH_sweep (sweep.sh
e4_host_path/zc_sweep ...; SSR_MODE=copy / copyfast / copybusy for copy_sweep /
lazy_sweep / busy_sweep)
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

EXP = "e4_host_path"
SWEEPS = ("zc_sweep", "copy_sweep", "lazy_sweep", "busy_sweep")
CDFS = ("zc_cdf", "copy_cdf", "lazy_cdf", "busy_cdf")

ap = argparse.ArgumentParser()
ap.add_argument("--cmd-bytes", type=int, default=64)
ap.add_argument("--label", default="")
ap.add_argument("--ymax", type=float, default=80.0,
                help="e4_sweep's latency axis limit (us): a path's last point before it saturates runs off the top")
a = ap.parse_args()
name_of = lambda d: PATH_NAME.get(run_mode(d), run_mode(d))
# the legends' names: short enough to sit inside the axes; each kernel step adds
# to the one before ("+ lazy TX" = kernel + lazy TX, "+ busy RX" = and busy RX),
# the caption spells them out (the tables keep runs.PATH_NAME)
SHORT = {"zc": "zero-copy", "copy": "kernel", "copyfast": "+ lazy TX", "copybusy": "+ busy RX"}
short_of = lambda d: SHORT.get(run_mode(d), run_mode(d))

# ---- e4_sweep: latency against throughput, one colour a path ---------------
fig, ax = fs.figure("e4_sweep")
xmax = ymax = 0.0
rows = []
for i, e in enumerate(SWEEPS):
    d = run_dir(EXP, e)
    print("run:", d)
    name = name_of(d)
    cmds_per_frag = frag_bytes(d) // a.cmd_bytes
    pts = [p for p in sweep_points(d)[0] if not p["saturated"] and p["nodes"]]
    xs = [p["frag"] * cmds_per_frag / 1e6 for p in pts]
    fs.variant_line(ax, xs, [p["mean"] for p in pts], i, "mean", label=short_of(d))
    xmax, ymax = max([xmax] + xs), max([ymax] + [p["mean"] for p in pts])
    rows += [(name, p, cmds_per_frag) for p in pts]
unit = "Mops/s, %d-B commands" % a.cmd_bytes if cmds_per_frag > 1 else "M fragments/s"
ax.set_xlabel("Throughput (%s)%s" % (unit, ("  " + a.label) if a.label else ""))
ax.set_ylabel("Mean latency (µs)")
ax.set_xlim(0, xmax * 1.08)
ax.set_ylim(0, min(ymax * 1.45, a.ymax))   # room for the legend above the curves
ax.legend(loc="upper center", ncol=2, fontsize=6.5, handlelength=1.8, columnspacing=1.0)
out = exp_dir(EXP)
fs.save(fig, out, "e4_sweep")
with open(os.path.join(out, "e4_sweep.tsv"), "w") as f:
    f.write("path\tload_pct\tlog_Mops_s_%dB\tmean_us\tp50_us\tp99_us\tp999_us\tnodes_counted\n" % a.cmd_bytes)
    for name, p, cmds_per_frag in rows:
        f.write("%s\t%d\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%d\n" % (name, p["load"], p["frag"] * cmds_per_frag / 1e6,
                                                             p["mean"], p["p50"], p["p99"], p["p999"], p["nodes"]))
print(open(os.path.join(out, "e4_sweep.tsv")).read())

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
with open(os.path.join(out, "e4_cdf.tsv"), "w") as f:
    f.write("path\tside\tn\tmean\tsd\tp50\tp99\tp99.99\tmax\n")
    for p in paths:
        for side in ("host_tx", "host_rx", "host", "dataplane", "total"):
            v = p[side]
            f.write("%s\t%s\t%d\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\n" % (
                p["name"], side, len(v), v.mean(), v.std(), *np.percentile(v, [50, 99, 99.99]), v.max()))

fig, ax = fs.figure("e4_cdf")
probs = np.linspace(0.0, 0.999, 801)     # to p99.9: the last 0.1 % would draw a flat line to the max (ms, the tsv has it)
for i, p in enumerate(paths):
    ax.plot(np.quantile(p["host"], probs), probs, color=fs.SLOTS[i], linewidth=1.4,
            linestyle=fs.VARIANT_STYLES[i], label=p["short"])
ax.set_xlim(0, max(np.quantile(p["host"], 0.999) for p in paths) * 1.05)
ax.set_ylim(0, 1.0)
ax.set_xlabel("Host latency (\u00b5s)" + ("  " + a.label if a.label else ""))
ax.set_ylabel("CDF")
# inside, lower right: the kernel curves reach the top only past ~15 us
ax.legend(loc="lower right", fontsize=6.5, handlelength=2.0)
fs.save(fig, out, "e4_cdf", rect=(0.04, 0, 1, 1))   # left: tight_layout cuts the y label otherwise

print(open(os.path.join(out, "e4_cdf.tsv")).read())
