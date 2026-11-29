"""runs.py - where an experiment's data live, for the plot scripts.

    $SYNSUS_RESULTS/<experiment>/                       one directory per experiment, its figures and tables
    $SYNSUS_RESULTS/<experiment>/<YYYYmmdd_HHMMSS>_<tag>/   one directory per run

The results live outside the repository (3.5 GB of logs and CSVs by 2026-10-11):
$SYNSUS_RESULTS, default ~/synsus-results. The shell scripts that create runs use the
same variable and default.

The experiments: e1_comparison, e2_round_length, e3_breakdown, e4_host_path. The
tag says what a run is within its experiment (synsus; r4000_sweep, r4000_parts; zc;
copy_sweep, lazy_cdf, ...); the stamp is the local time the measurement started,
so runs of one tag sort by time. sweep.sh and collect.sh create the runs
(run_dir.sh); a plot script takes the newest run of each tag it needs, unless
given a stamp, and writes into the experiment's directory, never into a run.
"""
import os
import sys

RESULTS = os.path.normpath(os.environ.get("SYNSUS_RESULTS") or os.path.expanduser("~/synsus-results"))


def exp_dir(experiment):
    """$SYNSUS_RESULTS/<experiment>: where its figures and tables go."""
    d = experiment if os.path.isdir(experiment) else os.path.join(RESULTS, experiment)
    if not os.path.isdir(d):
        sys.exit(f"{experiment}: no such experiment under {RESULTS}")
    return os.path.normpath(d)


def runs_of(experiment, tag):
    """The runs of one tag, oldest first."""
    d = exp_dir(experiment)
    return sorted(os.path.join(d, r) for r in os.listdir(d)
                  if os.path.isdir(os.path.join(d, r)) and r[:8].isdigit() and r[16:] == tag)


def has_run(experiment, tag):
    return os.path.isdir(os.path.join(RESULTS, experiment)) and bool(runs_of(experiment, tag))


def run_dir(experiment, tag, stamp=None):
    """The newest run of `tag` in `experiment`, or the one whose stamp starts with `stamp`."""
    runs = runs_of(experiment, tag)
    if stamp:
        runs = [r for r in runs if os.path.basename(r).startswith(stamp)]
    if not runs:
        sys.exit(f"{experiment}: no run tagged {tag}" + (f" with stamp {stamp}*" if stamp else ""))
    return runs[-1]


def cfg_value(run, key):
    """An integer from the synsus.cfg the run was taken with (sweep.sh / collect.sh copy it in)."""
    with open(os.path.join(run, "synsus.cfg")) as f:
        for line in f:
            k, sep, v = line.partition("=")
            if sep and k.strip() == key:
                return int(v.split("#")[0].strip())
    raise KeyError(key)


# ---- a sweep (sweep.sh's sweep.tsv) as load points ---------------------------

PORT_BPS = 100e9


def page_bytes(run):
    """The frame (= page) size the run was taken with: meta.txt's "page" line
    (run_dir.sh records it since rev104), 4096 for the runs before it."""
    try:
        for line in open(os.path.join(run, "meta.txt")):
            if line.startswith("page") and line.split()[1:]:
                return int(line.split()[1])
    except OSError:
        pass
    return 4096


def frag_bytes(run):
    """A request: one fragment's payload, the page less its 64-byte header."""
    return page_bytes(run) - 64


def wire_bytes(run):
    """One fragment on the wire: the page plus FCS, preamble and IFG."""
    return page_bytes(run) + 4 + 8 + 12


def port_saturation_bound(n, run):
    """Fragments/s the replicated log can grow by when every replica's port is
    full: each port carries the peers' share, (N-1)/N of the log, so the log
    reaches N/(N-1) x one port's fragment rate (3.03 M/s at 100G). It holds
    with the proposers on the replicas, as in the bench; with remote clients a
    port also takes its own clients' share and the bound is one port's rate.
    The PCIe write path carries the same share (Gen3 x16, ~12-13 GB/s), so it
    binds at about the same point."""
    return PORT_BPS / (8 * wire_bytes(run)) * n / (n - 1)


# How the host hands requests to the NIC and takes the decisions back (synsus-bench
# --mode), as the figures name it, each kernel path one optimisation further:
# copy is write() as first built (three register reads a call) and read() woken
# by a poller that sleeps 5-10 us between looks; copyfast's write() reads the
# consumer only when the ring looks full (SYNSUS_TX_MODE_LAZY); copybusy also
# lets the poller spin (poll_us = 0) on a core of its own.
PATH_NAME = {"zc": "zero-copy", "copy": "kernel", "copyfast": "kernel + lazy TX",
             "copybusy": "kernel + lazy TX + busy RX", "copybatch": "kernel + lazy TX + busy RX + batching"}


def run_mode(run):
    """zc, copy or copyfast, from the run's meta.txt (runs before 2026-10-06 have no mode line: zc)."""
    try:
        for line in open(os.path.join(run, "meta.txt")):
            if line.startswith("mode"):
                return line.split()[1]
    except OSError:
        pass
    return "zc"


SATURATED_LAG_US = 1000.0   # a producer this far behind its open-loop schedule is not keeping up
SATURATED_LATE = 0.01       # nor is a consumer that sees more than 1 % of the records > 50 us after their decision


