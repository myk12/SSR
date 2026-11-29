#!/usr/bin/env python3
"""e2_plot.py - E2: the latency-throughput trade-off over round lengths (EVALUATION.md E2).

    e2_plot.py [--load PCT] [--cmd-bytes N] [--label TEXT] [--ymax US] [--tags TAG ...] [--name STEM]

THE CLAIM: a longer round buys throughput by spending the propagation delay
(prop_ns, a fixed cost per round) over more payload, and because the control
period is decoupled from the payload period, the latency it costs is the
payload period's and nothing else.

Every round length T is one run in results/e2_round_length (runs.py), taken with
synsus.cfg at that round: rT_sweep (sweep.sh e2_round_length/rT_sweep 20 10 20 ...
90 99 110). Each T found there is plotted, from the newest run of its tag. Two
figures and a table, into results/e2_round_length/ (end-to-end latency only, as
E1: the parts of a commit are E3's):

  e2_sweep    mean commit latency against the log's throughput, one curve a
              round length; the vertical line is the port-saturation bound
              N B / (N-1) (runs.port_saturation_bound). The latency axis stops
              at --ymax.
  e2_latency  commit latency against the round length at one load (--load,
              default 10 % of each round length's capacity): the mean (the
              nodes'), p99.9 and the max (the worst node's, as E1). The mean
              grows by half the added round, the p99.9 by the whole round.
  e2_table.tsv  every sweep point of every round length.

E1 (2026-10-13) uses this script with --exp e1_configs --name e1 and three options:
  --optimal-us US draws the optimal system instead of the bare bound: flat at the lowest latency a
                  commit can have on this testbed, vertical at the port-saturation bound.
                  The floor is the parts a commit cannot avoid, measured on rev107 (2 us,
                  D = 2, E2's breakdown and synsusctl's hop split): host TX 1.50 + the
                  fragment's hop 1.87 + the control frame's hop 1.61 + the evaluation
                  0.21 + host RX 0.50 = 5.69 us. What it leaves out is waiting for the
                  round (window, payload period, deadline) and queueing.
  --no-offset     legends without the control-frame offset x.
  --table-loads   NAME_latency_table.tsv / .tex: mean, P99.99, P99.999 and max (worst node) of every
                  configuration at these loads (%% of each configuration's capacity).

--tags names the runs instead (e.g. the 1 KiB ladder 1k_r2000d2 1k_r4000d1 ...,
2026-10-12), each with its pipeline depth from the run's synsus.cfg (pipe_depth,
default 1) in the legend; --name changes the output stem (default e2).
"""
import argparse, glob, os, re
from runs import exp_dir, run_dir, sweep_points, cfg_value, port_saturation_bound, frag_bytes, page_bytes
import figstyle as fs

ap = argparse.ArgumentParser()
ap.add_argument("--load", type=int, default=10, help="the load point of e2_latency, %% of each round length's capacity")
ap.add_argument("--cmd-bytes", type=int, default=64)
ap.add_argument("--label", default="")
ap.add_argument("--ymax", type=float, default=100.0,
                help="latency axis limit (us); a curve past it runs off the top, as overloaded points of short rounds do")
ap.add_argument("--tags", nargs="+", help="these runs (tags) instead of every rT_sweep")
ap.add_argument("--name", default="e2", help="stem of the figures and table")
ap.add_argument("--exp", default="e2_round_length", help="the experiment directory under $SYNSUS_RESULTS")
ap.add_argument("--optimal-us", type=float, help="draw the optimal system (see the header) with this latency floor")
ap.add_argument("--no-offset", action="store_true", help="legends without the control-frame offset x")
ap.add_argument("--table-loads", type=int, nargs="+", help="loads (%%) of NAME_latency_table")
ap.add_argument("--sweep-loads", type=int, nargs="+", help="only these load points (%%) in NAME_sweep")
ap.add_argument("--sweep-box", type=float, nargs=4, metavar=("X0", "Y0", "X1", "Y1"), help="the axes of NAME_sweep at "
                "these figure fractions, to line up with the figure beside it")
ap.add_argument("--sweep-size", default="e2_sweep", help="figstyle size of NAME_sweep (e6_scal_norm: half a column, "
                "beside another figure; 2026-11-03, the author)")
a = ap.parse_args()
EXP = a.exp
out = exp_dir(EXP)
tags = {r[16:] for r in os.listdir(out) if r[:8].isdigit() and os.path.isdir(os.path.join(out, r))}
rounds = lambda kind: sorted(int(m.group(1)) for m in (re.fullmatch(r"r(\d+)_" + kind, t) for t in tags) if m)

