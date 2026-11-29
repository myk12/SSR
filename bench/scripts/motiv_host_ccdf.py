#!/usr/bin/env python3
"""motiv_host_ccdf.py - Section 2's latency breakdown from nicmeas's host runs: a 2 x 2 CCDF, one panel a part
(Host, PCIe/DMA, NIC, Switch), one colour a condition (m_breakdown_ccdf's layout, 2026-11-14).

  motiv_host_ccdf.py LABEL=RUN_DIR [LABEL=RUN_DIR ...] [--name m_host_ccdf] [--exp motivation]

Each RUN_DIR is a nicmeas host run (nicmeas/run_host.sh) analysed by nicmeas/host/nm_host_parts.py (its parts.npz, or --npz).
Every part of every run is one frame's path through one host and one card: the application sends a UDP frame
through the kernel out of fpga4 p1, the switch takes it to fpga4 p2, the kernel hands it to the application
(nicmeas/DESIGN.md section 11). Host, PCIe/DMA and Switch on a log axis in us (they span decades), NIC linear in ns.
Writes $SYNSUS_RESULTS/<exp>/<name>.{pdf,png} and <name>_table.tsv.
"""
import argparse, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import figstyle as fs
from runs import RESULTS

ap = argparse.ArgumentParser()
ap.add_argument("runs", nargs="+", help="LABEL=RUN_DIR, drawn in this order")
ap.add_argument("--name", default="m_host_ccdf")
ap.add_argument("--exp", default="motivation")
ap.add_argument("--on-top", type=int, help="index of the run drawn above the others (legend order unchanged)")
ap.add_argument("--colors", type=int, nargs="+", help="figstyle.SLOTS index of each run (default 0, 1, 2, ...)")
ap.add_argument("--xlabels", action="store_true",
                help="each part's name as its x label below the panel, as Section 2's other figures have it, instead of a "
                     "title above it (the author, 2026-11-15)")
ap.add_argument("--npz", default="parts.npz", help="parts_qdma.npz: the NIC's queueing counted in PCIe/DMA (nm_host_parts.py --idle)")
ap.add_argument("--lost-part", default="Host",
                help="the panel in which a lost frame counts as infinitely late (s1_selfint_plot.py's \"lost\" column: the "
                     "curve runs flat at the lost fraction to a column right of the axis and drops there); '' = losses not shown")
ap.add_argument("--sample", nargs="*", default=[], metavar="PART=N",
                help="draw PART from N frames picked at random (seed 1), e.g. NIC=10000: with all ~28 M frames the "
                     "normal and busy-host NIC curves coincide to the ns and read as one (the author, 2026-11-16)")
a = ap.parse_args()
SAMPLE = {k: int(n) for k, n in (x.split("=") for x in a.sample)}
out = os.path.join(RESULTS, a.exp)
os.makedirs(out, exist_ok=True)

PARTS = ["Host", "PCIe/DMA", "NIC", "Switch"]
LOGX = {"Host", "PCIe/DMA", "Switch"}
runs = []
for r in a.runs:
    label, path = r.split("=", 1)
    z = np.load(os.path.join(path, a.npz))
    # lost / sent of the measured flow, from nmhost's SUMMARY line
    kv = dict(w.split("=", 1) for ln in open(os.path.join(path, "host.log")) if ln.startswith("SUMMARY") for w in ln.split()[1:])
    runs.append((label, {p: z[p] for p in PARTS}, int(kv["lost"]) / int(kv["sent"])))


def ccdf_xy(v, k=4000):
    # P(X > x) at ranks spaced evenly in the head and logarithmically in the tail probability 1 - idx/n (the CCDF's
    # log axis), the last samples kept exactly; ranks log-spaced from the head left the tail a few hundred points
    # wide and drew it as steps
    v = np.sort(v)
    n = len(v)
    idx = np.unique(np.concatenate([np.linspace(0, n - 1, k).astype(np.int64),
                                    n - np.unique(np.geomspace(1, n, k).astype(np.int64)),
                                    np.arange(max(0, n - 200), n)]))
    return v[idx], 1.0 - idx / n


