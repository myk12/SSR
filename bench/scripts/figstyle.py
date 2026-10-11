"""figstyle.py - one look for every figure in the paper.

Every plot script imports this and nothing else for its appearance:

    import figstyle as fs
    fig, ax = fs.figure("e1")                       # size from SIZES below
    fs.line(ax, xs, ys, "SSR", "p50", label="SSR median")
    fs.vline(ax, cap, "capacity")
    fs.save(fig, run_dir, "e1")                     # e1.pdf + e1.png

The look is that of a two-column USENIX/ACM paper: Times (the body font of
both templates) at 8 pt, a full frame with inward ticks, a recessive dashed
grid under the data, thin lines with markers so every curve survives
grayscale print, and PDFs with TrueType fonts (the submission checkers reject
Type 3, matplotlib's default).

Colour follows the ENTITY and never its rank: a system keeps its hue in every
figure (SYSTEMS), and a statistic of that system is told apart by line style
and marker fill (STATS), not by another hue. Hues are the validated
categorical order of the dataviz palette (blue, orange, aqua, yellow, magenta,
green, violet), assigned in that order, never cycled.
"""
import glob
import os
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager

# ---- FIGURE SIZES (inches, width x height): the knob to turn ----------------
COLUMN = 3.33   # one column of a two-column page (USENIX: 3.33 in; ACM: 3.33 in)
PAGE = 7.0      # the full text width
SIZES = {
    "e1": (PAGE, 2.0),          # E1: mean | p99.9 | max latency against throughput, three panels in a row
    "e1_mean": (COLUMN, 1.5),    # E1: mean latency against throughput alone (e1_plot.py --panels mean)
    "e1_cdf": (PAGE, 2.0),       # E1: latency CDF / CCDF, one panel a load or a system (e1_cdf.py)
    "e1_cdf_one": (2.0, 1.5),    # E1: one throughput's CCDF alone (e1_cdf.py --split)
    "e1_cdf_pair": (4.0, 1.8),   # E1: two throughputs' CCDFs side by side, the legend on top (--pair)
    "e2_sweep": (COLUMN, 1.5),   # E2: mean latency against throughput, one curve a round length
    "e2_latency": (2.0, 1.5), # E2: mean / p99.9 / max latency against the round length
    "e3_series": (COLUMN, 1.5),    # E3: 200 requests one after another, parts stacked; the full text width
    "e3_ccdf": (2.0, 1.5),    # E3: CCDF of the parts
    "e3_phase": (2.0, 1.5),   # E3: round wait against the arrival phase
    "e4_sweep": (COLUMN, 1.5),   # E4: host paths, latency against throughput
    "e4_cdf": (2.0, 1.5),     # E4: host paths, CDF of the host time
    "e5": (PAGE * 0.8, 2.4),     # E5: throughput through one failure, one panel (it fits in 50 ms)
    "e5_wide": (PAGE, 2.4),      # E5: the same in three panels (the run, the fault, the rejoin)
    "e5_paper": (COLUMN, 1.45),  # E5 for the paper: one failure, throughput against time (e5_paper.py)
    "s2b": (COLUMN, 1.6),        # S2b: recovery phases against load, F1 | F4 (s2b.py)
    "s1b": (COLUMN, 1.5),
    "s1b_sweep": (COLUMN, 1.6),  # S1b: SW-SSR at the rounds it keeps against SSR, latency against throughput (s1b_sweep.py)        # S1b: SW-SSR time to first halt | commit p50, against the round length (s1b_plot.py)
    "s1_ccdf": (2.0, 1.5),       # S1: CCDF of a probe's latency, one curve a load of the host's own data path
    "s1_violations": (2.0, 1.5), # S1: bound violations per second against the load, a line a bound
}
DEFAULT_SIZE = (COLUMN, 1.7)  # a figure's default size if not in SIZES
# ------------------------------------------------------------------------------

# The categorical order (light surface). Slot 1 is SSR's; baselines take the
# next free slot in SYSTEMS, in the order they are added.
SLOTS = ["#0154b9", "#d03e04", "#017f53", "#c28604", "#c5064f", "#04C304", "#3623a3"]

SYSTEMS = {
    "SSR":         dict(color=SLOTS[0], marker="o"),
    # SSR at two round lengths in one figure (E1): one hue, the shorter round dashed
    "SSR (8 µs)":  dict(color=SLOTS[0], marker="o"),
    "SSR (4 µs)":  dict(color=SLOTS[0], marker="^", linestyle="--"),
    "NOPaxos":     dict(color=SLOTS[1], marker="s"),
    "Waverunner":  dict(color=SLOTS[2], marker="D"),   # FPGA Raft (NSDI'23), bench/baselines/waverunner
    "Mu":          dict(color=SLOTS[3], marker="v"),   # RDMA Paxos (OSDI'20), bench/baselines/mu
    "Chora":       dict(color=SLOTS[4], marker="P"),
    "scarHW":      dict(color=SLOTS[5], marker="X"),
    "scarHW-P":    dict(color=SLOTS[5], marker="P", linestyle="--"),   # scarHW pipelined (Fig. 2b), 4 units
    "SW-SSR":      dict(color=SLOTS[6], marker="o"),   # and its host path alone (S1's selfint)
}

# How one system's statistics differ: the centre solid with filled markers,
# the tails dashed / dotted with hollow ones.
STATS = {
    "p50":  dict(linestyle="-",  linewidth=1.2, fill=True),
    "mean": dict(linestyle="-",  linewidth=1.2, fill=True),
    "p99":  dict(linestyle="--", linewidth=1.0, fill=False),
    "p999": dict(linestyle=":",  linewidth=1.0, fill=False, marker="s"),
    "max":  dict(linestyle="-.", linewidth=1.0, fill=False, marker="^"),
    "min":  dict(linestyle="-",  linewidth=1.0, fill=False, marker="v"),
}

