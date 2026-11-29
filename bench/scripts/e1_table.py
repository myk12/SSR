#!/usr/bin/env python3
"""e1_table.py - the comparison at equal throughput, one table for the appendix (2026-11-01, the author: the systems'
capacities differ by up to three orders of magnitude, so a row per load point compares them at very different
throughputs; instead, a few throughput levels, and at each the systems that ran near it).

A level takes, for each system, its measured point closest to it (on a log scale), if within a factor of
--tolerance (default 1.4); a point serves one level at most (the closest). Only the load points 10, 30, 50, 70,
90, 95 % count (the author, 2026-11-01: every comparison from now on). The runs and per-system choices are those of
Figures 9 / 10 (figs of 2026-10-29): Synsus's latency from S2's histogram alone (where Waverunner's leader measured in
its E1 run), every other system all its nodes' requests; the points the figures leave out (SW-Synsus halted) are
left out. Throughput and mean come from sweep.tsv as e1_plot.py computes them (runs.sweep_points: the log's rate a
replica delivers, x 15 commands; the nodes' mean of their means); the percentiles and the max from the whole
histograms (<host>_<load>.hist, 10 ns bins), as tail_figs.py computes them.

--extra adds a run of one load point to a system's candidates, marked in the table (the 2-h runs of E16, which
sit at exactly 50 Mops/s):
    --extra "Synsus (2 µs, D=3)|e16_longrun/synsus_pilot|50|*" --extra "Waverunner|e16_longrun/wvr_pilot|50|\\dagger"

    e1_table.py [--levels 0.8,1.5,2.5,6,20,50] [--system NAME=[EXP/]TAG[@STAMP] ...] [--extra ...]
Writes results/e1_comparison/e1_eqtp.tsv and paper/tables/e1_eqtp.tex.

--by-load (2026-11-02, the author: the appendix table becomes every system at every load point, 10..95 and 110 %,
throughput / mean / P99 / P99.9 / P99.99 / max a column, a system's points a block of rows) writes
results/e1_comparison/e1_loads.tsv and paper/tables/e1_loads.tex instead; --levels / --tolerance / --extra unused.
"""
import argparse, glob, math, os
import numpy as np
from runs import exp_dir, run_dir, sweep_points, frag_bytes

DEFAULT = ["Synsus (2 µs, D=3)=e1_comparison/synsus_r2000d2x32", "Synsus (8 µs, D=2)=e1_comparison/synsus_r8000d1x2932",
           "Waverunner=e1_comparison/wvr@20261102_071120", "scarHW=e1_comparison/scarhw_e1@20261015_005030",
           "scarHW-P=e1_comparison/scarhw_p4_e1@20261015_005538", "SW-Synsus=e1_comparison/swsynsus_e1_recovery@20261128_151110",
           "Mu=e1_comparison/mu_e1@20261015_001010", "eRPC=e1_comparison/erpc@20261022_003610",
           "NOPaxos=e1_comparison/nopaxos_e1@20261128_140836"]
# the runs of figs_e1_cmp.sh (2026-11-02: Synsus rev110p, Waverunner 20261102_071120); the order is --by-load's
# the paper's names (2026-11-28, the author: the table said Synsus where the paper says \\name): the system as the
# macro, the configuration as the text gives it, eRPC as Raft/eRPC (figstyle SYSTEMS)
SHORT = {"Synsus (2 µs, D=3)": "\\name 2\\,\\textmu s, $D{=}3$", "Synsus (8 µs, D=2)": "\\name 8\\,\\textmu s, $D{=}2$",
         "SW-Synsus": "SW-\\name", "eRPC": "Raft/eRPC"}
ap = argparse.ArgumentParser()
ap.add_argument("--system", action="append", default=[])
ap.add_argument("--host", action="append", default=["Synsus (2 µs, D=3):replica-s2", "Synsus (8 µs, D=2):replica-s2"])
# SW-Synsus's 50 / 80 / 90 / 95 / 110 % were skipped until 2026-11-28 (the 10-15 run halted there); its run of
# 2026-11-28 recovers from every halt and has every point
ap.add_argument("--skip", action="append", default=[])
# NOPaxos:110 was skipped until 2026-11-28 (the 10-15 run stopped committing there); the 11-28 run ran through it
# with its clients behind schedule, so sweep_points marks it saturated and the table says so
ap.add_argument("--loads", help="default 10,30,50,70,90,95; with --by-load also 110")
ap.add_argument("--by-load", action="store_true")
ap.add_argument("--split", default="SW-Synsus", help="--by-load: the first system of the right-hand table")
# --column (2026-11-28, the author: Table 5 in one column, a system's name on a row of its own so seven columns fit
# 3.33 in; --drop leaves systems out of it)
ap.add_argument("--column", action="store_true", help="--by-load: one table for one column")
ap.add_argument("--drop", action="append", default=[], help="--column: a system left out of the table")
ap.add_argument("--levels", default="0.8,1.5,2.5,6,20,50", help="Mops/s")
ap.add_argument("--tolerance", type=float, default=1.4)
ap.add_argument("--extra", action="append", default=[], metavar="NAME|[EXP/]TAG[@STAMP]|LOAD|MARK")
ap.add_argument("--tex")
a = ap.parse_args()
a.loads = a.loads or ("10,30,50,70,90,95,110" if a.by_load else "10,30,50,70,90,95")
a.tex = a.tex or os.path.expanduser("~/Synsus/paper/tables/%s.tex" % ("e1_loads" if a.by_load else "e1_eqtp"))
QS = (.99, .999, .9999)
hosts = dict(h.rsplit(":", 1) for h in a.host)
LOADS = {int(x) for x in a.loads.split(",")}


