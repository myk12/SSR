#!/usr/bin/env python3
"""e14_1h.py - E14 at 50 Mops/s for an hour a system (2026-10-25/26, the author: enough bursts to compare Synsus and
Waverunner burst by burst): every burst of the replayed trace (~33.6 k in the hour) against each system's per-replica
timelines.

    e14_1h.py [--exp e14_incast_1h] [--load 50] [--synsus-tag T] [--wvr-tag T] [--offsets FILE ...] [--window-ms 200]

The trace's fourth column (xt_trace.py --ports 3, 2026-10-26) sends each burst into one of the three replicas' ports,
index i = the i-th of S1 / S3 / S2 (the runs' --dst-mac order); without it every burst goes to S1. For each burst k
(on_k .. off_k in trace time) the window is [on_k, min(on_{k+1}, on_k + window)): what happens until the next burst
starts. In it, per 1-ms series (requests committed per ms), with m the series' median over the run:
  stall    ms with the series below m / 2
  back     ms from off_k until the series runs at >= m / 2 for 5 ms in a row (0: no dip)
Synsus: the victim's outage = its run of rounds without a record that overlaps the burst (round precision) and how far it
reaches past the burst's end; the system = the log as the most of the three replicas commits it, per ms.
Waverunner: the system = the commits its client sees (S1 proposes every request, whoever leads); the burst's situation
is the victim's hardware role when it starts (leader / follower / off = between hw_off and hw_on), a follower split by
whether it is the client's host; `halt` = a leader's hardware halted for retransmission (election why=hw_halt_retx at
any replica) inside the window.
Prints the tables, the whole-run totals and latency percentiles; writes e14h_bursts<SUFFIX>.tsv (one line a burst).
"""
import argparse, os, re
import numpy as np
from runs import exp_dir
import e14_common as c

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e14_incast_1h")
ap.add_argument("--load", type=int, default=50)
ap.add_argument("--synsus-tag", default="e14_shared_c4m500_incast_shared_ptrace_50mops_rand")
ap.add_argument("--synsus-none-tag", default="e14_shared_c4m500_none_shared_ptrace_50mops")
ap.add_argument("--wvr-tag", default="wvr_xtr_shared")
ap.add_argument("--wvr-none-tag", default="wvr_none")
ap.add_argument("--offsets", nargs="*", default=[], help="unix_s offset_ns lines sampled during the runs (the night scripts)")
ap.add_argument("--wvr-offsets", help="Waverunner's own samples instead (2026-11-03: its rerun has offsets.log, the Synsus run of "
                "10-26 has none left; one file for both would leave Synsus's window without a sample)")
ap.add_argument("--window-ms", type=float, default=200)
ap.add_argument("--suffix", default="", help="appended to e14h_bursts (e.g. _leader for night10's runs)")
a = ap.parse_args()
out = exp_dir(a.exp)
L, CMDS = a.load, 15
PORT_HOST = ("replica-s1", "replica-s3", "replica-s2")
CLIENT = PORT_HOST[0]
BUCKETS = ((0, 1), (1, 2), (2, 5), (5, 10), (10, 99))


def offsets_file():
    """the night scripts' samples, concatenated (Offset keeps those within the run)"""
    if not a.offsets:
        return None
    f = os.path.join("/tmp", "e14_offsets_%d.txt" % os.getpid())
    with open(f, "w") as w:
        for x in a.offsets:
            w.write(open(x).read())
    return f


OFF = offsets_file()
sd, wd = c.newest(out, "%s_l%d" % (a.synsus_tag, L)), c.newest(out, "%s_l%d" % (a.wvr_tag, L))
sn, wn = c.newest(out, "%s_l%d" % (a.synsus_none_tag, L)), c.newest(out, "%s_l%d" % (a.wvr_none_tag, L))
print("runs: Synsus %s, Waverunner %s; without cross traffic: %s, %s" % tuple(os.path.basename(x) if x else None for x in (sd, wd, sn, wn)))
B, PORT = c.trace_bursts(sd or wd, ports=True)
synsus, wvr, series = {}, {}, {}
if sd:
    for h in PORT_HOST:
        synsus[h] = c.synsus_node(sd, h, L, OFF)
        series["synsus " + h] = synsus[h]["bins"]
        print("Synsus %s: %d halts, %d runs without a record, offset over %d samples" % (h, synsus[h]["halts"], len(synsus[h]["out"]), synsus[h]["offset"].n))
    # the system: the log advances while any replica commits (a lone replica cannot: no majority), so per ms the
    # most any node saw committed; with bursts on every port two outages can overlap and stop it
    m = min(len(synsus[h]["bins"]) for h in PORT_HOST)
    series["synsus system"] = np.nanmax(np.vstack([synsus[h]["bins"][:m] for h in PORT_HOST]), axis=0)
