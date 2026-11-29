#!/usr/bin/env python3
"""e1_plot.py - E1: Synsus against the baselines, latency against throughput over the load ladder (EVALUATION.md E1).

    e1_plot.py [--system NAME=[EXP/]TAG[@STAMP] ...] [--tail p999|p99] [--log] [--cmd-bytes N] [--label TEXT]

THE CLAIM: Synsus is at least as fast as the baselines in latency and throughput
and, above all, DETERMINISTIC under varying load: its mean, its tail and its
maximum stay where they are from 10 % to past saturation, while a baseline's
tail and maximum climb with the load. Hence one figure of three panels side by
side, same x axis, one statistic each:

  mean    the mean commit latency (the nodes' mean)
  tail    p99.9 (--tail p99 for p99), the WORST node's
  max     the maximum, the worst node's

x is the throughput the replicated log reaches at each load point, as one
replica sees it (own committed requests + the peers' delivered, per second;
the nodes' mean), in commands of --cmd-bytes (default 64: 31 to a 2 KiB
fragment); y is the latency from a request's creation to its commit seen by
its proposer (t6 - t0). Every load point is one marker; the ladder is
10..90, 99 and 110 % of the configured capacity (frags x rounds/s; sweep.sh),
so the last two show what happens at and past saturation. A point where a
node's open-loop producer could not keep its schedule is left out
(runs.sweep_points: then the latency is the producer's backlog, not the
system's). Past 100 % Synsus rejects what does not fit (the proposal ring is
bounded) instead of queueing it: its latency stays bounded and the rejection
rate (in the table) is the overload signal.

Every system is a run tagged with its name in results/e1_comparison (sweep.sh
e1_comparison/synsus ...). --system adds one: NAME a figstyle.SYSTEMS name (its
colour and marker), TAG its runs' tag (EXP/TAG: in another experiment, e.g.
Synsus's 4 us sweep from E2), STAMP a run other than the newest. A
baseline's run needs a sweep.tsv with the same columns (load_pct, host,
committed_rps, peers, seconds, lost, own_synced, own_unmatched, committed,
sched_lag_max_us, rejected, proposed, lat_mean, lat_p50, lat_p99, lat_p999,
lat_max, lat_min). Default: Synsus=synsus.

Writes e1.pdf / e1.png and e1_table.tsv into results/e1_comparison/ (figstyle
SIZES["e1"]).
"""
import argparse, os
import numpy as np
import runs
from runs import exp_dir, run_dir, sweep_points, frag_bytes
import figstyle as fs
from matplotlib.ticker import LogLocator

EXP = "e1_comparison"
ap = argparse.ArgumentParser()
ap.add_argument("--system", action="append", default=[], metavar="NAME=TAG[@STAMP]")
ap.add_argument("--tail", choices=("p999", "p99"), default="p999")
ap.add_argument("--host", action="append", default=[], metavar="NAME:HOST",
                help="that system's latency from HOST alone (runs.sweep_points host=): Synsus on S2, where Waverunner's leader is")
ap.add_argument("--log", action="store_true", help="log latency axes (for baselines whose max runs away)")
ap.add_argument("--xlog", action="store_true",
                help="log throughput axes (NOPaxos at ~0.16 Mops/s against Synsus's 185: three decades)")
ap.add_argument("--cmd-bytes", type=int, default=64)
ap.add_argument("--min-load", type=int, default=0, help="draw load points from this %% up (the table keeps all)")
ap.add_argument("--loads", help="draw only these load points, e.g. 10,30,50,70,90,95 (2026-11-01, the author: every "
                "comparison figure from now on)")
ap.add_argument("--panels", choices=("all", "mean", "meanmax"), default="all",
                help="mean: the mean panel alone, figure e1_mean (the author's E1 figure, 2026-10-10); meanmax: mean | max "
                     "(2026-10-15, the author: the 110 %% maxima in the comparison)")
ap.add_argument("--ymax-max", type=float, help="the max panel's latency limit (us), when it differs from --ymax")
ap.add_argument("--label", default="")
ap.add_argument("--skip", action="append", default=[], metavar="NAME:LOAD",
                help="leave this system's load point out of the figure (the table keeps it): scarHW-P's 40 and 50 %% "
                     "points of 2026-10-14, where S1's engine halted in all three attempts")
