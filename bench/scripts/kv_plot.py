#!/usr/bin/env python3
"""kv_plot.py [--name NAME] [--out DIR] LABEL=RUN ... - the replicated key-value store (docs/kvstore.md) on every
system: the clients' command latency (mean | p99 | p99.99) against the log's throughput (64-B commands a second
the system committed, every replica applying them), one curve a system.

RUN is a run directory: kv_sweep.sh's (Synsus: sweep.tsv, a row a node, SUMMARY's fields) or a baseline's (KV=1:
kv_sweep.tsv, a row a replica, KVSUMMARY's fields; the clients are the rows with own_done > 0). LABEL is a
figstyle.SYSTEMS name, optionally with a suffix in parentheses for a variant ("Mu (50 %)" takes Mu's look).

A point is dropped when a store was lost (state_lost) or the system is past saturation: a client fell 100 ms or
more behind its schedule for good (sched_lag_max_us >= 100 ms; the latency is then its backlog, seconds at
saturation) or more than 1 % of the offered commands were rejected. (eRPC's leader runs its client and Raft in one
thread, and its own 20-40-ms stalls put the client that far behind at every load: its tail, not a saturation.) The latency of a point is the clients' (several on Synsus: mean of their means, the worst
node's percentile). Output NAME.pdf / .png and NAME.tsv in --out (default the experiment directory of the
first RUN).
  kv_plot.py --name kv_ycsba Synsus=$R/e18_kv/<stamp>_synsus_ycsba Mu=$R/e18_kv/<stamp>_mu_ycsba_b90 ...
"""
import argparse, csv, os, re, sys
import figstyle as fs
from matplotlib.ticker import FuncFormatter, NullFormatter

ap = argparse.ArgumentParser()
ap.add_argument("runs", nargs="+", metavar="LABEL=RUN")
ap.add_argument("--name", default="kv")
ap.add_argument("--out")
a = ap.parse_args()


def rows(run):
    for f in ("kv_sweep.tsv", "sweep.tsv"):
        p = os.path.join(run, f)
        if os.path.exists(p) and os.path.getsize(p):
            with open(p) as fh:
                rs = list(csv.DictReader(fh, delimiter="\t"))
            if rs and "own_done" in rs[0]:
                return rs
    sys.exit(f"{run}: no kv_sweep.tsv / sweep.tsv with the store's fields")


def points(run):
    by = {}
    for r in rows(run):
        if int(r.get("own_done", 0) or 0) == 0:
            continue                                    # a baseline's follower: no clients
        by.setdefault(int(r["load_pct"]), []).append(r)
    out = []
    for load in sorted(by):
        rs = by[load]
        f = lambda k: [float(r[k]) for r in rs]
        lost = any(int(r.get("state_lost", 0) or 0) for r in rs)
        lag = max(f("sched_lag_max_us"))
        rej = sum(f("rejected")) / max(1.0, sum(f("offered")))
        why = "store lost" if lost else "client behind" if lag >= 100000 else "rejects" if rej > 0.01 else ""
        p = dict(load=load, tput=max(f("log_per_s")) / 1e6, mean=sum(f("lat_mean_us")) / len(rs),
                 p99=max(f("lat_p99_us")), p9999=max(f("lat_p9999_us")), mx=max(f("lat_max_us")), why=why)
        out.append(p)
    return out


def look(label):
    base = re.sub(r"\s*\(.*\)$", "", label)
    return label if label in fs.SYSTEMS else base


series = []
for spec in a.runs:
    label, run = spec.split("=", 1)
    series.append((label, run, points(run)))
outdir = a.out or os.path.dirname(os.path.abspath(series[0][1]))

fs.SIZES.setdefault(a.name, (fs.PAGE, 1.9))
fig, axes = fs.figure(a.name, 1, 3)
with open(os.path.join(outdir, a.name + ".tsv"), "w") as t:
    t.write("system\tload_pct\tlog_mops\tmean_us\tp99_us\tp9999_us\tmax_us\tdropped\n")
    for label, run, ps in series:
        for p in ps:
            t.write(f"{label}\t{p['load']}\t{p['tput']:.3f}\t{p['mean']:.2f}\t{p['p99']:.2f}\t{p['p9999']:.2f}\t"
                    f"{p['mx']:.2f}\t{p['why']}\n")
        keep = [p for p in ps if not p["why"]]
        sys_ = look(label)
        st = fs.SYSTEMS[sys_]
        for ax, key in zip(axes, ("mean", "p99", "p9999")):
            ax.plot([p["tput"] for p in keep], [p[key] for p in keep], color=st["color"], marker=st["marker"],
                    linestyle="--" if label != sys_ else st.get("linestyle", "-"), linewidth=1.1,
                    markersize=fs.MARKER_SIZE, label=label)
for ax, title in zip(axes, ("Mean", "P99", "P99.99")):
    ax.set_xscale("log")
    ax.set_yscale("log")
    ax.set_xlabel("Log throughput (M commands/s)")
    ax.set_title(title, fontsize=8, pad=2)
    ax.xaxis.set_major_formatter(FuncFormatter(lambda v, _: f"{v:g}"))
    ax.yaxis.set_major_formatter(FuncFormatter(lambda v, _: f"{v:g}"))
    ax.yaxis.set_minor_formatter(NullFormatter())
axes[0].set_ylabel("Command latency (µs)")
h, l = axes[0].get_legend_handles_labels()
fig.legend(h, l, loc="upper center", ncol=len(l), bbox_to_anchor=(0.5, 1.0))
fs.save(fig, outdir, a.name, rect=(0, 0, 1, 0.88), center_legend=True)
print(os.path.join(outdir, a.name + ".png"))