if wd:
    for h in PORT_HOST:
        wvr[h] = c.wvr_node(wd, h, L, a.wvr_offsets or OFF)
        cols = wvr[h]["cols"]
        idx = cols.index.to_numpy()
        k = idx >= 0
        for name, col in (("wvr " + h, "log_applied"),) + ((("wvr client", "own_committed"),) if h == CLIENT else ()):
            v = np.full(idx.max() + 1, np.nan)
            v[idx[k]] = cols[col].to_numpy(float)[k]
            series[name] = v
    lat = np.full(len(series["wvr client"]), np.nan)
    idx = wvr[CLIENT]["cols"].index.to_numpy()
    lat[idx[idx >= 0]] = wvr[CLIENT]["cols"]["own_lat_max_us"].to_numpy(float)[idx >= 0]
    halts = np.sort([t for h in PORT_HOST for t, e in wvr[h]["events"] if e.startswith("election why=hw_halt_retx")])
    lead = {h: sum(1 for _, e in wvr[h]["events"] if e.startswith("leader term")) for h in PORT_HOST}
    print("Waverunner: offset over %d samples; leader elections won %s; leader hardware halts (retransmission) %d" % (
        wvr[CLIENT]["offset"].n, ", ".join("%s %d" % (h[-2:], n) for h, n in lead.items()), len(halts)))

n = min(len(v) for v in series.values())
cover = np.ones(n, bool)
for v in series.values():
    cover &= ~np.isnan(v[:n])
lo, hi = np.flatnonzero(cover)[[0, -1]]
med = {k: np.nanmedian(v[lo:hi + 1]) for k, v in series.items()}
inside = (B[:, 0] >= lo) & (B[:, 1] + a.window_ms <= hi)
nxt = np.r_[B[1:, 0], np.inf][inside]
Bk, Pk = B[inside], PORT[inside]
print("common span %.1f .. %.1f s of the trace: %d bursts (%.2f s of bursts); by port %s" % (
    lo / 1e3, hi / 1e3, len(Bk), (Bk[:, 1] - Bk[:, 0]).sum() / 1e3, np.bincount(Pk, minlength=3).tolist()))
print("medians (Mops/s): " + ", ".join("%s %.2f" % (k, m * 1000 * CMDS / 1e6) for k, m in med.items()))


def dip(key, w0, w1, off):
    seg = series[key][w0:w1] < 0.5 * med[key]
    back = 0.0
    if seg.any():
        f = np.flatnonzero(seg)[0]
        j = np.flatnonzero(np.convolve(~seg, np.ones(5), "valid")[f:] == 5)
        back = (j[0] + f + w0 - off) if len(j) else (w1 - off)
    return int(seg.sum()), back


rows = []
for (on, off), p, nx in zip(Bk, Pk, nxt):
    w0, w1 = int(np.floor(on)), int(np.ceil(min(nx, on + a.window_ms)))
    victim = PORT_HOST[p]
    r = {"on": on, "dur": off - on, "port": int(p)}
    if sd:
        r["synsus_sys_stall"], r["synsus_sys_back"] = dip("synsus system", w0, w1, off)
        o = synsus[victim]["out"]
        i = np.searchsorted(o[:, 1], on)               # the first run of missing rounds that ends after the burst starts
        while i < len(o) and o[i, 1] - o[i, 0] <= 0.05:   # another node's HALT record's round: not an outage
            i += 1
        if i < len(o) and o[i, 0] <= off:
            r["synsus_out"], r["synsus_out_past"] = o[i, 1] - max(o[i, 0], on), o[i, 1] - off
        else:
            r["synsus_out"], r["synsus_out_past"] = 0.0, 0.0
    if wd:
        r["wvr_sys_stall"], r["wvr_sys_back"] = dip("wvr client", w0, w1, off)
        r["wvr_role"] = c.role_at(wvr[victim]["roles"], np.array([on]))[0]
        r["wvr_client"] = int(victim == CLIENT)
        r["wvr_halt"] = int(((halts >= on) & (halts < w1)).any())
        r["wvr_latmax"] = np.nanmax(lat[w0:w1]) if w1 > w0 else np.nan
    rows.append(r)
keys = list(rows[0].keys())
tsv = os.path.join(out, "e14h_bursts%s.tsv" % a.suffix)
with open(tsv, "w") as f:
    f.write("\t".join(keys) + "\n")
    for r in rows:
        f.write("\t".join(str(r[k]) for k in keys) + "\n")
R = {k: np.array([r[k] for r in rows]) for k in keys}


def q(x, pc):
    return np.percentile(x, pc) if len(x) else float("nan")


