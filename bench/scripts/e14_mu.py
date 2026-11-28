#!/usr/bin/env python3
"""e14_mu.py - E14 for Mu (2026-10-27, the author): Mu under the same hour of incast as SSR and Waverunner (e14_1h.py),
burst by burst.

    e14_mu.py [--exp e14_incast_1h] [--tag mu_xtr_shared_l90] [--since STAMP] [--window-ms 200] [--suffix _mu]

The runs: one a 90-s segment of trace_seed7_1h_3ports.txt (xtraffic_base.sh mu, VICTIM=random, MU_LOG_GIB=24: Mu's
log does not recycle in the released code, so an hour is 40 runs; each run's meta.txt names its segment). Mu at 90 % of
its capacity (189000 960-B requests/s, only the leader -14 proposing); the trace's fourth column picks the burst's port:
0 = the leader (-14), 1 = gpu-01, 2 = gpu-02 (followers).
Clocks: the bursts are scheduled by -13's ConnectX PHC (start + the trace's offset); -14's PHC follows it (ptp.sh, the
RDMA domain); main-ol's 1-ms series counts from its t0 on CLOCK_MONOTONIC_RAW, and raw_phc_pairs.py's (raw, PHC) pairs
on -14 map one onto the other. Every series bin is placed at its trace millisecond, segment k at k x 90 s.
Per burst, as e14_1h.py: the window [on, min(next on, on + window)), the series' median m over the hour,
  stall  ms with the leader's commits below m / 2      back  ms from the burst's end until >= m / 2 for 5 ms in a row
Writes e14h_bursts<SUFFIX>.tsv (on, dur, port, mu_sys_stall, mu_sys_back) and e14h_series<SUFFIX>.npz (mu = the
1-ms series in trace time, rej = the rejected requests per ms, hist_lo / hist_n = every run's latency histogram
merged); prints the tables, totals and latency percentiles.
"""
import argparse, glob, os, re
import numpy as np
from runs import exp_dir
import e14_common as c

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e14_incast_1h")
ap.add_argument("--tag", default="mu_xtr_shared_l90")
ap.add_argument("--since", default="20261027_2130")
ap.add_argument("--window-ms", type=float, default=200)
ap.add_argument("--suffix", default="_mu")
a = ap.parse_args()
out = exp_dir(a.exp)
SEG_MS = 90_000
BUCKETS = ((0, 1), (1, 2), (2, 5), (5, 10), (10, 99))
ROLE = ("leader -14", "follower gpu-01", "follower gpu-02")

runs = [d for d in sorted(glob.glob(os.path.join(out, "2026*_" + a.tag))) if os.path.basename(d) >= a.since]
segs = {}
for d in runs:
    m = re.search(r"^segment (\d+) of", c.meta(d), re.M)
    if m:
        segs[int(m.group(1))] = d               # a segment run twice: the later run
N = (max(segs) + 1) * SEG_MS + 1000
mu = np.full(N, np.nan)
rej = np.full(N, np.nan)
bursts, ports = [], []
hist_dirs = []
for k, d in sorted(segs.items()):
    start = c.trace_start(d)
    ser = open(os.path.join(d, "inet-p4lab-14_90.series")).read()
    t0 = int(re.search(r"t0_raw_ns (\d+)", ser).group(1))
    sec = float(re.search(r"SCHEDULE t0_raw_ns=\d+ seconds=([\d.]+)", open(os.path.join(d, "inet-p4lab-14_90.log")).read()).group(1))
    ms = np.array([[int(x) for x in l.split()[1:]] for l in ser.splitlines() if l.startswith("MS ")])
    p = np.array([[int(x) for x in l.split()[1:3]] for l in open(os.path.join(d, "inet-p4lab-14_90.pairs")) if l.startswith("PAIR ")])
    nbin = int(sec * 1000)
    v = np.zeros(nbin)
    r = np.zeros(nbin)
    keep = ms[:, 0] < nbin
    v[ms[keep, 0]] = ms[keep, 1]
    r[ms[keep, 0]] = ms[keep, 2]
    # each bin's middle in raw time -> PHC (the pairs' line, interpolated) -> ms since the senders' start
    raw = t0 + (np.arange(nbin) + 0.5) * 1e6
    phc = np.interp(raw, p[:, 0], p[:, 1], left=np.nan, right=np.nan)
    if np.isnan(phc).any():          # outside the pairs: extrapolate with the fit of the whole run
        f = np.polyfit(p[:, 0] - p[0, 0], p[:, 1] - p[0, 1], 1)
        phc = np.where(np.isnan(phc), np.polyval(f, raw - p[0, 0]) + p[0, 1], phc)
    tr = np.floor((phc - start) / 1e6).astype(np.int64)
    ok = (tr >= 0) & (tr < SEG_MS)
    mu[k * SEG_MS + tr[ok]] = v[ok]
    rej[k * SEG_MS + tr[ok]] = r[ok]
    b, prt = c.trace_bursts(d, ports=True)
    bursts.append(b + k * SEG_MS)
    ports.append(prt)
    hist_dirs.append(d)