ap.add_argument("--sat-lag", action="append", default=[], metavar="NAME:US",
                help="this system's saturation rule at US of producer lag instead of runs.SATURATED_LAG_US: SW-Synsus's "
                     "S6 producer stalls once a run for 0.9-1.2 ms (host noise, its schedule is kept otherwise)")
ap.add_argument("--to-top", action="append", default=[], metavar="NAME",
                help="a system that saturates before its nominal capacity (it halts, or cannot keep up): its curve "
                     "goes on from its last drawn point straight up to the top of the axes (2026-10-15, the author)")
ap.add_argument("--name", help="output stem instead of e1 / e1_mean (the 2026-10-14 comparison: e1_cmp)")
ap.add_argument("--ratio", action="append", default=[], metavar="REF:OTHER@Y",
                help="mean panel: a double arrow at latency Y (us) from OTHER's peak throughput to REF's, labelled with "
                     "the ratio; a peak = the highest rate any of the system's points delivered, saturated ones included "
                     "(as e6_scal_cmp; the curve itself stops at the last unsaturated point)")
ap.add_argument("--peak-label", action="append", default=[], metavar="NAME[@DX,DY,HA]",
                help="mean panel: write NAME's peak throughput at the end of its curve, offset DX,DY points with "
                     "alignment HA (default -4,6,right); a curve that leaves the top is labelled where it leaves")
ap.add_argument("--min-label", action="append", default=[], metavar="NAME[@DX,DY,HA]",
                help="mean panel: write NAME's lowest mean latency at that point (default offset 0,-9,center); a point "
                     "left of the axis (Mu's at 0.3 Mops/s) is labelled at the left edge, on the curve, with an arrow")
ap.add_argument("--label-size", type=float, default=6.5, help="font size of the --peak-label / --min-label numbers")
ap.add_argument("--line-width", type=float, help="the curves' width (figstyle's mean line, 1.2 pt) for this figure only")
ap.add_argument("--marker-size", type=float, help="the markers' size (figstyle's MARKER_SIZE, 3.5) for this figure only")
ap.add_argument("--band", action="append", default=[], metavar="LABEL@YTOP[@COLOR[@XFRAC[@DY]]]",
                help="mean panel: shade the latency axis from its bottom to YTOP us with a light COLOR and write LABEL "
                     "inside at XFRAC of the axis width (2026-11-25, the author: the testbed's round-trip floor of each NIC "
                     "kind, below which no system's latency can fall); drawn in the order given, lowest first")
ap.add_argument("--ymin", type=float, help="latency axis start (us): room under the curves for the --ratio arrows")
ap.add_argument("--xmin", type=float, help="throughput axis start (Mops/s); points left of it are cut (e1_cmp: 1)")
ap.add_argument("--ymax", type=float, help="latency axis limit (us); a curve past it runs off the top (e1_cmp: 1e3)")
ap.add_argument("--inset", type=float, metavar="XMAX",
                help="linear throughput axis only: a zoom of 0..XMAX Mops/s in the empty upper right of the mean panel, "
                     "where the low-throughput systems (Mu, NOPaxos, scarHW) are a few pixels wide otherwise")
ap.add_argument("--inset-skip", action="append", default=[], metavar="NAME",
                help="leave this system out of the inset (SW-Synsus: one lone point at 13 Mops/s, its curve is the main panel's)")
ap.add_argument("--inset-ymax", type=float, help="the inset's latency limit (us), below the main panel's (e1_cmp_lin: 1e2)")
ap.add_argument("--inset-at", default="0.40,0.50,0.34,0.46", metavar="X,Y,W,H", help="the inset's box in axes fractions")
ap.add_argument("--size", help="figstyle.SIZES entry instead of e1 / e1_mean (the comparison: e1_cmp, full width)")
ap.add_argument("--legend-cols", type=int, help="--legend-out: columns (default half the systems: two rows)")
ap.add_argument("--legend-out", action="store_true", help="the legend above the axes, in rows (many systems)")
a = ap.parse_args()
# 2026-11-21 (the author): the one-column comparison (nine curves) read too heavy at figstyle's widths
if a.line_width:
    for k in ("mean", "p50"):
        fs.STATS[k]["linewidth"] = a.line_width
if a.marker_size:
    fs.MARKER_SIZE = a.marker_size