def depth(d):
    try:
        return cfg_value(d, "pipe_depth")
    except KeyError:
        return 1


def ctrl_offset(d):
    """x, where the control frame leaves (rev107, docs/pipeline.md); None = the round's start."""
    try:
        x = cfg_value(d, "ctrl_offset_ns")
    except KeyError:
        return None
    return x if x > 32 else None


runs = []
for tag in a.tags or ["r%d_sweep" % T for T in rounds("sweep")]:
    d = run_dir(EXP, tag)
    pts, hosts = sweep_points(d)
    runs.append(dict(dir=d, round=cfg_value(d, "round_ns"), frags=cfg_value(d, "frags_per_round"), depth=depth(d),
                     x=ctrl_offset(d), pts=pts, n=len(hosts)))
    print("sweep:", d)
runs.sort(key=lambda r: (r["round"], r["depth"]))
with_depth = len({(r["depth"], r["x"]) for r in runs}) > 1
# the paper's D counts the pipeline's stages (2026-10-29, the author): the register's pipe_depth + 1
cfg_name = lambda r: ("%g µs" % (r["round"] / 1000) + (", D=%d" % (r["depth"] + 1) if with_depth else " round")
                  + (", x=%.1f µs" % (r["x"] / 1000) if r["x"] and not a.no_offset else ""))
if len({page_bytes(r["dir"]) for r in runs}) > 1:
    raise SystemExit("e2_plot: the runs mix fragment sizes (meta.txt page): plot them separately")
bound = port_saturation_bound(runs[0]["n"], runs[0]["dir"])
cmds_per_frag = frag_bytes(runs[0]["dir"]) // a.cmd_bytes

# ---- e2_sweep (mean) and e2_sweep_p99 (the worst node's p99): one curve a round length.
# The p99 view shows where the curves cross: near its capacity a round queues
# requests for window slots (the NIC's proposal ring, nic->wire), so at equal
# throughput a longer round with more capacity has the lower latency.
for key, ylabel, stem in (("mean", "Mean latency (µs)", "_sweep"), ("p99_worst", "P99 latency, worst node (µs)", "_sweep_p99")):
    fig, ax = fs.figure(a.sweep_size)
    for i, r in enumerate(runs):
        pts = [p for p in r["pts"] if not p["saturated"] and p["nodes"]
               and (not a.sweep_loads or p["load"] in a.sweep_loads)]
        xs = [p["frag"] * cmds_per_frag / 1e6 for p in pts]
        fs.variant_line(ax, xs, [p[key] for p in pts], i, "mean", label=cfg_name(r))
    xb = bound * cmds_per_frag / 1e6
    if a.optimal_us:
        fs.optimal_line(ax, xb, a.optimal_us, a.ymax)
    else:
        if a.sweep_size == "e2_sweep":     # 2026-11-23 (the author): not in the half-column figure (Fig. 15)
            fs.vline(ax, xb, "port-saturation bound")
    unit = "Mops/s, %d-B commands" % a.cmd_bytes if cmds_per_frag > 1 else "M fragments/s"
    small = a.sweep_size != "e2_sweep"
    ax.set_xlabel("Throughput (Mops/s)" if small else "Throughput (%s)%s" % (unit, ("  " + a.label) if a.label else ""))
    ax.set_ylabel(ylabel)
    ax.set_xlim(0, xb * 1.06)
    ax.set_ylim(0, a.ymax)
    if small:           # half a column: a compact legend that stays above the curves' knees
        for ln in ax.get_lines():
            ln.set_markersize(2.5)
        # above the axes since 2026-11-23 (the author: every half-column legend on top; was inside, upper left)
        h, l = ax.get_legend_handles_labels()
        fs.in_legend(ax, h, l, ncol=2, loc="upper left")   # inside again (2026-11-28, the author)
    else:
        ax.legend(loc="upper left", ncol=2 if len(runs) > 3 else 1)
    fs.save(fig, out, a.name + stem, box=a.sweep_box)

# ---- e2_latency: the latency against the round length at one load
fig, ax = fs.figure("e2_latency")
at = [(r["round"] / 1000, next((p for p in r["pts"] if p["load"] == a.load), None)) for r in runs
      if r["depth"] == 1 or not any(q["round"] == r["round"] and q["depth"] == 1 for q in runs)]   # the shallowest a round has
at = [(T, p) for T, p in at if p and not p["saturated"] and p["nodes"]]
xs = [T for T, _ in at]
for key, stat, name in (("mean", "mean", "mean"), ("p999_worst", "p999", "p99.9"), ("max_worst", "max", "max")):
    fs.line(ax, xs, [p[key] for _, p in at], "Synsus", stat, label=name)
