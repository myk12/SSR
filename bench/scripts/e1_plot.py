#!/usr/bin/env python3
"""e1_plot.py - E1: SSR against the baselines, latency against throughput over the load ladder (EVALUATION.md E1).

    e1_plot.py [--system NAME=[EXP/]TAG[@STAMP] ...] [--tail p999|p99] [--log] [--cmd-bytes N] [--label TEXT]

THE CLAIM: SSR is at least as fast as the baselines in latency and throughput
and, above all, DETERMINISTIC under varying load: its mean, its tail and its
maximum stay where they are from 10 % to past saturation, while a baseline's
tail and maximum climb with the load. Hence one figure of three panels side by
side, same x axis, one statistic each:

  mean    the mean commit latency (the nodes' mean)
  tail    p99.9 (--tail p99 for p99), the WORST node's
  max     the maximum, the worst node's

x is the throughput the replicated log reaches at each load point, as one
replica sees it (own committed requests + the peers' delivered, per second;
the nodes' mean), in commands of --cmd-bytes (default 64: 31 to a 2 KiB
fragment); y is the latency from a request's creation to its commit seen by
its proposer (t6 - t0). Every load point is one marker; the ladder is
10..90, 99 and 110 % of the configured capacity (frags x rounds/s; sweep.sh),
so the last two show what happens at and past saturation. A point where a
node's open-loop producer could not keep its schedule is left out
(runs.sweep_points: then the latency is the producer's backlog, not the
system's). Past 100 % SSR rejects what does not fit (the proposal ring is
bounded) instead of queueing it: its latency stays bounded and the rejection
rate (in the table) is the overload signal.

Every system is a run tagged with its name in results/e1_comparison (sweep.sh
e1_comparison/ssr ...). --system adds one: NAME a figstyle.SYSTEMS name (its
colour and marker), TAG its runs' tag (EXP/TAG: in another experiment, e.g.
SSR's 4 us sweep from E2), STAMP a run other than the newest. A
baseline's run needs a sweep.tsv with the same columns (load_pct, host,
committed_rps, peers, seconds, lost, own_synced, own_unmatched, committed,
sched_lag_max_us, rejected, proposed, lat_mean, lat_p50, lat_p99, lat_p999,
lat_max, lat_min). Default: SSR=ssr.

Writes e1.pdf / e1.png and e1_table.tsv into results/e1_comparison/ (figstyle
SIZES["e1"]).
"""
import argparse, os
from runs import exp_dir, run_dir, sweep_points, frag_bytes
import figstyle as fs
from matplotlib.ticker import LogLocator

EXP = "e1_comparison"
ap = argparse.ArgumentParser()
ap.add_argument("--system", action="append", default=[], metavar="NAME=TAG[@STAMP]")
ap.add_argument("--tail", choices=("p999", "p99"), default="p999")
ap.add_argument("--log", action="store_true", help="log latency axes (for baselines whose max runs away)")
ap.add_argument("--xlog", action="store_true",
                help="log throughput axes (NOPaxos at ~0.16 Mops/s against SSR's 185: three decades)")
ap.add_argument("--cmd-bytes", type=int, default=64)
ap.add_argument("--min-load", type=int, default=0, help="draw load points from this %% up (the table keeps all)")
ap.add_argument("--panels", choices=("all", "mean"), default="all",
                help="mean: the mean panel alone, figure e1_mean (the author's E1 figure, 2026-10-10)")
ap.add_argument("--label", default="")
a = ap.parse_args()

systems = []
for spec in a.system or ["SSR=ssr"]:
    name, _, tag = spec.partition("=")
    tag, _, stamp = tag.partition("@")
    exp, _, tg = tag.rpartition("/")          # EXP/TAG: a run of another experiment (E2's 4 us sweep)
    d = run_dir(exp or EXP, tg, stamp or None)
    print("run:", name, d)
    pts, hosts = sweep_points(d)
    systems.append(dict(name=name, dir=d, pts=[p for p in pts if not p["saturated"] and p["nodes"] and p["load"] >= a.min_load],
                        all=pts, cmds=frag_bytes(d) // a.cmd_bytes))
out = exp_dir(EXP)

with open(os.path.join(out, "e1_table.tsv"), "w") as f:
    f.write("# runs: %s\n" % " ".join("%s=%s" % (s["name"], os.path.basename(s["dir"])) for s in systems))
    f.write("system\tload_pct\tlog_Mops_s_%dB\tmean_us\tp50_us\tp99_us\tp999_us\tmax_us\tp99_worst_us\tp999_worst_us"
            "\tmax_worst_us\trejected_pct\tnodes_counted\tsaturated\n" % a.cmd_bytes)
    for s in systems:
        for p in s["all"]:
            f.write("%s\t%d\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%d\t%d\n" % (
                s["name"], p["load"], p["frag"] * s["cmds"] / 1e6, p["mean"], p["p50"], p["p99"], p["p999"],
                p["max"], p["p99_worst"], p["p999_worst"], p["max_worst"], p["rej"], p["nodes"], p["saturated"]))

PANELS = [("mean", "Mean latency (µs)"),
          (a.tail + "_worst", ("P99.9" if a.tail == "p999" else "P99") + " latency (µs)"),
          ("max_worst", "Max latency (µs)")]
if a.panels == "mean":
    PANELS = PANELS[:1]
FIG = "e1" if a.panels == "all" else "e1_mean"
unit = "Mops/s, %d-B commands" % a.cmd_bytes if systems[0]["cmds"] > 1 else "M fragments/s"
xmax = max(p["frag"] * s["cmds"] / 1e6 for s in systems for p in s["pts"])
fig, axes = fs.figure(FIG, 1, len(PANELS), squeeze=False)
axes = axes[0]
for ax, (key, ylabel) in zip(axes, PANELS):
    ymax = 0.0
    for s in systems:
        xs = [p["frag"] * s["cmds"] / 1e6 for p in s["pts"]]
        ys = [p[key] for p in s["pts"]]
        fs.line(ax, xs, ys, s["name"], "mean", label=s["name"])
        ymax = max([ymax] + ys)
    #ax.set_xlabel("Throughput (%s)" % unit)
    ax.set_xlabel("Throughput (Mops/s)")
    ax.set_ylabel(ylabel)
    if a.xlog:
        ax.set_xscale("log")
        ax.set_xlim(min(p["frag"] * s["cmds"] / 1e6 for s in systems for p in s["pts"]) * 0.7, xmax * 1.4)
    else:
        ax.set_xlim(0, xmax * 1.06)
    if a.log:
        ax.set_yscale("log")
        # a label every decade: by default matplotlib thins them over six decades,
        # and SSR's max (35-78 us) had no label near it
        ax.yaxis.set_major_locator(LogLocator(base=10, numticks=12))
    else:
        ax.set_ylim(0, ymax * 1.15)
# one legend for the three panels, above them
handles, labels = axes[0].get_legend_handles_labels()
if len(PANELS) == 1:
    axes[0].legend(handles, labels, loc="upper center")   # the low-throughput systems rise along the left edge
else:
    fig.legend(handles, labels, loc="upper center", ncol=len(systems), bbox_to_anchor=(0.5, 1.0))
if a.label:
    fig.text(0.99, 0.01, a.label, ha="right", va="bottom", fontsize=6, color=fs.INK_MUTED)
fs.save(fig, out, FIG, rect=(0, 0, 1, 0.9) if len(PANELS) > 1 else None)
print(open(os.path.join(out, "e1_table.tsv")).read())