fig, axs = fs.figure(a.name, 2, 2)
rows = []
for k, p in enumerate(PARTS):
    ax = axs.flat[k]
    lossy = p == a.lost_part and any(r[2] > 0 for r in runs)
    if lossy:       # the "lost" column, past a shaded break right of every delivered frame
        x_cap = 10 ** np.ceil(np.log10(max(r[1][p].max() for r in runs) / 1e3))
        x_lost = x_cap * 3.0
    for i, (label, parts, fl) in enumerate(runs):
        v = parts[p]
        if p in SAMPLE:
            v = np.random.default_rng(1).choice(v, SAMPLE[p], replace=False)
        x, y = ccdf_xy(v)
        x = x / 1e3 if p in LOGX else x
        y = np.maximum(y, 0.5 / len(v))
        col = fs.SLOTS[a.colors[i] if a.colors else i]
        z = 3 if a.on_top == i else 2
        if lossy and fl > 0:    # lost frames never arrive: P(> x) = lost + (1 - lost) x the delivered frames' CCDF
            x, y = np.append(x[:-1], x_lost), np.append(fl + (1 - fl) * y[:-1], fl)
            ax.plot([x_lost, x_lost], [fl, 1e-9], color=col, lw=0.9, zorder=z)
        ax.plot(x, y, color=col, lw=0.9, drawstyle="steps-post", label=label, zorder=z)
        rows.append((label, p, len(v), v.mean(), *np.percentile(v, [1, 50, 99, 99.9, 99.99]), v.min(), v.max()))
    ax.set_yscale("log")
    ax.set_ylim(3e-7, 1.5)
    ax.set_yticks([1e0, 1e-3, 1e-6])      # every second decade until the print-size text (2026-11-23): every third
    if p in LOGX:
        ax.set_xscale("log")
    if lossy:
        lo = ax.get_xlim()[0]
        ax.set_xlim(lo, x_lost * 1.5)
        ax.axvspan(x_cap * 1.25, x_lost / 1.25, color=fs.GRID, alpha=0.35, linewidth=0, zorder=0)
        dec = [d for d in 10.0 ** np.arange(0, 9) if lo <= d <= x_cap]
        ax.set_xticks(dec + [x_lost])
        # 2026-11-23 (print-size text): only the odd decades labelled, four labels and "lost" ran into each other
        ax.set_xticklabels(["$10^{%d}$" % np.log10(d) if np.log10(d) % 2 == 1 else "" for d in dec[:-1]] + ["", "lost"])
        ax.minorticks_off()
    title = p + (" (µs)" if p in LOGX else " (ns)")
    if a.xlabels:   # the part's name as the x label, below its panel like Section 2's other figures' labels
        ax.set_xlabel(title, fontsize=5.5, labelpad=0.5)
    else:
        ax.set_title(title, fontsize=6, pad=1.5)   # the unit here, no x label
    ax.tick_params(labelsize=5, pad=1.5, length=2)
    ax.grid(True, which="major", linewidth=0.3)
    if k % 2:
        ax.set_yticklabels([])
    else:
        ax.set_ylabel("CCDF", fontsize=6, labelpad=1)
    ax.tick_params(which="minor", length=1)
h, l = axs.flat[0].get_legend_handles_labels()
# two rows since 2026-11-23, as Fig. 2 and Fig. 4 beside it (one row of three no longer fit with "Unloaded")
fig.legend(h, l, loc="upper center", ncol=2, fontsize=5, handlelength=0.9, handletextpad=0.3,
           columnspacing=0.5, labelspacing=0.15, borderaxespad=0.1, frameon=False)
fs._text_for_print(fig)      # 2026-11-23: text at its printed size (figstyle; this script saves on its own)
# 2026-11-23 (the author): the top panels' frames at the height of Fig. 2's and Fig. 4's (their legends take two
# rows, rect 0.83)
fig.tight_layout(pad=0.2, h_pad=0.2, w_pad=0.3, rect=(0, 0, 1, 1 - 0.22 / fig.get_figheight()))   # two legend rows = 0.22 in
# the legend centred over the panels' frames, not over the figure, whose left part is the y labels (the author,
# 2026-11-16: as the frames below it)
x0 = min(ax.get_position().x0 for ax in axs.flat); x1 = max(ax.get_position().x1 for ax in axs.flat)
for row in axs:               # each row's x labels on one line (log ticks are taller than linear ones; the author)
    fig.align_xlabels(list(row))
fs.spread_legends(fig, x0, x1)    # distributed alignment over the panels (2026-11-23, the author)
fig.canvas.draw()
half = fig.legends[0].get_window_extent().width / fig.bbox.width / 2        # whole inside the figure
fig.legends[0].set_bbox_to_anchor((min((x0 + x1) / 2, 1 - half - 0.005), 1.0), transform=fig.transFigure)
for ext in ("pdf", "png"):
    fig.savefig(os.path.join(out, a.name + "." + ext))
with open(os.path.join(out, a.name + "_table.tsv"), "w") as f:
    f.write("run\tpart\tn\tmean_ns\tp1\tp50\tp99\tp999\tp9999\tmin\tmax\n")
    for r in rows:
        f.write("%s\t%s\t%d\t%.0f" % r[:4] + "".join("\t%.0f" % x for x in r[4:]) + "\n")
print(open(os.path.join(out, a.name + "_table.tsv")).read())
print("wrote", os.path.join(out, a.name + ".png"))
