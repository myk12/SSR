#!/usr/bin/env python3
"""e14_1h_tput.py - E14's 1-h runs at 50 Mops/s: each system's committed rate over the whole hour (2026-10-26, the author),
one panel a system, on the trace's time axis.

    e14_1h_tput.py [--exp e14_incast_1h] [--load 50] [--synsus-tag T] [--wvr-tag T] [--offsets FILE ...] [--bin-ms 1000]

Synsus: the log's rate = per ms the most any of the three replicas committed (the log advances while a majority runs; a
victim's own view drops to 0 while it is out). Waverunner: the commits its client (S1) sees. Thin: --fine-ms bins
(default 100 ms), so the dips of single bursts show; thick: --bin-ms bins. The per-ms series are cached next to the
runs (e14h_series<SUFFIX>.npz) for replotting.
"""
import argparse, os
import numpy as np
from runs import exp_dir
import figstyle as fs
import e14_common as c

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e14_incast_1h")
ap.add_argument("--load", type=int, default=50)
ap.add_argument("--synsus-tag", default="e14_shared_c4m500_incast_shared_ptrace_50mops_rand")
ap.add_argument("--wvr-tag", default="wvr_xtr_shared")
ap.add_argument("--offsets", nargs="*", default=[])
ap.add_argument("--bin-ms", type=int, default=1000)
ap.add_argument("--fine-ms", type=int, default=100)
ap.add_argument("--suffix", default="")
ap.add_argument("--wvr-cache", help="take Waverunner's series from e14h_series<WVR_CACHE>.npz, another run's cache (e.g. "
                "Synsus at its own 90 %% beside Waverunner at 50 Mops/s); each panel then has its own throughput axis")
ap.add_argument("--overlay", action="store_true", help="both systems in one panel on one throughput axis (the rates and the "
                "dips side by side)")
ap.add_argument("--norm", action="store_true", help="each system's rate divided by its own median (1 = its offered load): "
                "the dips of systems at different loads on one scale")
ap.add_argument("--log", type=float, metavar="BOTTOM", help="log throughput axis from BOTTOM Mops/s (bins below it, "
                "Waverunner's 100-ms zeros among them, are drawn at the bottom)")
ap.add_argument("--name", help="output name (default e14h_tput<SUFFIX>)")
ap.add_argument("--mu", metavar="SUFFIX", help="Mu's leader commits from e14_mu.py's e14h_series<SUFFIX>.npz (2026-10-27; 40 runs of "
                "90 s: the bins across a run boundary are left out)")
ap.add_argument("--only", nargs="*", help="draw only these systems (Synsus, Waverunner, Mu)")
ap.add_argument("--minutes", type=float, default=60, help="the span drawn from the trace's start (2026-11-03, the author: "
                "the paper's figure shows the first 10 minutes, the whole hour goes to the appendix)")
ap.add_argument("--stacked", action="store_true", help="a panel a system, each divided by its own median, the system named "
                "as a small title (2026-11-03, the author: the paper's Figure 18 at e14h_burst's size over 10 minutes, the "
                "appendix's whole hour at e14h_tput's): how steady each is against its own rate")
ap.add_argument("--size", help="figstyle size key, overlaid only: a small figure with the legend inside (2026-11-03: the paper's "
                "column figure beside the zoomed windows, e14h_window)")
a = ap.parse_args()
out = exp_dir(a.exp)
L, CMDS = a.load, 15
H3 = ("replica-s1", "replica-s3", "replica-s2")
cache = os.path.join(out, "e14h_series%s.npz" % a.suffix)
if os.path.exists(cache):
    z = np.load(cache)
    synsus, wvr = z["synsus"], z["wvr"]
else:
    off = None
    if a.offsets:
        off = "/tmp/e14_offsets_%d.txt" % os.getpid()
        with open(off, "w") as w:
            for x in a.offsets:
                w.write(open(x).read())
    sd, wd = c.newest(out, "%s_l%d" % (a.synsus_tag, L)), c.newest(out, "%s_l%d" % (a.wvr_tag, L))
    bins = [c.synsus_node(sd, h, L, off)["bins"] for h in H3]
    m = min(len(b) for b in bins)
    synsus = np.nanmax(np.vstack([b[:m] for b in bins]), axis=0)
    wvr = np.zeros(0)                                # no Waverunner run (Synsus alone, e.g. at its own 90 %)
    if wd:
        cols = c.wvr_node(wd, H3[0], L, off)["cols"]
        idx = cols.index.to_numpy()
        wvr = np.full(idx.max() + 1, np.nan)
        wvr[idx[idx >= 0]] = cols["own_committed"].to_numpy(float)[idx >= 0]
    np.savez_compressed(cache, synsus=synsus, wvr=wvr)
    if off:
        os.remove(off)


