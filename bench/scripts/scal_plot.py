#!/usr/bin/env python3
"""scal_plot.py - E4, scalability: the replicated log's throughput against the load each replica
is offered, for N = 3..6 replicas (2026-10-13).

    scal_plot.py [--exp e4_scalability] [--cmd-bytes 64]

THE CLAIM: every replica proposes, so the log grows by N times what one replica is
offered; the more replicas share the clients, the less each one has to take for the
same log throughput, and the sooner the cluster reaches its ceiling. The ceiling is
the same kind for every N: each replica's port, which carries the other N - 1
replicas' share of the log (runs.port_saturation_bound: N/(N-1) x one port's rate).

Runs: results/e4_scalability/<stamp>_nN (scal.sh: sweep.sh with scal_nN.cfg - 8 us
rounds, D = 1, x = 2932, frags_per_round 44 / 29 / 23 / 18 - and SSR_CAP = 1e8 / 15,
so LOAD is the Mops/s of 64-B commands offered to EACH replica). The newest run of
each nN is plotted.

  e4_scal       the log's throughput (Mops/s; runs.sweep_points: a replica's own
                commits + the peers' requests it delivered, the nodes' mean) against
                the load offered to each replica, a curve an N (--style markers: a
                marker on every other point; lines: no markers).
  e4_scal.tsv   every point: N, offered per replica and in all, delivered, rejected
                share, mean latency, saturated.
  e4_scal_latency.tex / .tsv   the latency does not depend on N: at the same load per
                replica (--table-loads, 5..25 Mops/s), every N's mean (the nodes') and its
                worst node's max, without the hosts in --exclude-hosts (-14).
"""
import argparse, os, re
from runs import exp_dir, run_dir, sweep_points, port_saturation_bound, frag_bytes, cfg_value
import figstyle as fs

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e4_scalability")
ap.add_argument("--cmd-bytes", type=int, default=64)
ap.add_argument("--name", default="e4_scal")
ap.add_argument("--table-loads", type=int, nargs="+", default=[5, 10, 15, 20, 25],
                help="loads per replica (Mops/s) of the latency table: at 30 N = 6 runs at 89 %% of its capacity and queues")
ap.add_argument("--exclude-hosts", nargs="*", default=["inet-p4lab-14"],
                help="hosts left out of the latency table: -14 is the NFS server and the author's desktop, "
                     "its pinned cores see other work (its max 65-71 us where the others had 28-48)")
ap.add_argument("--style", choices=("markers", "lines"), default="markers")
a = ap.parse_args()
out = exp_dir(a.exp)
ns = sorted({int(m.group(1)) for m in (re.fullmatch(r"\d{8}_\d{6}_n(\d+)", r) for r in os.listdir(out)) if m})

fig, ax = fs.figure("e4_scal")
rows, top = [], 0.0
for i, n in enumerate(ns):
    d = run_dir(a.exp, "n%d" % n)
    print("run:", d)
    cpf = frag_bytes(d) // a.cmd_bytes
    pts = [p for p in sweep_points(d)[0]]
    xs = [p["load"] for p in pts]
    ys = [p["frag"] * cpf / 1e6 for p in pts]
    bound = port_saturation_bound(n, d) * cpf / 1e6
    # how close the plateau comes to that N's own capacity, N x frags_per_round a
    # round (the configuration's ceiling, below the port bound): for the text
    capacity = n * cfg_value(d, "frags_per_round") * 1e9 / cfg_value(d, "round_ns") * cpf / 1e6
    label = "N = %d" % n            # the plateau's share of capacity goes in the text (printed below)
    print("N=%d plateau %.1f, capacity %.1f (%.1f %%), port bound %.1f (%.1f %%)" % (
        n, max(ys), capacity, 100 * max(ys) / capacity, bound, 100 * max(ys) / bound))
    if a.style == "lines":
        ax.plot(xs, ys, color=fs.SLOTS[i], linestyle=fs.VARIANT_STYLES[i], linewidth=1.2, label=label)
    else:                       # a marker on every other point: 18 points a curve were too dense at 2 x 1.5 in
        fs.variant_line(ax, xs, ys, i, "mean", label=label, markevery=2, slots=fs.SLOTS)
    top = max(top, *ys)
    rows += [(n, p, p["load"], n * p["load"], p["frag"] * cpf / 1e6) for p in pts]
ax.set_xlabel("Load per replica (Mops/s)")
ax.set_ylabel("Throughput (Mops/s)")
ax.set_xlim(0, max(r[2] for r in rows) * 1.03)
ax.set_ylim(0, top * 1.12)
ax.legend(loc="lower right", ncol=2, fontsize=6, handlelength=1.6, columnspacing=0.8)
fs.save(fig, out, a.name)
with open(os.path.join(out, a.name + ".tsv"), "w") as f:
    f.write("n\tload_per_replica_Mops\toffered_total_Mops\tdelivered_Mops\trejected_pct\tmean_us\tsaturated\n")
    for n, p, l, tot, y in rows:
        f.write("%d\t%d\t%d\t%.1f\t%.2f\t%.2f\t%d\n" % (n, l, tot, y, p["rej"], p["mean"], p["saturated"]))
print(open(os.path.join(out, a.name + ".tsv")).read())


# ---- the latency table: the same load per replica, every N: the mean over the
# nodes and the worst node's max, the hosts in --exclude-hosts left out
import csv
lat = {}
for n in ns:
    d = run_dir(a.exp, "n%d" % n)
    for r in csv.DictReader(open(os.path.join(d, "sweep.tsv")), delimiter="\t"):
        if r["host"] in a.exclude_hosts:
            continue
        lat.setdefault((n, int(r["load_pct"])), []).append((float(r["lat_mean"]), float(r["lat_max"])))
with open(os.path.join(out, a.name + "_latency.tsv"), "w") as f:
    f.write("# hosts left out: %s\n" % " ".join(a.exclude_hosts))
    f.write("load_per_replica_Mops\tn\tnodes\tmean_us\tmax_worst_us\n")
    for load in a.table_loads:
        for n in ns:
            v = lat.get((n, load))
            if v:
                f.write("%d\t%d\t%d\t%.2f\t%.2f\n" % (load, n, len(v), sum(m for m, _ in v) / len(v), max(x for _, x in v)))
with open(os.path.join(out, a.name + "_latency.tex"), "w") as f:
    # the load's header shares the two header rows ("Load" over "(Mops/s)") instead of
    # stacking two lines in one cell, which left the N row's first cell empty
    f.write("\\resizebox{\\linewidth}{!}{%%\n\\begin{tabular}{c%s}\n\\toprule\n" % ("rr" * len(ns)))
    f.write("Load & " + " & ".join("\\multicolumn{2}{c}{$N=%d$}" % n for n in ns) + " \\\\\n")
    f.write(" ".join("\\cmidrule(lr){%d-%d}" % (2 + 2 * i, 3 + 2 * i) for i in range(len(ns))) + "\n")
    f.write("(Mops/s) & " + " & ".join("Mean & Max" for _ in ns) + " \\\\\n\\midrule\n")
    for load in a.table_loads:
        cells = []
        for n in ns:
            v = lat.get((n, load))
            cells += ["%.1f" % (sum(m for m, _ in v) / len(v)), "%.1f" % max(x for _, x in v)] if v else ["--", "--"]
        f.write("%d & %s \\\\\n" % (load, " & ".join(cells)))
    f.write("\\bottomrule\n\\end{tabular}}\n")
print(open(os.path.join(out, a.name + "_latency.tsv")).read())