def resolve(spec):
    tag, _, stamp = spec.partition("@")
    exp, _, tg = tag.rpartition("/")
    return run_dir(exp or "e1_comparison", tg, stamp or None)


def hist_stats(d, load, host):
    """(p99, p99.9, p99.99, max) in us over the load point's histograms (one host's, or every node's)."""
    bins, over, mx = {}, 0, 0
    files = glob.glob(os.path.join(d, "%s_%d.hist" % (host or "*", load)))
    if not files:
        return None
    for f in files:
        for line in open(f):
            if line.startswith("# over"):
                w = line.split()
                over, mx = over + int(w[2]), max(mx, int(w[4]))
                continue
            if line.startswith("#") or not line.strip():
                continue
            lo, c = line.split()
            bins[int(lo)] = bins.get(int(lo), 0) + int(c)
    ks = np.array(sorted(bins))
    cum = np.cumsum([bins[k] for k in ks])
    n = cum[-1] + over
    return [(ks[min(np.searchsorted(cum, q * n), len(ks) - 1)] + 5) / 1e3 for q in QS] + [max(mx, ks[-1] + 10) / 1e3]


SAT = {}  # --by-load: the points left out as saturated (2026-11-28: NOPaxos's 110 % ran through, its clients fell behind)


def points(name, d, loads, mark=""):
    host = hosts.get(name)
    pts, _ = sweep_points(d, host)
    skip = {int(x.rpartition(":")[2]) for x in a.skip if x.rpartition(":")[0] == name}
    cmds = frag_bytes(d) // 64
    out = []
    for p in pts:
        if p["saturated"] and p["load"] in loads and p["load"] not in skip:
            SAT.setdefault(name, set()).add(p["load"])  # ran through, but its client fell behind: not "halted"
        if p["load"] in skip or p["saturated"] or not p["nodes"] or p["load"] not in loads:
            continue
        st = hist_stats(d, p["load"], host)
        if st:
            out.append(dict(system=name, load=p["load"], mops=p["frag"] * cmds / 1e6, mean=p["mean"], p99=st[0],
                            p999=st[1], p9999=st[2], max=st[3], mark=mark, run=os.path.basename(d)))
    return out


cands, order = {}, []
for spec in a.system or DEFAULT:
    name, _, tag = spec.rpartition("=")
    cands[name] = points(name, resolve(tag), LOADS)
    order.append(name)
for e in a.extra:
    name, spec, load, mark = e.split("|")
    cands[name] += points(name, resolve(spec), {int(load)}, mark)

def num(x):
    """two decimals below 10 us, one below 100, whole us above with thin-space thousands"""
    if x < 10:
        return "%.2f" % x
    if x < 100:
        return "%.1f" % x
    return "{:,.0f}".format(x).replace(",", "\\,")


def mops(x):
    return "%.2f" % x if x < 10 else "%.1f" % x


