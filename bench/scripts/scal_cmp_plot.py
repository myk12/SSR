#!/usr/bin/env python3
"""scal_cmp_plot.py - the baseline comparison's scalability (2026-10-14): every system's peak
log throughput against the number of replicas N.

    scal_cmp_plot.py [--system NAME=N:[EXP/]TAG[@STAMP],N:... ...] [--exp e6_scal_cmp] [--name e6_scal_cmp]

THE CLAIM: a leaderless system whose replicas all propose grows (or holds) its log with N
up to the port-saturation bound N/(N-1) x one port; a leader-based one (Waverunner, Mu)
sends every entry from one leader to N - 1 followers, so its leader's port and NIC carry
(N - 1) copies and its throughput falls as 1/(N - 1); scarHW relays every value to every
node in its second round (~N (N-1) values a port an instance) and falls faster.

Each system is a list of runs, one per N; a run's peak is the highest log throughput
any of its load points reached (runs.sweep_points' "frag": a replica's own commits +
the peers' requests it delivered, the nodes' mean; for a leader the leader's),
saturated points included: past saturation the rate is still delivered, only the
latency is the producer's backlog. Load distribution as each system has it: Synsus,
SW-Synsus, scarHW: every replica proposes the same share (open loop, Poisson); Waverunner
and Mu: every request goes to the leader directly (no forwarding: the most favourable
case for them). The dashed line is the port-saturation bound (runs.port_saturation_bound).

Writes NAME.pdf / .png and NAME.tsv into results/EXP/ (default e6_scal_cmp: the runs of 2026-10-23,
every system at N = 3..6, the RDMA ones at 3, 4; the 2026-10-14 runs were in e6_scal_baselines).
"""
import argparse, os
from runs import exp_dir, run_dir, sweep_points, frag_bytes, port_saturation_bound
import figstyle as fs

DEFAULT = [
    "Synsus=" + ",".join("%d:synsus_n%d" % (n, n) for n in range(3, 7)),
    "Waverunner=" + ",".join("%d:wvr_n%d" % (n, n) for n in range(3, 7)),
    "scarHW=" + ",".join("%d:scarhw_n%d" % (n, n) for n in range(3, 7)),
    "NOPaxos=" + ",".join("%d:nopaxos_n%d" % (n, n) for n in range(3, 7)),
    "Mu=3:mu_n3,4:mu_n4",
    "eRPC=3:erpc_n3,4:erpc_n4",
]
ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e6_scal_cmp")
ap.add_argument("--system", action="append", default=[], metavar="NAME=N:[EXP/]TAG[@STAMP],...")
ap.add_argument("--cmd-bytes", type=int, default=64)
ap.add_argument("--name", default="e6_scal_cmp")
ap.add_argument("--norm", action="store_true",
                help="each system's peak over its own maximum across N, linear axis (the paper's figure: on the log axis the "
                     "changes did not show); the port bound over its value at the smallest N")
a = ap.parse_args()
EXP = a.exp

systems, bound_run = [], None
for spec in a.system or DEFAULT:
    name, _, runs = spec.rpartition("=")
    pts = []
    for item in runs.split(","):
        n, _, tag = item.partition(":")
        tag, _, stamp = tag.partition("@")
        exp, _, tg = tag.rpartition("/")
        d = run_dir(exp or EXP, tg, stamp or None)
        cpf = frag_bytes(d) // a.cmd_bytes
        sp = [p for p in sweep_points(d)[0] if p["nodes"] or p["frag"] > 0]
        peak = max(p["frag"] for p in sp) * cpf / 1e6
        pts.append((int(n), peak, d))
        bound_run = bound_run or d
        print("%-12s N=%s peak %7.2f Mops/s  %s" % (name, n, peak, d))
    systems.append((name, sorted(pts)))

out = exp_dir(EXP)
ns = sorted({n for _, pts in systems for n, _, _ in pts})
cpf = frag_bytes(bound_run) // a.cmd_bytes
bound = [port_saturation_bound(n, bound_run) * cpf / 1e6 for n in ns]
if a.norm:
    fig, ax = fs.figure("e6_scal_norm")
    ax.plot(ns, [b / bound[0] for b in bound], color=fs.INK_MUTED, linestyle=(0, (4, 2)), linewidth=1.0, label="Port bound")
    for name, pts in systems:
        top = max(p for _, p, _ in pts)
        fs.line(ax, [n for n, _, _ in pts], [p / top for _, p, _ in pts], name, "mean", label=name)
    ax.set_ylim(0, 1.08)
    ax.set_ylabel("Relative throughput")
    ax.legend(loc="lower left", ncol=2, fontsize=6, handlelength=1.6, columnspacing=0.8)
else:
    fig, ax = fs.figure("e2_sweep")      # one column; the legend to the right of the axes
    ax.plot(ns, bound, color=fs.INK_MUTED, linestyle=(0, (4, 2)), linewidth=1.0, label="port bound")
    for name, pts in systems:
        fs.line(ax, [n for n, _, _ in pts], [p for _, p, _ in pts], name, "mean", label=name)
    ax.set_yscale("log")
    ax.set_ylabel("Peak throughput (Mops/s)")
    ax.legend(loc="center left", bbox_to_anchor=(1.01, 0.5), fontsize=6, handlelength=1.8)
ax.set_xticks(ns)
ax.set_xlabel("Replicas (N)")
ax.set_xlim(ns[0] - 0.2, ns[-1] + 0.2)
fs.save(fig, out, a.name, rect=None if a.norm else (0, 0, 0.98, 1))
with open(os.path.join(out, a.name + ".tsv"), "w") as f:
    f.write("system\tN\tpeak_Mops_s\tof_own_max\tport_bound_Mops_s\trun\n")
    for name, pts in systems:
        top = max(p for _, p, _ in pts)
        for n, p, d in pts:
            f.write("%s\t%d\t%.2f\t%.3f\t%.1f\t%s\n" % (name, n, p, p / top, port_saturation_bound(n, d) * (frag_bytes(d) // a.cmd_bytes) / 1e6,
                                                 os.path.basename(d)))
print(open(os.path.join(out, a.name + ".tsv")).read())