# Series that are variants of one system (E2's round lengths, E4's host
# paths) rather than systems: slot i with line style i.
VARIANT_STYLES = ["-", "--", "-.", ":"]
VARIANT_MARKERS = ["o", "s", "D", "^", "v", "P", "X"]

INK = "#0b0b0b"        # text, frame
INK_MUTED = "#52514e"  # reference lines and their labels
GRID = "#c3c2b7"
MARKER_SIZE = 3.5

for _ttf in glob.glob("/usr/share/fonts/truetype/msttcorefonts/Times_New_Roman*.ttf"):
    font_manager.fontManager.addfont(_ttf)   # fontconfig has it, matplotlib's cache may not

plt.rcParams.update({
    "font.family": "serif", "font.serif": ["Times New Roman", "Nimbus Roman No9 L", "DejaVu Serif"],
    "mathtext.fontset": "stix",
    "font.size": 8, "axes.labelsize": 8, "legend.fontsize": 7, "xtick.labelsize": 7, "ytick.labelsize": 7,
    "text.color": INK, "axes.labelcolor": INK, "axes.edgecolor": INK, "xtick.color": INK, "ytick.color": INK,
    "axes.linewidth": 0.6,
    "xtick.direction": "in", "ytick.direction": "in", "xtick.top": True, "ytick.right": True,
    "xtick.major.width": 0.6, "ytick.major.width": 0.6, "xtick.major.size": 3, "ytick.major.size": 3,
    "axes.grid": True, "grid.linestyle": "--", "grid.linewidth": 0.4, "grid.color": GRID,
    "axes.axisbelow": True,
    "legend.frameon": False, "legend.handlelength": 2.2,
    "pdf.fonttype": 42, "ps.fonttype": 42,
    "savefig.dpi": 300,
})


def figure(name, nrows=1, ncols=1, **kw):
    """A figure of SIZES[name]; extra keywords go to plt.subplots."""
    return plt.subplots(nrows, ncols, figsize=SIZES.get(name, DEFAULT_SIZE), **kw)


def line(ax, x, y, system="SSR", stat="p50", label=None, **kw):
    """One statistic of one system, in that system's hue and that statistic's style."""
    s, t = SYSTEMS[system], STATS[stat]
    return ax.plot(x, y, linestyle=s.get("linestyle", t["linestyle"]), linewidth=t["linewidth"], color=s["color"],
                   marker=t.get("marker", s["marker"]), markersize=MARKER_SIZE,
                   markerfacecolor=s["color"] if t["fill"] else "white", markeredgecolor=s["color"],
                   label=label, **kw)


def variant(i):
    """Colour and line style of the i-th variant of one system (0-based)."""
    return dict(color=SLOTS[i % len(SLOTS)], linestyle=VARIANT_STYLES[i % len(VARIANT_STYLES)])


def variant_line(ax, x, y, i, stat="p50", label=None, **kw):
    """One statistic of the i-th variant of one system: the variant's hue and
    marker, the statistic's line style and marker fill (as line() does for systems)."""
    c, t = SLOTS[i % len(SLOTS)], STATS[stat]
    return ax.plot(x, y, linestyle=t["linestyle"], linewidth=t["linewidth"], color=c,
                   marker=VARIANT_MARKERS[i % len(VARIANT_MARKERS)], markersize=MARKER_SIZE,
                   markerfacecolor=c if t["fill"] else "white", markeredgecolor=c, label=label, **kw)


def stat_legend_handles(stats=("p50", "p99"), names=("median", "p99")):
    """Ink-coloured legend entries that explain the line styles once, for figures
    whose colours stand for variants."""
    from matplotlib.lines import Line2D
    return [Line2D([], [], color=INK, linestyle=STATS[s]["linestyle"], linewidth=STATS[s]["linewidth"],
                   marker="o", markersize=MARKER_SIZE, markerfacecolor=INK if STATS[s]["fill"] else "white",
                   markeredgecolor=INK, label=n) for s, n in zip(stats, names)]


def cdf(ax, values, label=None, i=0, **kw):
    """An empirical CDF as a step line, styled as variant i."""
    import numpy as np
    v = np.sort(np.asarray(values))
    return ax.plot(v, np.arange(1, len(v) + 1) / len(v), drawstyle="steps-post", linewidth=1.2,
                   label=label, **{**variant(i), **kw})


def on_color(hex_color):
    """Ink for a label drawn ON a filled mark: white on dark fills, INK on light ones (yellow)."""
    r, g, b = (int(hex_color[i:i + 2], 16) / 255 for i in (1, 3, 5))
    return "white" if 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.55 else INK


def vline(ax, x, text=None, where=0.04):
    """A reference line (capacity, a configured bound) with its label along it."""
    ax.axvline(x, color=INK_MUTED, linestyle=":", linewidth=0.8)
    if text:
        ax.annotate(text, xy=(x, where), xycoords=("data", "axes fraction"), xytext=(-3, 0),
                    textcoords="offset points", ha="right", va="bottom", rotation=90,
                    fontsize=7, color=INK_MUTED)


def save(fig, directory, name, rect=None):
    """name.pdf (for the paper) and name.png (to look at), tight around the axes;
    rect leaves room for a figure-level legend (tight_layout ignores it)."""
    fig.tight_layout(pad=0.3, rect=rect)
    for ext in ("pdf", "png"):
        fig.savefig(os.path.join(directory, name + "." + ext))
    plt.close(fig)
