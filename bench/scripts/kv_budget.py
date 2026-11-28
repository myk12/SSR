#!/usr/bin/env python3
"""kv_budget.py RUN ... - the piece-budget sweep of a baseline (docs/kvstore.md 7c, the author's option b): one run a
budget (meta.txt's "piece budget N/s"), a few loads each. Prints mean / p99 / p99.99 of the clients' commands a budget
and load, and the budget whose geometric-mean p99 over the loads is lowest (a budget is out if any of its points
lost a store, fell 100 ms behind its schedule or rejected more than 1 % of the commands: kv_plot.py's rule). Writes
NAME.tsv next to the runs with --name.
  kv_budget.py --name kv_budget_mu $R/e18_kv_budget/*_mu_bud*
"""
import argparse, csv, math, os, re, sys

ap = argparse.ArgumentParser()
ap.add_argument("runs", nargs="+")
ap.add_argument("--name")
a = ap.parse_args()


def budget(run):
    m = re.search(r"piece budget (\d+)/s", open(os.path.join(run, "meta.txt")).read())
    return int(m.group(1))


def points(run):
    with open(os.path.join(run, "kv_sweep.tsv")) as fh:
        rs = [r for r in csv.DictReader(fh, delimiter="\t") if int(r.get("own_done", 0) or 0) > 0]
    by = {}
    for r in rs:
        by.setdefault(int(r["load_pct"]), []).append(r)
    out = {}
    for load, rs in by.items():
        f = lambda k: [float(r[k]) for r in rs]
        rej = sum(f("rejected")) / max(1.0, sum(f("offered")))
        bad = any(int(r.get("state_lost", 0) or 0) for r in rs) or max(f("sched_lag_max_us")) >= 1e5 or rej > 0.01
        out[load] = dict(mean=sum(f("lat_mean_us")) / len(rs), p99=max(f("lat_p99_us")),
                         p9999=max(f("lat_p9999_us")), fill=sum(f("fill")) / len(rs), bad=bad)
    return out


res = sorted((budget(r), r, points(r)) for r in a.runs)
loads = sorted({l for _, _, p in res for l in p})
lines = ["budget\t" + "\t".join(f"{l}%_mean\t{l}%_p99\t{l}%_p9999\t{l}%_fill" for l in loads) + "\tgeo_p99\tok"]
best = None
for b, run, p in res:
    ok = all(l in p and not p[l]["bad"] for l in loads)
    geo = math.exp(sum(math.log(p[l]["p99"]) for l in loads if l in p) / len(loads))
    cells = "\t".join(f"{p[l]['mean']:.1f}\t{p[l]['p99']:.1f}\t{p[l]['p9999']:.1f}\t{p[l]['fill']:.2f}" if l in p
                      else "nan\tnan\tnan\tnan" for l in loads)
    lines.append(f"{b}\t{cells}\t{geo:.1f}\t{int(ok)}")
    if ok and (best is None or geo < best[1]):
        best = (b, geo, run)
print("\n".join(lines))
print(f"best budget {best[0]}/s (geometric-mean p99 {best[1]:.1f} us): {best[2]}" if best else "no budget without a bad point")
if a.name:
    open(os.path.join(os.path.dirname(os.path.abspath(a.runs[0])), a.name + ".tsv"), "w").write("\n".join(lines) + "\n")