def sweep_points(run, host=None):
    """One dict per load point: the log's fragment rate as a replica delivers it
    (own committed + peers' requests delivered, per second; the nodes' mean),
    and the nodes' mean latency statistics of their own requests (us).

    A node's latency counts only if its own-request matching held: it lost no
    record, or (bench of 2026-10-06 on) it lost some but resynchronised the
    count exactly (own_synced = 1) with at most 0.1 % of its requests left
    unmatched (those are the ones the stall delayed; more would understate the
    tail). Older runs have no own_synced field: a loss there meant an
    approximate matching. And its producer must have kept up (sched_lag_max_us < SATURATED_LAG_US:
    open loop measures from the scheduled time, so a producer that falls
    behind shows as latency growing for the rest of the point). A point where
    any node's producer fell that far behind is marked saturated: the offered
    load was not sustained there, and its latency is the backlog, not the
    system's. The same holds for the consumer: a node that saw more than 1 % of
    the records over 50 us after their decision (seen_late; e.g. S4's read() at
    90 % of 8000/16 on the lazy kernel path, 97 % late, 2026-10-07) was not
    keeping up, and its latency is its backlog.

    host: the latency statistics of that node alone (the throughput, the saturation and the rejections stay the
    cluster's): the comparison of 2026-10-24 takes Synsus's latency on S2 only, where Waverunner's leader measures."""
    import csv
    from collections import defaultdict
    rows = list(csv.DictReader(open(os.path.join(run, "sweep.tsv")), delimiter="\t"))
    by = defaultdict(list)
    for r in rows:
        by[int(r["load_pct"])].append(r)
    mean = lambda xs: sum(xs) / len(xs)
    rate = lambda r: float(r["committed_rps"]) + float(r["peers"]) / float(r["seconds"])
    matched = lambda r: int(r["lost"]) == 0 or (
        int(r.get("own_synced", 0)) == 1 and int(r["own_unmatched"]) <= 1e-3 * max(1, int(r["committed"])))
    late = lambda r: int(r.get("seen_late", 0)) > SATURATED_LATE * max(1, int(r.get("records", 1)))
    behind = lambda r: float(r["sched_lag_max_us"]) >= SATURATED_LAG_US or late(r)
    kept = lambda r: matched(r) and not behind(r)
    pts = []
    for l in sorted(by):
        rs = by[l]
        f = mean([rate(r) for r in rs])
        ok = [r for r in rs if kept(r) and (host is None or r["host"] == host)]
        lat = {s: (mean([float(r["lat_" + s]) for r in ok]) if ok else float("nan"))
               for s in ("min", "mean", "p50", "p99", "p999", "max")}
        # the worst node's tail: what a client of the slowest replica sees, and
        # the honest number for a claim about bounded latency
        lat.update({s + "_worst": (max(float(r["lat_" + s]) for r in ok) if ok else float("nan"))
                    for s in ("p99", "p999", "max")})
        pts.append(dict(load=l, frag=f, gbps=f * frag_bytes(run) / 1e9,
                        spread=(max(map(rate, rs)) - min(map(rate, rs))) / f,
                        rej=mean([100 * int(r["rejected"]) / max(1, int(r["proposed"])) for r in rs]),  # SUMMARY's proposed = offered
                        nodes=len(ok),
                        saturated=any(behind(r) for r in rs),
                        **lat))
    return pts, sorted({r["host"] for r in rows})


TL_COLS = ["offered", "rejected", "skipped", "own_committed", "log_applied", "own_lat_max_us", "own_lat_mean_us"]


def wvr_tl(path, res_ms=None):
    """wvr-raft's timeline (PREFIX.tl) as a DataFrame: t_ms (the bin's start, ms from the schedule's start) and TL_COLS.
    The bin is the file's "# bin_ns" line (--tl-us, 100 us since 2026-11-03; files without it have 1-ms bins).
    RES_MS: re-binned to that width (a multiple of the file's): counts summed, the max of the maxima, the mean
    weighted by own_committed (tl_rebin). Every bin up to the last is in the file, so the bins stay contiguous."""
    import pandas as pd
    with open(path) as f:
        head = f.readline().split()
    bin_ms = int(head[2]) / 1e6 if head[:2] == ["#", "bin_ns"] else 1.0
    tl = pd.read_csv(path, sep=" ", comment="#", header=None, names=["bin"] + TL_COLS)
    if res_ms is not None and res_ms > bin_ms * 1.0001:
        k = int(round(res_ms / bin_ms))
        tl = tl_rebin(tl, (tl["bin"] // k).to_numpy()).rename_axis("bin").reset_index()
        bin_ms *= k
    tl.insert(0, "t_ms", tl.pop("bin") * bin_ms)
    tl.attrs["bin_ms"] = bin_ms
    return tl


def tl_bin_ms(path):
    """the bin of a wvr-raft timeline (ms), from its first line alone"""
    with open(path) as f:
        head = f.readline().split()
    return int(head[2]) / 1e6 if head[:2] == ["#", "bin_ns"] else 1.0


def tl_rebin(tl, keys):
    """TL's rows summed by KEYS (an array, one key a row; the result is indexed by key): counts summed, the max of the
    maxima, the mean weighted by own_committed"""
    import numpy as np
    t = tl[TL_COLS].assign(latsum=tl["own_lat_mean_us"] * tl["own_committed"])
    agg = t.groupby(keys).agg(offered=("offered", "sum"), rejected=("rejected", "sum"), skipped=("skipped", "sum"),
                              own_committed=("own_committed", "sum"), log_applied=("log_applied", "sum"),
                              own_lat_max_us=("own_lat_max_us", "max"), latsum=("latsum", "sum"))
    agg["own_lat_mean_us"] = np.where(agg["own_committed"] > 0, agg["latsum"] / agg["own_committed"].clip(lower=1), 0.0)
    return agg.drop(columns="latsum")