if a.wvr_cache:
    wvr = np.load(os.path.join(out, "e14h_series%s.npz" % a.wvr_cache))["wvr"]


def binned(v, ms):
    v = v[:3598 * 1000]       # the hour: Waverunner's schedule ends ~0.5 s before the trace's 3600th second
    n = len(v) // ms
    x = v[:n * ms].reshape(n, ms)
    ok = ~np.isnan(x).any(1)                       # whole bins inside the run only
    t = (np.arange(n) + 0.5) * ms / 1e3
    return t[ok], x[ok].sum(1) / ms * 1000 * CMDS / 1e6          # requests per ms -> Mops/s


panels = [("Synsus", synsus, fs.SYSTEMS["Synsus"]["color"])] + ([("Waverunner", wvr, fs.SYSTEMS["Waverunner"]["color"])] if len(wvr) else [])
if a.mu:
    panels.append(("Mu", np.load(os.path.join(out, "e14h_series%s.npz" % a.mu))["mu"], fs.SYSTEMS["Mu"]["color"]))
if a.only:
    panels = [p for p in panels if p[0] in a.only]
if a.stacked:
    XS = 1 if a.minutes <= 2 else 60
    low = a.size is not None and fs.SIZES[a.size][1] < fs.SIZES["e14h_tput"][1]
    small = a.size is not None and fs.SIZES[a.size][0] < fs.PAGE     # a full-width size (the appendix's lower hour) keeps the page's labels
    fig, axes = fs.figure(a.size or "e14h_tput", len(panels), 1, sharex=True, squeeze=False)
    for ax, (name, v, col) in zip(axes[:, 0], panels):
        med = np.nanmedian(v[:3598 * 1000])
        tf, yf = binned(v[:int(a.minutes * 60000)], a.fine_ms)
        tb, yb = binned(v[:int(a.minutes * 60000)], a.bin_ms)
        k = med * CMDS / 1e3                                   # the median in Mops/s
        ax.plot(tf / XS, yf / k, color=col, lw=0.3, alpha=0.4, label="%g-ms bins" % a.fine_ms)
        ax.plot(tb / XS, yb / k, color=col, lw=0.9, label="%g-s bins" % (a.bin_ms / 1e3))
        ax.set_ylim(0, 1.15)
        ax.set_yticks([0, 0.5, 1])
        ax.set_title("%s (median %.0f Mops/s)" % (name, k), fontsize=5.5 if small else fs.plt.rcParams["axes.titlesize"],
                     pad=1.5 if small else 3)
        ax.set_ylabel("Throughput / median" if not (small or low) else "")
    if small:
        fig.supylabel("Throughput / median", fontsize=fs.plt.rcParams["axes.labelsize"])
    elif low:      # the panels too low for a label each: one for both, left of the tick labels
        fig.supylabel("Throughput / median", fontsize=fs.plt.rcParams["axes.labelsize"], x=0.004)
    axes[-1, 0].set_xlim(0, a.minutes * 60 / XS)
    axes[-1, 0].set_xlabel("Time (s)" if XS == 1 else "Time (min)")
    if True:        # the two bin widths in ink above the panels (2026-11-23, the author: legends on top; was one a panel)
        from matplotlib.lines import Line2D
        fs.top_legend(fig, [Line2D([], [], color=fs.INK_MUTED, lw=0.5, alpha=0.6), Line2D([], [], color=fs.INK, lw=0.9)],
                      ["%g-ms bins" % a.fine_ms, "%g-s bins" % (a.bin_ms / 1e3)], ncol=2, spread=False)   # centred (2026-11-23)
    name = a.name or "e14h_tput_stacked" + a.suffix
    fs.save(fig, out, name)
    print("wrote", os.path.join(out, name + ".png"))
    raise SystemExit
one = a.overlay
XS = 1 if a.minutes <= 2 else 60          # spans of a minute or two read in seconds
fig, axes = fs.figure(a.size if a.size else "e14h_tput1" if one or len(panels) == 1 else "e14h_tput3" if len(panels) == 3 else "e14h_tput",
                      1 if one else len(panels), 1, sharex=True,
                      sharey=not a.wvr_cache, squeeze=False)
