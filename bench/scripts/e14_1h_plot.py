#!/usr/bin/env python3
"""e14_1h_plot.py - the figures of E14's 1-h runs at 50 Mops/s (2026-10-26), from e14_1h.py's e14h_bursts.tsv (one line a
burst) and the runs' latency histograms.

    e14_1h_plot.py [--exp e14_incast_1h] [--load 50]

  e14h_lost   per burst, the time each system lost against the burst's duration (0.5-ms classes, the median line and
              the 10-90 % band): Synsus's victim (its outage; the other replicas go on), Synsus's system (the log at a normal
              replica below half its rate; ~0), Waverunner's system (its client's commits below half their rate), split
              by S1's role when the burst starts if both roles occur; the dotted diagonal is the burst itself.
  e14h_ccdf   every committed request's latency over the hour, with and without the incast.
"""
import argparse, os
import numpy as np
import pandas as pd
from runs import exp_dir
import figstyle as fs
import e14_common as c

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e14_incast_1h")
ap.add_argument("--load", type=int, default=50)
ap.add_argument("--synsus-tag", default="e14_shared_c4m500_incast_shared_ptrace_50mops_rand")
ap.add_argument("--synsus-none-tag", default="e14_shared_c4m500_none_shared_ptrace_50mops")
ap.add_argument("--wvr-tag", default="wvr_xtr_shared")
ap.add_argument("--suffix", default="", help="e14h_bursts<SUFFIX>.tsv in, figures e14h_*<SUFFIX> out")
ap.add_argument("--min-n", type=int, default=30, help="a duration class needs this many bursts to be drawn")
ap.add_argument("--out-suffix", help="the figures' suffix (default --suffix)")
ap.add_argument("--mu", metavar="SUFFIX", help="add Mu (e14_mu.py's e14h_bursts<SUFFIX>.tsv / e14h_series<SUFFIX>.npz, "
                "2026-10-27): its system split by the victim's role, its latency in the CCDF")
ap.add_argument("--small", action="store_true", help="e14h_lost at the size of e4_cdf (2026-11-03, the author: beside "
                "the paper's other half-column figures), short labels, the legend above in two columns")
ap.add_argument("--xmax", type=float, default=20, help="e14h_lost's longest burst duration (ms)")
a = ap.parse_args()
out = exp_dir(a.exp)
OS = a.suffix if a.out_suffix is None else a.out_suffix
L = a.load
SYNSUS_C, WVR_C = fs.SYSTEMS["Synsus"]["color"], fs.SYSTEMS["Waverunner"]["color"]
R = pd.read_csv(os.path.join(out, "e14h_bursts%s.tsv" % a.suffix), sep="\t")
edges = np.arange(0, 21, 0.5)
cls = np.digitize(R["dur"], edges) - 1
mid = (edges[:-1] + edges[1:]) / 2


def band(ax, y, sel, color, label, ls="-"):
    xs, p10, p50, p90 = [], [], [], []
    for i in range(len(mid)):
        k = sel & (cls == i)
        if k.sum() >= a.min_n:
            v = y[k]
            xs.append(mid[i]); p10.append(np.percentile(v, 10)); p50.append(np.percentile(v, 50)); p90.append(np.percentile(v, 90))
    if xs:
        ax.fill_between(xs, p10, p90, color=color, alpha=0.18, lw=0)
        ax.plot(xs, p50, color=color, lw=1.2, linestyle=ls, label=label)


fig, ax = fs.figure("e14h_lost_small" if a.small else "e14h_lost")
LB = (dict(burst="Burst", vic="Synsus victim", sys="Synsus log", wl="Waverunner, leader", wf="Waverunner, follower") if a.small else
      dict(burst="The burst", vic="Synsus victim", sys="Synsus system", wl="Waverunner system, victim leads",
           wf="Waverunner system, victim follows"))
allk = np.ones(len(R), bool)
if not a.small:      # 2026-11-23 (the author): no burst diagonal in the paper's small figure
    ax.plot([0, 20], [0, 20], color=fs.INK_MUTED, lw=0.8, linestyle=":", label=LB["burst"])
if "synsus_out" in R:
    band(ax, R["synsus_out"].to_numpy(), allk, SYNSUS_C, LB["vic"])
    band(ax, R["synsus_sys_stall"].to_numpy(), allk, SYNSUS_C, LB["sys"], ls="--")
if "wvr_sys_stall" in R:
    roles = R["wvr_role"].astype(str)
    both = (roles == "leader").sum() >= a.min_n and (roles == "follower").sum() >= a.min_n
    if both:
        band(ax, R["wvr_sys_stall"].to_numpy(), (roles == "leader").to_numpy(), WVR_C, LB["wl"])
        band(ax, R["wvr_sys_stall"].to_numpy(), (roles == "follower").to_numpy(), "#6fa0e0", LB["wf"], ls="-.")   # a light Waverunner blue (was green #7fbf9f, 2026-11-23)
    else:
        band(ax, R["wvr_sys_stall"].to_numpy(), allk, WVR_C, "Waverunner system")
