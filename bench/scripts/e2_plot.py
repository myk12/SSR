#!/usr/bin/env python3
"""e2_plot.py - E2: the latency-throughput trade-off over round lengths (EVALUATION.md E2).

    e2_plot.py [--load PCT] [--cmd-bytes N] [--label TEXT] [--ymax US]

THE CLAIM: a longer round buys throughput by spending the propagation delay
(prop_ns, a fixed cost per round) over more payload, and because the control
period is decoupled from the payload period, the latency it costs is the
payload period's and nothing else.

Every round length T is one run in results/e2_round_length (runs.py), taken with
ssr.cfg at that round: rT_sweep (sweep.sh e2_round_length/rT_sweep 20 10 20 ...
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
"""
import argparse, os, re
from runs import exp_dir, run_dir, sweep_points, cfg_value, port_saturation_bound, frag_bytes, page_bytes
import figstyle as fs

ap = argparse.ArgumentParser()
ap.add_argument("--load", type=int, default=10, help="the load point of e2_latency, %% of each round length's capacity")
ap.add_argument("--cmd-bytes", type=int, default=64)
ap.add_argument("--label", default="")
ap.add_argument("--ymax", type=float, default=100.0,
                help="latency axis limit (us); a curve past it runs off the top, as overloaded points of short rounds do")
a = ap.parse_args()
EXP = "e2_round_length"
out = exp_dir(EXP)
tags = {r[16:] for r in os.listdir(out) if r[:8].isdigit() and os.path.isdir(os.path.join(out, r))}
rounds = lambda kind: sorted(int(m.group(1)) for m in (re.fullmatch(r"r(\d+)_" + kind, t) for t in tags) if m)

runs = []
for T in rounds("sweep"):
    d = run_dir(EXP, "r%d_sweep" % T)
    pts, hosts = sweep_points(d)
    runs.append(dict(dir=d, round=cfg_value(d, "round_ns"), frags=cfg_value(d, "frags_per_round"), pts=pts, n=len(hosts)))
    print("sweep:", d)
runs.sort(key=lambda r: r["round"])
if len({page_bytes(r["dir"]) for r in runs}) > 1:
    raise SystemExit("e2_plot: the runs mix fragment sizes (meta.txt page): plot them separately")
bound = port_saturation_bound(runs[0]["n"], runs[0]["dir"])
cmds_per_frag = frag_bytes(runs[0]["dir"]) // a.cmd_bytes

# ---- e2_sweep
fig, ax = fs.figure("e2_sweep")
for i, r in enumerate(runs):
    pts = [p for p in r["pts"] if not p["saturated"] and p["nodes"]]
    xs = [p["frag"] * cmds_per_frag / 1e6 for p in pts]
    fs.variant_line(ax, xs, [p["mean"] for p in pts], i, "mean", label="%g µs round" % (r["round"] / 1000))
xb = bound * cmds_per_frag / 1e6
fs.vline(ax, xb, "port-saturation bound")
unit = "Mops/s, %d-B commands" % a.cmd_bytes if cmds_per_frag > 1 else "M fragments/s"
ax.set_xlabel("Throughput (%s)%s" % (unit, ("  " + a.label) if a.label else ""))
ax.set_ylabel("Mean latency (µs)")
ax.set_xlim(0, xb * 1.06)
ax.set_ylim(0, a.ymax)
ax.legend(loc="upper left")
fs.save(fig, out, "e2_sweep")

# ---- e2_latency: the latency against the round length at one load
fig, ax = fs.figure("e2_latency")
at = [(r["round"] / 1000, next((p for p in r["pts"] if p["load"] == a.load), None)) for r in runs]
at = [(T, p) for T, p in at if p and not p["saturated"] and p["nodes"]]
xs = [T for T, _ in at]
for key, stat, name in (("mean", "mean", "mean"), ("p999_worst", "p999", "p99.9"), ("max_worst", "max", "max")):
    fs.line(ax, xs, [p[key] for _, p in at], "SSR", stat, label=name)
ax.set_xticks(xs)
ax.set_xticklabels(["%g" % x for x in xs])
ax.set_xlim(0, max(xs) * 1.06)
ax.set_ylim(0, max(p["max_worst"] for _, p in at) * 1.15)
ax.set_xlabel("Round length (\u00b5s)%s" % (("  " + a.label) if a.label else ""))
ax.set_ylabel("Latency (\u00b5s)")
ax.legend(loc="upper left")
fs.save(fig, out, "e2_latency")

with open(os.path.join(out, "e2_table.tsv"), "w") as f:
    f.write("# runs: %s\n" % " ".join(os.path.basename(r["dir"]) for r in runs))
    f.write("round_ns\tfrags\tload_pct\tlog_Mfrag_s\tof_bound_pct\tmin_us\tmean_us\tp50_us\tp99_us\tp999_worst_us"
            "\tmax_worst_us\trejected_pct\tsaturated\n")
    for r in runs:
        for p in r["pts"]:
            f.write("%d\t%d\t%d\t%.4f\t%.1f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%d\n" % (
                r["round"], r["frags"], p["load"], p["frag"] / 1e6, 100 * p["frag"] / bound, p["min"], p["mean"],
                p["p50"], p["p99"], p["p999_worst"], p["max_worst"], p["rej"], p["saturated"]))
print(open(os.path.join(out, "e2_table.tsv")).read())