if a.by_load:
    cols = ("mops", "mean", "p99", "p999", "p9999", "max")
    with open(os.path.join(exp_dir("e1_comparison"), "e1_loads.tsv"), "w") as f:
        f.write("system\tload_pct\tMops_s\tmean_us\tp99_us\tp999_us\tp9999_us\tmax_us\trun\n")
        for name in order:
            for p in sorted(cands[name], key=lambda p: p["load"]):
                f.write("%s\t%d\t" % (name, p["load"]) + "\t".join("%.2f" % p[c] for c in cols) + "\t%s\n" % p["run"])
    # two tables side by side for a table* (the author, 2026-11-02: one column was full): the hardware systems
    # left, from --split on right; every load point gets a row, "halted" where the system did not run through it (the author, 2026-11-02:
    # SW-Synsus halted, NOPaxos at 110 % stopped committing)
    loads = sorted(LOADS)
    halves = [order[:order.index(a.split)], order[order.index(a.split):]]
    if a.column:
        halves = [[n for n in order if n not in a.drop]]
    L = ["%% generated by bench/scripts/e1_table.py --by-load; latencies in microseconds"]
    for h, names in enumerate(halves):
        if a.column:
            # the full column width (the author, 2026-11-28): tabular* spreads the columns
            L += ["\\begin{tabular*}{\\columnwidth}{@{\\extracolsep{\\fill}}rrrrrrr@{}}", "\\toprule",
                  "Load & Mops/s & Mean & P99 & P99.9 & P99.99 & Max \\\\"]
        else:
            L += ["\\begin{tabular}[t]{@{}lrrrrrrr@{}}", "\\toprule",
                  "System & Load & Mops/s & Mean & P99 & P99.9 & P99.99 & Max \\\\"]
        for name in names:
            L.append("\\midrule")
            if a.column:
                L.append("\\multicolumn{7}{@{}l}{\\textit{%s}} \\\\" % SHORT.get(name, name))
            got = {p["load"]: p for p in cands[name]}
            for i, ld in enumerate(loads):
                p = got.get(ld)
                vals = " & ".join([mops(p["mops"])] + [num(p[c]) for c in cols[1:]]) if p else \
                    "\\multicolumn{6}{c}{\\textit{%s}}" % ("saturated" if ld in SAT.get(name, ()) else "halted")
                if a.column:
                    L.append("%d\\%% & %s \\\\" % (ld, vals))
                else:
                    L.append("%s & %d\\%% & %s \\\\" % (SHORT.get(name, name) if i == 0 else "", ld, vals))
        L += ["\\bottomrule", "\\end{tabular*}" if a.column else "\\end{tabular}"]
        if h == 0:
            L.append("\\hfill")
    open(a.tex, "w").write("\n".join(L) + "\n")
    print("wrote", a.tex)
    raise SystemExit

# each system's points to the levels: a point goes to its closest level, and a level keeps the system's closest point
levels = [float(x) for x in a.levels.split(",")]
dist = lambda p, lv: abs(math.log(p["mops"] / lv))
table = {lv: [] for lv in levels}
for name in order:
    best = {}
    for p in cands[name]:
        lv = min(levels, key=lambda l: dist(p, l))
        if dist(p, lv) <= math.log(a.tolerance) and (lv not in best or dist(p, lv) < dist(best[lv], lv)):
            best[lv] = p
    for lv, p in best.items():
        table[lv].append(p)
for lv in levels:
    table[lv].sort(key=lambda p: p["mean"])

with open(os.path.join(exp_dir("e1_comparison"), "e1_eqtp.tsv"), "w") as f:
    f.write("level_Mops_s\tsystem\tload_pct\tMops_s\tmean_us\tp99_us\tp999_us\tp9999_us\tmax_us\tmark\trun\n")
    for lv in levels:
        for p in table[lv]:
            f.write("%g\t%s\t%d\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%s\t%s\n" % (
                lv, p["system"], p["load"], p["mops"], p["mean"], p["p99"], p["p999"], p["p9999"], p["max"],
                p["mark"], p["run"]))
            print("%5g  %-16s %3d%%  %7.2f  mean %8.2f  p99 %8.2f  p99.9 %9.2f  p99.99 %9.2f  max %10.2f %s" % (
                lv, p["system"], p["load"], p["mops"], p["mean"], p["p99"], p["p999"], p["p9999"], p["max"], p["mark"]))


L = ["%% generated by bench/scripts/e1_table.py; latencies in microseconds",
     "\\begin{tabular}{@{}lrrrrrrr@{}}", "\\toprule",
     "System & Load & Mops/s & Mean & P99 & P99.9 & P99.99 & Max \\\\"]
for lv in levels:
    if not table[lv]:
        continue
    L += ["\\midrule", "\\multicolumn{8}{@{}l}{\\textit{About %g\\,Mops/s}} \\\\" % lv]
    for p in table[lv]:
        mark = "$^{%s}$" % p["mark"] if p["mark"] else ""
        L.append("%s%s & %s & %s & %s & %s & %s & %s & %s \\\\" % (
            SHORT.get(p["system"], p["system"]), mark, "%d\\%%" % p["load"] if not p["mark"] else "2\\,h",
            mops(p["mops"]), num(p["mean"]), num(p["p99"]), num(p["p999"]), num(p["p9999"]), num(p["max"])))
L += ["\\bottomrule", "\\end{tabular}"]
open(a.tex, "w").write("\n".join(L) + "\n")
print("wrote", a.tex)