if a.mu:
    MU_C = fs.SYSTEMS["Mu"]["color"]
    M = pd.read_csv(os.path.join(out, "e14h_bursts%s.tsv" % a.mu), sep="\t")
    mcls = np.digitize(M["dur"], edges) - 1

    def band_mu(sel, label, ls):
        xs, p10, p50, p90 = [], [], [], []
        for i in range(len(mid)):
            k = sel & (mcls == i)
            if k.sum() >= a.min_n:
                v = M["mu_sys_stall"].to_numpy()[k]
                xs.append(mid[i]); p10.append(np.percentile(v, 10)); p50.append(np.percentile(v, 50)); p90.append(np.percentile(v, 90))
        if xs:
            ax.fill_between(xs, p10, p90, color=MU_C, alpha=0.18, lw=0)
            ax.plot(xs, p50, color=MU_C, lw=1.2, linestyle=ls, label=label)
    band_mu((M["port"] == 0).to_numpy(), "Mu system, victim leads (2.85 Mops/s)", "-")
    band_mu((M["port"] != 0).to_numpy(), "Mu system, victim follows (2.85 Mops/s)", "-.")
ax.set_xlim(0, a.xmax)
ax.set_ylim(0, None)
ax.set_xlabel("Burst duration (ms)")
ax.set_ylabel("Time lost (ms)" if a.small else "Time lost per burst (ms)")   # small: the caption says "to each burst" (2026-11-23)
if a.small:          # the legend above the axes (2026-11-23, the author), a column a system under its name
    ax.set_xticks([0, 4, 8, 12])
    ax.set_ylim(-2.5, None)     # below 0 so the lines at 0 (Synsus's system) clear the axis (2026-11-23)
    h, l = ax.get_legend_handles_labels()
    lh = [fs.legend_header(fs.DISPLAY_NAME), h[l.index(LB["vic"])], h[l.index(LB["sys"])],
         fs.legend_header("Waverunner"), h[l.index(LB["wl"])], h[l.index(LB["wf"])]]
    # 2026-11-23 (the author: what is "log"?): the victim replica and the whole system; Waverunner by the role hit
    ll = [fs.DISPLAY_NAME, "victim", "system", "Waverunner", "leader hit", "follower hit"]
    lg = fs.top_legend(fig, lh, ll, ncol=2, spread=False)   # centred (2026-11-23)
    for t, txt in zip(lg.get_texts(), ll):
        if txt in (fs.DISPLAY_NAME, "Waverunner"):
            t.set_fontweight("bold")
            t.set_gid("header")       # flush left over its column (figstyle)
    fs.save(fig, out, "e14h_lost" + OS)
else:
    fig.legend(*ax.get_legend_handles_labels(), loc="upper center", ncol=2, fontsize=6, bbox_to_anchor=(0.5, 1.0),
               handlelength=2.2, columnspacing=1.0)       # above the axes: inside, every corner had a band under it
    fs.save(fig, out, "e14h_lost" + OS, rect=(0, 0, 1, 0.72 if a.mu else 0.80), center_legend=True)

fig, ax = fs.figure("e14h_ccdf")
sd, sn = c.newest(out, "%s_l%d" % (a.synsus_tag, L)), c.newest(out, "%s_l%d" % (a.synsus_none_tag, L))
wd, wn = c.newest(out, "%s_l%d" % (a.wvr_tag, L)), c.newest(out, "wvr_none_l%d" % L)
H3 = ("replica-s1", "replica-s3", "replica-s2")
for label, d, hosts, col, ls in (("Synsus, no incast", sn, H3, SYNSUS_C, ":"), ("Synsus, incast", sd, H3, SYNSUS_C, "-"),
                                 ("Waverunner, no incast", wn, ("replica-s1",), WVR_C, ":"),
                                 ("Waverunner, incast", wd, ("replica-s1",), WVR_C, "-")):
    xy = c.hist_ccdf(d, hosts, L) if d else None
    if xy is None:
        continue
    ax.plot(*xy, color=col, linestyle=ls, lw=1.2, label=label)
if a.mu:
    z = np.load(os.path.join(out, "e14h_series%s.npz" % a.mu))
    cum = np.cumsum(z["hist_n"])
    ax.plot((z["hist_lo"] + 5) / 1e3, 1.0 - cum / cum[-1] + 1e-12, color=fs.SYSTEMS["Mu"]["color"], lw=1.2,
            label="Mu, incast (2.85 Mops/s)")
    mn = c.newest(out, "mu_none_l90")                     # the 90-s run without cross traffic
    xy = c.hist_ccdf(mn, ("replica-s4",), 90) if mn else None
    if xy is not None:
        ax.plot(*xy, color=fs.SYSTEMS["Mu"]["color"], linestyle=":", lw=1.2, label="Mu, no incast (2.85 Mops/s)")
ax.set_xscale("log")
ax.set_yscale("log")
ax.set_ylim(1e-7, 1.2)
ax.set_xlabel("Latency (µs)")
ax.set_ylabel("CCDF")
if a.mu:     # six lines: the legend above the axes, in the figure's own space
    fig.legend(*ax.get_legend_handles_labels(), loc="upper center", ncol=2, fontsize=6, bbox_to_anchor=(0.5, 1.0),
               handlelength=2.2, columnspacing=1.0)
    fs.save(fig, out, "e14h_ccdf" + OS, rect=(0, 0, 1, 0.74), center_legend=True)
else:
    ax.legend(loc="lower left", fontsize=6)
    fs.save(fig, out, "e14h_ccdf" + OS)
print("wrote e14h_lost%s, e14h_ccdf%s in %s" % (OS, OS, out))