ax.set_xticks(xs)
ax.set_xticklabels(["%g" % x for x in xs])
ax.set_xlim(0, max(xs) * 1.06)
ax.set_ylim(0, max(p["max_worst"] for _, p in at) * 1.15)
ax.set_xlabel("Round length (\u00b5s)%s" % (("  " + a.label) if a.label else ""))
ax.set_ylabel("Latency (\u00b5s)")
ax.legend(loc="upper left")
fs.save(fig, out, a.name + "_latency")

with open(os.path.join(out, a.name + "_table.tsv"), "w") as f:
    f.write("# runs: %s\n" % " ".join(os.path.basename(r["dir"]) for r in runs))
    f.write("round_ns\tdepth\tfrags\tload_pct\tlog_Mfrag_s\tof_bound_pct\tmin_us\tmean_us\tp50_us\tp99_us\tp999_worst_us"
            "\tmax_worst_us\trejected_pct\tsaturated\n")
    for r in runs:
        for p in r["pts"]:
            f.write("%d\t%d\t%d\t%d\t%.4f\t%.1f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%d\n" % (
                r["round"], r["depth"], r["frags"], p["load"], p["frag"] / 1e6, 100 * p["frag"] / bound, p["min"], p["mean"],
                p["p50"], p["p99"], p["p999_worst"], p["max_worst"], p["rej"], p["saturated"]))
print(open(os.path.join(out, a.name + "_table.tsv")).read())

# ---- NAME_latency_table: every configuration's latency at a few loads: the nodes' mean,
# P99.99 and P99.999 (the worst node's) and the max (the worst node's). The tail
# percentiles come from each node's whole histogram (sweep.sh's <host>_<load>.hist,
# 10 ns bins); the SUMMARY line stops at P99.9. Five nines is the most that stays
# clearly below the max (0.4-0.8 of it on 2026-10-13's runs): beyond it each node has
# only tens of requests left, those one host stall of the bench's cores delays
# (~20-35 us a run), and P99.9999 is 0.7-0.9 of the max.
def hist_pct(path, q):
    bins, n = [], 0
    for line in open(path):
        if line.startswith("#"):
            m = re.search(r" n (\d+)", line)
            if m:
                n = int(m.group(1))
            continue
        lo, c = line.split()
        bins.append((int(lo), int(c)))
    acc = 0
    for lo, c in bins:
        acc += c
        if acc >= q * n:
            return (lo + 10) / 1000          # the bin's upper edge, us
    return bins[-1][0] / 1000


def tail_worst(run, load, q):
    files = glob.glob(os.path.join(run, "*_%d.hist" % load))
    return max(hist_pct(f, q) for f in files) if files else float("nan")


if a.table_loads:
    rows = []
    for r in runs:
        for load in a.table_loads:
            p = next((q for q in r["pts"] if q["load"] == load and q["nodes"]), None)
            if p:
                rows.append((cfg_name(r), load, p["frag"] * cmds_per_frag / 1e6, p["mean"],
                             tail_worst(r["dir"], load, 0.9999), tail_worst(r["dir"], load, 0.99999), p["max_worst"]))
    with open(os.path.join(out, a.name + "_latency_table.tsv"), "w") as f:
        f.write("config\tload_pct\tMops_s\tmean_us\tp9999_worst_us\tp99999_worst_us\tmax_worst_us\n")
        for row in rows:
            f.write("%s\t%d\t%.1f\t%.2f\t%.2f\t%.2f\t%.2f\n" % row)
    with open(os.path.join(out, a.name + "_latency_table.tex"), "w") as f:
        f.write("\\resizebox{\\linewidth}{!}{%\n\\begin{tabular}{lrrrrrr}\n\\toprule\n"
                "Configuration & Load & Mops/s & Mean & P99.99 & P99.999 & Max \\\\\n\\midrule\n")
        last = None
        for cfg, load, mops, mean, p4, p5, mx in rows:
            if last is not None and cfg != last:
                f.write("\\midrule\n")
            f.write("%s & %d\\%% & %.0f & %.1f & %.1f & %.1f & %.1f \\\\\n" % (
                cfg.replace(" µs", "\\,\\textmu s") if cfg != last else "", load, mops, mean, p4, p5, mx))
            last = cfg
        f.write("\\bottomrule\n\\end{tabular}}\n")       # one column wide (\\resizebox: graphicx)
    print(open(os.path.join(out, a.name + "_latency_table.tsv")).read())