B, PORT = np.vstack(bursts), np.concatenate(ports)
cover = ~np.isnan(mu)
med = np.nanmedian(mu)
print("runs %d (segments %s..%s), covered %.1f s of trace time; leader's commits median %.1f /ms (%.3f Mops/s), "
      "rejected %.3f %% of the offered" % (len(segs), min(segs), max(segs), cover.sum() / 1e3, med, med * 15 / 1e3,
                                           100 * np.nansum(rej) / (np.nansum(rej) + np.nansum(mu))))


def dip(w0, w1, off):
    seg = mu[w0:w1] < 0.5 * med
    back = 0.0
    if seg.any():
        f = np.flatnonzero(seg)[0]
        j = np.flatnonzero(np.convolve(~seg, np.ones(5), "valid")[f:] == 5)
        back = (j[0] + f + w0 - off) if len(j) else (w1 - off)
    return int(seg.sum()), back


rows = []
nxt_all = np.r_[B[1:, 0], np.inf]
for (on, off), p, nx in zip(B, PORT, nxt_all):
    w0, w1 = int(np.floor(on)), int(np.ceil(min(nx, on + a.window_ms)))
    if w1 > N or not cover[w0:w1].all():
        continue                                       # the window not inside a run
    st, bk = dip(w0, w1, off)
    rows.append((on, off - on, int(p), st, bk))
R = np.array(rows)
tsv = os.path.join(out, "e14h_bursts%s.tsv" % a.suffix)
with open(tsv, "w") as f:
    f.write("on\tdur\tport\tmu_sys_stall\tmu_sys_back\n")
    for r in rows:
        f.write("%.3f\t%.3f\t%d\t%d\t%.3f\n" % r)
print("bursts inside the runs: %d of %d" % (len(R), len(B)))


def q(x, pc):
    return np.percentile(x, pc) if len(x) else float("nan")


def table(title, sel):
    print("\n%s" % title)
    print("  %-9s %6s | %-29s | %-29s" % ("burst ms", "count", "stall ms p50/p90/p99 (mean)", "back after the end p50/p90"))
    for b0, b1 in BUCKETS:
        k = sel & (R[:, 1] > b0) & (R[:, 1] <= b1)
        if not k.any():
            continue
        print("  %-9s %6d | %5.1f %5.1f %5.1f (%6.2f)    | %+6.1f %+6.1f" % (
            "(%d, %d]" % (b0, b1) if b1 < 99 else "> %d" % b0, k.sum(), q(R[k, 3], 50), q(R[k, 3], 90), q(R[k, 3], 99),
            R[k, 3].mean(), q(R[k, 4], 50), q(R[k, 4], 90)))


table("Mu, every burst, by duration", np.ones(len(R), bool))
for p, name in enumerate(ROLE):
    table("Mu, bursts into the %s's port (%d)" % (name, (R[:, 2] == p).sum()), R[:, 2] == p)
below = (mu[cover] < 0.5 * med).sum() / 1e3
print("\nwhole covered span (%.0f s): leader's commits below half the median %.3f s (%.2f %%), scaled to an hour %.1f s" % (
    cover.sum() / 1e3, below, 100 * below / (cover.sum() / 1e3), below * 3600 / (cover.sum() / 1e3)))
sec1 = np.array([np.nanmean(mu[i:i + 1000]) for i in range(0, N - 1000, 1000) if cover[i:i + 1000].all()])
print("1-s bins: min %.3f, p1 %.3f Mops/s (median %.3f)" % (sec1.min() * 15 / 1e3, q(sec1, 1) * 15 / 1e3, np.median(sec1) * 15 / 1e3))

# latency: every committed request of every run, the merged histograms
bins = {}
for d in hist_dirs:
    h = c.hist(d, ("inet-p4lab-14",), 90)
    if h is None:
        continue
    for lo, n in zip(*h):
        bins[lo] = bins.get(lo, 0) + n
k = np.array(sorted(bins))
n = np.array([bins[x] for x in k])
cdf = np.cumsum(n) / n.sum()
np.savez_compressed(os.path.join(out, "e14h_series%s.npz" % a.suffix), mu=mu, rej=rej, hist_lo=k, hist_n=n)
print("\nlatency (us), every committed request (%d): " % n.sum() + ", ".join(
    "%s %.1f" % (name, (k[np.argmax(cdf >= pc)] + 5) / 1e3) for name, pc in
    (("p50", .5), ("p99", .99), ("p99.9", .999), ("p99.99", .9999))) + ", max %.0f" % ((k[-1] + 5) / 1e3))