axes = [axes[0, 0]] * len(panels) if one else axes[:, 0]
top = 1.25 * max(np.nanmedian(v[:3598 * 1000]) for _, v, _ in panels) * 1000 * CMDS / 1e6
for pi, (ax, (name, v, col)) in enumerate(zip(axes, panels)):
    zo = 2 * (len(panels) - pi)                     # overlaid: the first system on top
    tf, yf = binned(v, a.fine_ms)
    tb, yb = binned(v, a.bin_ms)
    med = np.nanmedian(v[:3598 * 1000]) * 1000 * CMDS / 1e6
    print("%-10s %g-s bins: mean %.2f, min %.2f, p1 %.2f Mops/s; %g-ms bins: min %.2f, p1 %.2f, below 40 Mops/s %.2f %%" % (
        name, a.bin_ms / 1e3, yb.mean(), yb.min(), np.percentile(yb, 1), a.fine_ms, yf.min(), np.percentile(yf, 1), 100 * (yf < 40).mean()))
    if a.norm:
        yf, yb = yf / med, yb / med
        print("%-10s of its median: %g-s bins min %.3f; %g-ms bins min %.3f, p1 %.3f, below 0.8 %.2f %%, below 0.5 %.2f %%" % (
            name, a.bin_ms / 1e3, yb.min(), a.fine_ms, yf.min(), np.percentile(yf, 1), 100 * (yf < 0.8).mean(), 100 * (yf < 0.5).mean()))
    ax.plot(tf / XS, yf, color=col, lw=0.3, alpha=0.35, zorder=zo, label=("%s, %g-ms bins" % (name, a.fine_ms)) if one else "%g-ms bins" % a.fine_ms)
    ax.plot(tb / XS, yb, color=col, lw=0.9, zorder=zo + 1, label=("%s at %.0f Mops/s, %g-s bins" % (name, med, a.bin_ms / 1e3)) if one
            else "%g-s bins" % (a.bin_ms / 1e3))
    ax.axhline(1 if a.norm else med, color=fs.INK_MUTED, lw=0.7, linestyle=":")
    if not one:
        ax.set_title("%s at %.0f Mops/s" % (name, med) if a.wvr_cache else name, fontsize=fs.plt.rcParams["axes.titlesize"], pad=3)
        if a.wvr_cache:
            ax.set_ylim(0, 1.25 * med)
        ax.legend(loc="lower right", fontsize=6, ncol=2)
    ax.set_ylabel("Throughput / its median" if a.norm else "Throughput (Mops/s)")
axes[-1].set_xlabel("Time (s)" if XS == 1 else "Time (min)")
axes[-1].set_xlim(0, a.minutes * 60 / XS)
if a.log:
    for ax in axes:
        ax.set_yscale("log", nonpositive="clip")
        ax.set_ylim(a.log, top)
        ax.set_yticks([t for t in (1, 2, 5, 10, 20, 50, 100, 200, 500) if a.log <= t <= top])
        ax.yaxis.set_major_formatter(fs.plt.ScalarFormatter())
        ax.yaxis.set_minor_formatter(fs.plt.NullFormatter())
elif a.norm:
    axes[-1].set_ylim(0, 1.15)
elif a.size:
    axes[-1].set_ylim(0, 300)                                  # as e14_window.py's panels
elif not a.wvr_cache or one:
    axes[-1].set_ylim(0, top)
name = a.name or "e14h_tput" + a.suffix
if one and a.size:
    h, l = axes[0].get_legend_handles_labels()
    if a.minutes > 10:     # the appendix's hour, full width (2026-11-28, the author: a detailed legend): both bin widths,
        from matplotlib.lines import Line2D     # the systems' medians; the 100-ms samples a little darker than the lines
        hh = [h[1], h[3]] + [Line2D([], [], color=h[i].get_color(), lw=0.8, alpha=0.6) for i in (0, 2)]
        ll = ["%s, 1-s bins" % l[i].split(" at ")[0] for i in (1, 3)] + [l[0], l[2]]     # no medians (2026-11-28, the author)
        axes[0].set_ylim(0, 250)          # the legend in one row above the axes (2026-11-28, the author)
        axes[0].set_yticks([0, 50, 100, 150, 200, 250])
        fs.top_legend(fig, hh, ll, ncol=4, spread=False, handlelength=1.6, columnspacing=1.2)
        fs.save(fig, out, name)
        print("wrote", os.path.join(out, name + ".png"))
        raise SystemExit
    axes[0].legend([h[i] for i in (1, 3)], [l[i].split(" at ")[0] for i in (1, 3)], loc="upper left", fontsize=6, ncol=2,
                   handlelength=1.6, columnspacing=1.0, frameon=True, framealpha=1, edgecolor="none", borderaxespad=0.2,
                   borderpad=0.2)
    fs.save(fig, out, name)
elif one:
    h, l = axes[0].get_legend_handles_labels()
    order = [1, 3, 0, 2] if len(h) == 4 else range(len(h))        # the 1-s lines first
    # one row above the axes, centred, as the stacked figure's (2026-11-28, the author: the appendix's hour in one panel)
    fs.top_legend(fig, [h[i] for i in order], [l[i] for i in order], ncol=len(h), spread=False)
    fs.save(fig, out, name)
else:
    fs.save(fig, out, name)
print("wrote", os.path.join(out, name + ".png"))