systems = []
for spec in a.system or ["Synsus=synsus"]:
    name, _, tag = spec.rpartition("=")         # rpartition: a name may hold "=" (D=2)
    tag, _, stamp = tag.partition("@")
    exp, _, tg = tag.rpartition("/")          # EXP/TAG: a run of another experiment (E2's 4 us sweep)
    d = run_dir(exp or EXP, tg, stamp or None)
    print("run:", name, d)
    lag = [float(x.rpartition(":")[2]) for x in a.sat_lag if x.rpartition(":")[0] == name]
    keep, runs.SATURATED_LAG_US = runs.SATURATED_LAG_US, lag[0] if lag else runs.SATURATED_LAG_US
    pts, hosts = sweep_points(d, dict(h.rsplit(":", 1) for h in a.host).get(name))
    runs.SATURATED_LAG_US = keep
    skip = {int(x.rpartition(":")[2]) for x in a.skip if x.rpartition(":")[0] == name}
    systems.append(dict(name=name, dir=d, pts=[p for p in pts if not p["saturated"] and p["nodes"] and p["load"] >= a.min_load
                                               and (not a.loads or p["load"] in {int(x) for x in a.loads.split(",")})
                                               and p["load"] not in skip],
                        all=pts, cmds=frag_bytes(d) // a.cmd_bytes))
out = exp_dir(EXP)

STEM = a.name or ("e1" if a.panels == "all" else "e1_mean")
with open(os.path.join(out, STEM + "_table.tsv"), "w") as f:
    f.write("# runs: %s\n" % " ".join("%s=%s" % (s["name"], os.path.basename(s["dir"])) for s in systems))
    f.write("system\tload_pct\tlog_Mops_s_%dB\tmean_us\tp50_us\tp99_us\tp999_us\tmax_us\tp99_worst_us\tp999_worst_us"
            "\tmax_worst_us\trejected_pct\tnodes_counted\tsaturated\n" % a.cmd_bytes)
    for s in systems:
        for p in s["all"]:
            f.write("%s\t%d\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%d\t%d\n" % (
                s["name"], p["load"], p["frag"] * s["cmds"] / 1e6, p["mean"], p["p50"], p["p99"], p["p999"],
                p["max"], p["p99_worst"], p["p999_worst"], p["max_worst"], p["rej"], p["nodes"], p["saturated"]))

PANELS = [("mean", "Mean latency (µs)"),
          (a.tail + "_worst", ("P99.9" if a.tail == "p999" else "P99") + " latency (µs)"),
          ("max_worst", "Max latency (µs)")]
if a.panels == "mean":
    PANELS = PANELS[:1]
elif a.panels == "meanmax":
    PANELS = [PANELS[0], PANELS[2]]
FIG = "e1" if a.panels == "all" else "e1_mean"
unit = "Mops/s, %d-B commands" % a.cmd_bytes if systems[0]["cmds"] > 1 else "M fragments/s"
xmax = max(p["frag"] * s["cmds"] / 1e6 for s in systems for p in s["pts"])
fig, axes = fs.figure(a.size or FIG, 1, len(PANELS), squeeze=False)
axes = axes[0]
for ax, (key, ylabel) in zip(axes, PANELS):
    ymax = 0.0
    for s in systems:
        xs = [p["frag"] * s["cmds"] / 1e6 for p in s["pts"]]
        ys = [p[key] for p in s["pts"]]
        fs.line(ax, xs, ys, s["name"], "mean", label=s["name"])
        ymax = max([ymax] + ys)
    #ax.set_xlabel("Throughput (%s)" % unit)
    ax.set_xlabel("Throughput (Mops/s)")
    ax.set_ylabel(ylabel)
    if a.xlog:
        ax.set_xscale("log")
        ax.set_xlim(a.xmin or min(p["frag"] * s["cmds"] / 1e6 for s in systems for p in s["pts"]) * 0.7, xmax * 1.4)
    else:
        ax.set_xlim(0, xmax * 1.06)
    if a.log:
        ax.set_yscale("log")
        # a label every decade: by default matplotlib thins them over six decades,
        # and Synsus's max (35-78 us) had no label near it
        ax.yaxis.set_major_locator(LogLocator(base=10, numticks=12))
        if key == "max_worst" and a.ymax_max:
            ax.set_ylim(top=a.ymax_max)
        elif a.ymax:
            ax.set_ylim(top=a.ymax)
    else:
        ax.set_ylim(0, ymax * 1.15)
    # --to-top: once the limits stand, the last drawn point joined to the top edge
    top = ax.get_ylim()[1]
    for s in systems:
        if s["name"] in a.to_top and s["pts"]:
            x, y = s["pts"][-1]["frag"] * s["cmds"] / 1e6, s["pts"][-1][key]
            st = fs.SYSTEMS[s["name"]]
            ax.plot([x, x], [y, top], color=st["color"], linewidth=fs.STATS["mean"]["linewidth"],
                    linestyle=st.get("linestyle", fs.STATS["mean"]["linestyle"]), clip_on=True)
    ax.set_ylim(top=top)
peak = {s["name"]: max(p["frag"] * s["cmds"] / 1e6 for p in s["all"]) for s in systems}
ax = axes[0]
if a.ymin:
    ax.set_ylim(bottom=a.ymin)
for i, spec in enumerate(a.band):
    f = spec.split("@")
    label, ytop = f[0], float(f[1])
    col = f[2] if len(f) > 2 and f[2] else fs.INK_MUTED
    xf = float(f[3]) if len(f) > 3 else 0.98
    bot = ax.get_ylim()[0]
    ax.axhspan(bot, ytop, color=col, alpha=0.18, linewidth=0, zorder=0.1 + i * 0.01)
    ax.axhline(ytop, color=col, linewidth=0.6, linestyle=(0, (2, 1.5)), alpha=0.8, zorder=0.2)
    dy = float(f[4]) if len(f) > 4 else -1.5   # the label's offset from the band's edge in points, below it if < 0
    ax.annotate(label, (xf, ytop), xycoords=ax.get_yaxis_transform(), xytext=(0, dy),
                textcoords="offset points", ha="right" if xf > 0.5 else "left", va="bottom" if dy > 0 else "top",
                fontsize=a.label_size - 0.5, color=col, zorder=0.3)
for spec in a.ratio:
    pair, _, y = spec.rpartition("@")
    ref, _, other = pair.partition(":")
    y = float(y)
    ax.annotate("", xy=(peak[ref], y), xytext=(peak[other], y),
                arrowprops=dict(arrowstyle="<->", color=fs.INK_MUTED, linewidth=0.8, shrinkA=0, shrinkB=0))
    for x in (peak[other], peak[ref]):     # the two peaks, marked where the arrow ends
        ax.plot([x, x], [y / 1.12, y * 1.12], color=fs.INK_MUTED, linewidth=0.8)
    r = peak[ref] / peak[other]
    # the label left of the arrow's left end, on its line: above or in the middle it ran into the curves
    # and the other arrow (2.7 decades of latency in ~1.3 in leave a label ~1.5x of height)
    ax.annotate(("%.1f× %s" if r < 10 else "%.0f× %s") % (r, other), (peak[other], y), textcoords="offset points",
                xytext=(-4, 0), ha="right", va="center", fontsize=6.5, color=fs.INK_MUTED)
    print("ratio %s / %s = %.1f / %.2f = %.1fx" % (ref, other, peak[ref], peak[other], peak[ref] / peak[other]))
# A number and the point it belongs to are joined by a thin line in the system's colour (2026-10-14, the author:
# a number set beside a curve did not read as that point's). A peak label gives the throughput of the curve's LAST
# DRAWN point - what the reader sees - so Waverunner's reads 53 (90 %), not the 58 its saturated 99 / 110 % points
# delivered (those are not drawn); for Synsus and NOPaxos the two are the same point.
# hairline, half transparent, not touching text or marker: it only has to say which point, not draw the eye
lead = lambda c: dict(arrowstyle="-", color=c, linewidth=0.35, alpha=0.5, shrinkA=2, shrinkB=3.5)
top = ax.get_ylim()[1]
for spec in a.peak_label:
    name, _, off = spec.partition("@")
    f = off.split(",") if off else ["-12", "10", "right"]
    dx, dy, ha = f[:3]
    sep = "\n" if len(f) > 3 and f[3] == "2" else " "     # NAME@DX,DY,HA,2: number and unit on two lines (narrow figures)
    s = next(x for x in systems if x["name"] == name)
    xs = [p["frag"] * s["cmds"] / 1e6 for p in s["pts"]]
    ys = [p[PANELS[0][0]] for p in s["pts"]]
    val, x, y = xs[-1], xs[-1], ys[-1]
    if y > top:                             # past saturation the curve runs off the top: point at where it leaves
        j = next(k for k in range(len(ys)) if ys[k] > top)
        g = (np.log(top) - np.log(ys[j - 1])) / (np.log(ys[j]) - np.log(ys[j - 1]))
        x, y = xs[j - 1] * (xs[j] / xs[j - 1]) ** g, top
    c = fs.SYSTEMS[name]["color"]
    ax.annotate(("%.0f" if val >= 10 else "%.1f") % val + sep + "Mops/s", (x, y), textcoords="offset points",
                xytext=(float(dx), float(dy)), ha=ha, multialignment="center",
                va="center" if float(dy) == 0 else "bottom" if float(dy) > 0 else "top",
                fontsize=a.label_size, color=c, arrowprops=lead(c))
for spec in a.min_label:
    name, _, off = spec.partition("@")
    dx, dy, ha = off.split(",") if off else ("0", "-12", "center")
    s = next(x for x in systems if x["name"] == name)
    xs = [p["frag"] * s["cmds"] / 1e6 for p in s["pts"]]
    ys = [p[PANELS[0][0]] for p in s["pts"]]
    i = min(range(len(ys)), key=ys.__getitem__)
    x, y, text = xs[i], ys[i], "%.1f µs" % ys[i]
    left = ax.get_xlim()[0]
    if x < left:                            # off the axis: where the curve enters it, pointing further left
        j = next(k for k in range(len(xs)) if xs[k] >= left)
        g = (np.log(left) - np.log(xs[j - 1])) / (np.log(xs[j]) - np.log(xs[j - 1]))
        x, y, text = left, ys[j - 1] * (ys[j] / ys[j - 1]) ** g, "← %.1f µs" % ys[i]
    c = fs.SYSTEMS[name]["color"]
    ax.annotate(text, (x, y), textcoords="offset points", xytext=(float(dx), float(dy)), ha=ha,
                va="top" if float(dy) < 0 else "bottom" if float(dy) > 0 else "center",
                fontsize=a.label_size, color=c, arrowprops=lead(c))
if a.inset and not a.xlog:
    ax = axes[0]
    ins = ax.inset_axes([float(v) for v in a.inset_at.split(",")])
    for s in systems:
        if s["name"] in a.inset_skip:
            continue
        pts = [p for p in s["pts"] if p["frag"] * s["cmds"] / 1e6 <= a.inset * 1.05]
        if pts:
            fs.line(ins, [p["frag"] * s["cmds"] / 1e6 for p in pts], [p[PANELS[0][0]] for p in pts], s["name"], "mean")
    ins.set_xlim(0, a.inset)
    ins.set_yscale(ax.get_yscale())
    ins.set_ylim(ax.get_ylim()[0], a.inset_ymax or ax.get_ylim()[1])
    if a.log:
        ins.yaxis.set_major_locator(LogLocator(base=10, numticks=12))
    ins.set_xticks(range(0, int(a.inset) + 1, 5))
    ins.tick_params(labelsize=6)
    ins.set_facecolor("white")
    # the zoomed range marked on the main axis, without connector lines (they cross the curves)
    rect = ax.indicate_inset_zoom(ins, edgecolor=fs.INK_MUTED, alpha=0.6, linewidth=0.6)
    for c in getattr(rect, "connectors", None) or (rect[1] if isinstance(rect, tuple) else []):
        c.set_visible(False)
# one legend for the three panels, above them
handles, labels = axes[0].get_legend_handles_labels()
if a.legend_out:
    fig.legend(handles, labels, loc="upper center", ncol=a.legend_cols or (len(systems) + 1) // 2, bbox_to_anchor=(0.5, 1.0),
               fontsize=6, columnspacing=0.7, handlelength=1.6, handletextpad=0.4)   # narrower: fits whole when centred over the axes
elif len(PANELS) == 1:
    axes[0].legend(handles, labels, loc="upper center")   # the low-throughput systems rise along the left edge
else:
    fig.legend(handles, labels, loc="upper center", ncol=len(systems), bbox_to_anchor=(0.5, 1.0))
if a.label:
    fig.text(0.99, 0.01, a.label, ha="right", va="bottom", fontsize=6, color=fs.INK_MUTED)
# the legend above the axes takes ~0.12 in a row plus a margin, whatever the figure's height: the
# axes start right under it (a fixed fraction left a gap on taller figures)
rows = -(-len(systems) // (a.legend_cols or (len(systems) + 1) // 2))
top = 1 - (0.02 + 0.14 * rows) / fig.get_figheight() if a.legend_out else 0.9   # 0.12 before the print-size text (2026-11-23)
fs.save(fig, out, STEM, rect=(0, 0, 1, top) if len(PANELS) > 1 or a.legend_out else None, center_legend=a.legend_out)
print(open(os.path.join(out, STEM + "_table.tsv")).read())