def table(title, sel):
    print("\n%s" % title)
    print("  %-9s %6s | %-31s | %-14s | %-31s | %s" % ("burst ms", "count", "Synsus victim out ms p50/p90/p99", "Synsus sys stall",
                                                       "Waverunner sys stall p50/p90/p99", "leader hw halt"))
    print("  %-9s %6s | %-31s | %-14s | %-31s |" % ("", "", "  (past the burst's end p50)", "  ms mean/max", "  (back after the end p50)"))
    for b0, b1 in BUCKETS:
        k = sel & (R["dur"] > b0) & (R["dur"] <= b1)
        if not k.any():
            continue
        s = "  %-9s %6d" % ("(%d, %d]" % (b0, b1) if b1 < 99 else "> %d" % b0, k.sum())
        s += (" | %5.2f %5.2f %5.2f (%+5.2f)     " % (q(R["synsus_out"][k], 50), q(R["synsus_out"][k], 90), q(R["synsus_out"][k], 99),
                                                    q(R["synsus_out_past"][k], 50))) if sd else " | %31s" % "-"
        s += (" | %5.3f / %4d  " % (R["synsus_sys_stall"][k].mean(), R["synsus_sys_stall"][k].max())) if sd else " | %14s" % "-"
        s += (" | %5.1f %5.1f %5.1f (%+5.1f)      | %5.2f %%" % (q(R["wvr_sys_stall"][k], 50), q(R["wvr_sys_stall"][k], 90),
                                                               q(R["wvr_sys_stall"][k], 99), q(R["wvr_sys_back"][k], 50),
                                                               100 * R["wvr_halt"][k].mean())) if wd else " | -"
        print(s)


table("every burst, by duration", np.ones(len(rows), bool))
if sd:
    print("\nSynsus by the victim (every burst into that node's port):")
    for p, h in enumerate(PORT_HOST):
        k = R["port"] == p
        if k.any():
            print("  %s: %5d bursts, victim out p50 %.2f / p90 %.2f ms, past the end p50 %+.2f ms; system stall mean %.3f ms" % (
                h, k.sum(), q(R["synsus_out"][k], 50), q(R["synsus_out"][k], 90), q(R["synsus_out_past"][k], 50), R["synsus_sys_stall"][k].mean()))
if wd:
    for name, k in (("the victim leads", R["wvr_role"] == "leader"),
                    ("the victim follows and hosts the client", (R["wvr_role"] == "follower") & (R["wvr_client"] == 1)),
                    ("the victim follows, not the client's host", (R["wvr_role"] == "follower") & (R["wvr_client"] == 0)),
                    ("the victim's hardware is off (a resync in progress)", R["wvr_role"] == "off")):
        if k.any():
            table("Waverunner situation: %s (%d bursts, %.1f %%)" % (name, k.sum(), 100 * k.mean()), k)

print("\nwhole common span (%.0f s), time below half the median rate:" % ((hi - lo) / 1e3))
for key, v in series.items():
    seg = v[lo:hi + 1]
    print("  %-18s %8.3f s   (%.2f %% of the time)" % (key, (seg < 0.5 * med[key]).sum() / 1e3, 100 * (seg < 0.5 * med[key]).mean()))
if sd:
    for h in PORT_HOST:
        o = synsus[h]["out"]
        d_ = o[:, 1] - o[:, 0] if len(o) else np.zeros(0)
        k = d_ > 0.1
        print("  Synsus %s out: %d outages > 0.1 ms, %.2f s in all, p50 %.2f / p90 %.2f / max %.1f ms" % (
            h, k.sum(), d_[k].sum() / 1e3, q(d_[k], 50), q(d_[k], 90), d_.max() if len(d_) else 0))

print("\nlatency (us), every committed request:")
for name, d, hosts in (("Synsus incast, all nodes", sd, PORT_HOST), ("Synsus no incast", sn, PORT_HOST),
                       ("Waverunner incast", wd, (CLIENT,)), ("Waverunner no incast", wn, (CLIENT,))):
    xy = c.hist_ccdf(d, hosts, L) if d else None
    if xy is None:
        continue
    print("  %-24s p50 %8.2f  p99 %9.2f  p99.9 %10.2f  p99.99 %10.2f  max %10.1f" % (
        name, c.pct(xy, .5), c.pct(xy, .99), c.pct(xy, .999), c.pct(xy, .9999), xy[0][-1]))
for name, d, hosts in (("Synsus incast", sd, PORT_HOST), ("Synsus no incast", sn, PORT_HOST), ("Waverunner incast", wd, (CLIENT,)),
                       ("Waverunner no incast", wn, (CLIENT,))):
    if not d:
        continue
    pr = rj = 0
    for h in hosts:
        f = os.path.join(d, "%s_%d.log" % (h, L))
        t = open(f if os.path.exists(f) else os.path.join(d, "%s_%d.out" % (h, L))).read()
        m1, m2 = re.search(r"(?:proposed|offered)=(\d+)", t), re.search(r"rejected=(\d+)", t)
        secs = re.search(r"seconds=([\d.]+)", t)
        if m1 and m2:
            pr, rj = pr + int(m1.group(1)), rj + int(m2.group(1))
    if pr:
        print("  %-24s rejected %.3f %% of %d requests (%.3f M/s offered)" % (name, 100 * rj / pr, pr, pr / float(secs.group(1)) / 1e6 if secs else 0))
if OFF:
    os.remove(OFF)
print("\nwrote", tsv)
