"""figstyle.py - one look for every figure in the paper.

Every plot script imports this and nothing else for its appearance:

    import figstyle as fs
    fig, ax = fs.figure("e1")                       # size from SIZES below
    fs.line(ax, xs, ys, "Synsus", "p50", label="Synsus median")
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
import numpy as np
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager

# ---- FIGURE SIZES (inches, width x height): the knob to turn ----------------
COLUMN = 3.33   # one column of a two-column page (USENIX: 3.33 in; ACM: 3.33 in)
MOTIV = (1.70, 1.40)   # 1.30 -> 1.55 -> 1.40 (2026-11-23, the author: taller, then the best of 1.30 / 1.40 / 1.55); a quarter of the 7-in text width, Section 2's row of four (2026-10-30)
PAGE = 7.0      # the full text width
SIZES = {
    "e1": (PAGE, 2.0),          # E1: mean | p99.9 | max latency against throughput, three panels in a row
    "e1_mean": (COLUMN, 1.5),    # E1: mean latency against throughput alone (e1_plot.py --panels mean)
    "e1_cmp": (PAGE, 2.0),       # the baseline comparison (2026-10-14): mean latency against throughput, full width
    "e1_cmp_col": (COLUMN, 2.25),  # 2.05 -> 2.25 (2026-11-23: print-size text, the legend in three rows); # the same at one column width (the legend takes two rows of it); 2.2 -> 2.05 (the author, 2026-11-21: 1.9 too flat with the thinner lines)
    "e1_cmp_lin": (PAGE, 2.2),   # linear throughput axis + the 0-20 Mops/s inset (needs the height for both)
    "e1_cdf": (PAGE, 2.0),       # E1: latency CDF / CCDF, one panel a load or a system (e89_plot.py)
    "e1_cdf_pair": (4.0, 1.8),   # E1: two throughputs' CCDFs side by side, the legend on top (e89_plot.py)
    "e1_slo_bar": (COLUMN, 1.45), # 1.35 -> 1.75 -> 1.45 (2026-11-23, the author: taller, then tried 1.30 / 1.45 / 1.75); throughput under a p99.99 target, one bar a system (tail_figs.py, 2026-10-15); 1.5 -> 1.35 (the author, 2026-11-21)
    "e1_tail_load": (PAGE, 1.9), # p50 / p99 / p99.9 / p99.99 / max against load, five panels (tail_figs.py)
    "e2_sweep": (COLUMN, 1.5),   # E2: mean latency against throughput, one curve a round length
    "e2_latency": (2.0, 1.5), # E2: mean / p99.9 / max latency against the round length
    "e3_series": (COLUMN, 1.5),
    "s0_ptp": (COLUMN, 1.5),       # Motivation: every replica's PTP offset from the grandmaster over time (same size as e2_series)    # E3: 200 requests one after another, parts stacked; the full text width
    "s0_ptp_fpga456_10h": (COLUMN, 1.5), # the 10-h record of 2026-10-21 (fpga4/5/6), drawn as Fig. 5
    "s0_ptp_fpga123_8h": (COLUMN, 1.5),  # the 8-h record of 2026-10-21 (fpga2/3/1), drawn as Fig. 5
    "s0_ptp_noincast": (COLUMN, 1.5),    # 2026-10-30: Fig. 5 from e14_ptp_incast's no-incast run (fpga2/3/1, 10 min)
    "e14_ptp_incast": (COLUMN, 1.75),    # PTP under E14's incast (2026-10-29): CCDF of |offset| | offset against the time from a burst (ptp_incast.py)
    "e3_ccdf": (2.0, 1.5),    # E3: CCDF of the parts
    "e3_phase": (2.0, 1.5),   # E3: round wait against the arrival phase
    "e4_sweep": (COLUMN, 1.5),   # E4: host paths, latency against throughput
    "e4_sweep_half": (2.0, 1.5),  # the same at e3_phase's size, beside it in one row (2026-11-28, the author: e4_plot.py --half)
    "e4_cdf": (2.0, 1.5),     # E4: host paths, CDF of the host time
    "e4_scal": (2.0, 1.5),       # E4 (2026-10-13): scalability, the log's throughput against the load per replica (as e4_cdf)
    "e13_tput": (COLUMN, 3.6),   # E13 (2026-10-24): 5 replicas, 2 h a point, throughput against time, three panels (e13_tput_plot.py)
    "e14h_lost": (COLUMN, 2.3),          # E14 1 h (2026-10-26): time lost per burst against its duration (e14_1h_plot.py)
    "e14h_ccdf": (COLUMN, 1.8),
    "e14h_zoom2": (PAGE, 3.6),          # the same with Synsus alone at another load as a second row
    "mu_breakdown": (COLUMN, 1.6),      # Mu's commit latency in parts, measured + the wait estimated (mu_breakdown_plot.py)
    "fo_cmp": (PAGE, 2.2),              # failure recovery, Synsus vs Mu: timeline | time the log stopped (fo_cmp_plot.py)
    "e14h_window": (COLUMN, 1.225),
    "e14h_burst": (2.0, 1.5),
    "e14h_tput5": (2.0, 1.72),  # Fig. 20 (2026-11-23): e14h_burst's width, its two panels taller, to stand as high as Fig. 19 beside it
    "e14h_lost_small": (2.0, 1.5),  # E14: e14h_lost beside the half-column figures (e14_1h_plot.py --small)     # E14: both systems through one burst, beside another (e14_burst.py; the size of e4_cdf)   # E14: Synsus and Waverunner through one stretch with several bursts (e14_window.py)
    "e14h_zoom": (PAGE, 2.1),           # E14 1 h: both systems around single bursts, a panel each (e14_1h_zoom.py)
    "e14h_tput": (PAGE, 3.0),           # E14 1 h: each system's rate over the hour, a panel each (e14_1h_tput.py)
    "e14h_tput_hour1": (PAGE, 1.5),     # the appendix's hour, both systems in one panel in Mops/s (2026-11-28, the author; e14_1h_tput.py --overlay --size)
    "e14h_tput_hour": (PAGE, 2.2),      # the appendix's whole hour, lower (2026-11-28, the author; e14_1h_tput.py --stacked --size)
    "e14h_tput1": (PAGE, 2.2),          # the same, both systems in one panel (e14_1h_tput.py --overlay)
    "e14h_tput3": (PAGE, 4.2),          # the same, three systems a panel each (--mu)
    "e6_scal_norm": (2.0, 1.5),  # every system's peak against N over its own maximum (scal_cmp_plot.py --norm; the paper's scalability figure since 2026-10-23, beside e3_cdf)
    "e5": (PAGE * 0.8, 2.4),     # E5: throughput through one failure, one panel (it fits in 50 ms)
    "e5_wide": (PAGE, 2.4),      # E5: the same in three panels (the run, the fault, the rejoin)
    "s1_ccdf": (2.0, 1.5),       # S1: CCDF of a probe's latency, one curve a load of the host's own data path
    "s1_violations": (2.0, 1.5), # S1: bound violations per second against the load, a line a bound
    # Section 2's row of four (2026-10-30, the author: one figure* at the top, four panels of one size)
    "m_selfint": MOTIV, "m_breakdown": MOTIV, "m_breakdown_ccdf": MOTIV, "m_hop": MOTIV, "m_hopdev": MOTIV, "m_ptp": MOTIV, "m_ptp_cdf": MOTIV, "m_ptp_spread": MOTIV,
    "m_nic_ccdf": MOTIV, "m_nic_load": MOTIV,   # 2026-11-14: nicmeas, NIC and switch at idle / under load (motiv_nicmeas.py)
    "m_host_ccdf": MOTIV,    # 2026-11-14: nicmeas host runs, Host / PCIe/DMA / NIC / Switch, 2 x 2 CCDF (motiv_host_ccdf.py)
    "m_ptp_incast": MOTIV,   # 2026-11-03: Fig. 4 = the CCDF panel of e14_ptp_incast (ptp_incast.py --ccdf-only)
}
DEFAULT_SIZE = (COLUMN, 1.7)  # a figure's default size if not in SIZES
# ------------------------------------------------------------------------------

# The categorical order (light surface). Baselines take the next free slot in SYSTEMS, in the order they are
# added. 2026-11-19 (the author): Synsus (Synsus) green = slot 3, Waverunner blue = slot 1 (blue reads as a baseline);
# scarHW cyan (its bright green sat next to Synsus's).
# 2026-11-21 (the author): warm to cool by where a system sits in the latency-throughput plane: upper left (slow, low
# throughput) red, lower right (fast, high throughput) blue-green. eRPC dark red, NOPaxos vermilion and Mu gold (as in
# Section 2's figures), scarHW a muted violet (it should not stand out; a muted cyan #7fadb6 was rejected), Waverunner blue, Synsus green; SW-Synsus, the
# protocol's software control, charcoal outside the gradient. Tried and rejected the same day: a deeper set, IBM Carbon,
# Observable 10, grey baselines. Worst-pair OKLab distance over all seven: normal 15.2, deutan 8.5, protan 9.3.
SLOTS = ["#0154b9", "#d03e04", "#017f53", "#c28604", "#8e1b1b", "#7f6c94", "#4a4f55"]
SYNSUS_COLOR = SLOTS[2]
# variants of Synsus alone (E3 host paths, E1 round configurations): the first (the default) in SYNSUS_COLOR, so blue is
# not read as Synsus next to the baseline figures (2026-11-19, the author: e3_cdf, e3_sweep, e1_sweep_half)
def mute(hex_color, k=0.4, toward="#9c9c9c"):
    """The colour mixed k of the way toward a mid grey: less saturated, about as light (2026-11-23, the author: the
    variant figures' colours were too loud next to the systems' figures)."""
    c = [int(hex_color[i:i + 2], 16) for i in (1, 3, 5)]
    g = [int(toward[i:i + 2], 16) for i in (1, 3, 5)]
    return "#%02x%02x%02x" % tuple(round(x + k * (y - x)) for x, y in zip(c, g))


# Variants of one system (round configurations, host paths, latency parts): a palette of their own may be tried with
# SYNSUS_VARIANT_PAL (2026-11-23, the author); "orig" = the systems' slots in variant order (green first).
VARIANT_PALETTES = {
    "orig":    [SLOTS[2], SLOTS[1], SLOTS[0]] + SLOTS[3:],
    "okabe":   ["#009E73", "#D55E00", "#0072B2", "#E69F00", "#CC79A7", "#56B4E9", "#000000"],   # Okabe-Ito
    "tableau": ["#59A14F", "#E15759", "#4E79A7", "#F28E2B", "#B07AA1", "#76B7B2", "#9C755F"],   # Tableau 10
    "tol":     ["#117733", "#CC6677", "#332288", "#DDCC77", "#882255", "#88CCEE", "#999933"],   # Paul Tol muted
    # blue-green only (2026-11-23, the author): hues kept apart by lightness, neighbours alternate dark / light
    "bg1":     ["#1B9E77", "#08306B", "#4292C6", "#74C476", "#00695C", "#9ECAE1", "#005A32"],
    "bg2":     ["#0F7B6C", "#2166AC", "#5AAE61", "#053061", "#67A9CF", "#1B7837", "#92C5DE"],
}
VARIANT_SLOTS = VARIANT_PALETTES[os.environ.get("SYNSUS_VARIANT_PAL", "bg2")]   # blue-green bg2 chosen 2026-11-23 (the author)
SCARHW_COLOR = SLOTS[5]

SYSTEMS = {
    "Synsus":         dict(color=SYNSUS_COLOR, marker="o"),
    # Synsus at two round lengths in one figure (E1): one hue, the shorter round dashed
    "Synsus (8 µs)":  dict(color=SYNSUS_COLOR, marker="o"),
    "Synsus (4 µs)":  dict(color=SYNSUS_COLOR, marker="^", linestyle="--"),
    # the baseline comparison (2026-10-14): Synsus's latency point and its throughput point (rev107p); D = the paper's
    # stage count = pipe_depth + 1 (2026-10-29)
    "Synsus (2 µs, D=3)": dict(color=SYNSUS_COLOR, marker="^", linestyle="--"),
    "Synsus (8 µs, D=2)": dict(color=SYNSUS_COLOR, marker="o"),
    "NOPaxos":     dict(color=SLOTS[1], marker="s"),
    "Waverunner":  dict(color=SLOTS[0], marker="D"),   # FPGA Raft (NSDI'23), bench/baselines/waverunner
    # the same with its control plane in the loop (bench/wvr_raft.c, 2026-10-15): the software keeps the log
    "Waverunner (with control plane)": dict(color=SLOTS[0], marker="d", linestyle="--"),
    "Mu":          dict(color=SLOTS[3], marker="v"),   # RDMA Paxos (OSDI'20), bench/baselines/mu
    "eRPC Raft":   dict(color=SLOTS[4], marker="*"),
    "eRPC":        dict(color=SLOTS[4], marker="*"),   # the same, shorter in a one-column legend   # eRPC's apps/smr (NSDI'19), bench/baselines/erpc (Chora's slot: never drawn with it)
    "Raft/eRPC":   dict(color=SLOTS[4], marker="*"),   # the paper's name for it since 2026-11-21 (the author)
    "Chora":       dict(color=SLOTS[4], marker="P"),
    "scarHW":      dict(color=SCARHW_COLOR, marker="X"),
    "scarHW-P":    dict(color=SCARHW_COLOR, marker="P", linestyle="--"),   # scarHW pipelined (Fig. 2b), 4 units
    "SW-Synsus":      dict(color=SLOTS[6], marker="o"),   # and its host path alone (S1's selfint)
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
VARIANT_STYLES = ["-", "--", "-.", ":", (0, (5, 1, 1, 1, 1, 1))]   # the fifth: dash-dot-dot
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


def line(ax, x, y, system="Synsus", stat="p50", label=None, **kw):
    """One statistic of one system, in that system's hue and that statistic's style."""
    s, t = SYSTEMS[system], STATS[stat]
    return ax.plot(x, y, linestyle=s.get("linestyle", t["linestyle"]), linewidth=t["linewidth"], color=s["color"],
                   marker=t.get("marker", s["marker"]), markersize=MARKER_SIZE,
                   markerfacecolor=s["color"] if t["fill"] else "white", markeredgecolor=s["color"],
                   label=label, **kw)


def variant(i):
    """Colour and line style of the i-th variant of one system (0-based)."""
    return dict(color=VARIANT_SLOTS[i % len(VARIANT_SLOTS)], linestyle=VARIANT_STYLES[i % len(VARIANT_STYLES)])


def variant_line(ax, x, y, i, stat="p50", label=None, slots=None, **kw):
    """One statistic of the i-th variant of one system: the variant's hue and
    marker, the statistic's line style and marker fill (as line() does for systems)."""
    slots = slots or VARIANT_SLOTS
    c, t = slots[i % len(slots)], STATS[stat]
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


OPTIMAL = "#7d7c76"    # the optimal system's line: grey, darker and wider than the grid


def optimal_line(ax, x_max, y_min, y_top, label="Optimal"):
    """The optimal system: the lowest latency at every load up to the highest throughput,
    then nothing more (a vertical line at the throughput bound)."""
    ax.plot([0, x_max, x_max], [y_min, y_min, y_top], color=OPTIMAL, linestyle=(0, (5, 2)), linewidth=1.3,
            label=label, zorder=1)


# The system's name as the figures print it (the author, 2026-11-16: the paper's system is Synsus; the APSys
# version used Synsus). Scripts, results and SYSTEMS keys keep "Synsus"; every text of a figure is renamed as it is saved.
DISPLAY_NAME = os.environ.get("SYNSUS_DISPLAY_NAME", "Synsus")


def _display_name(fig):
    import re
    import matplotlib.text, matplotlib.ticker
    sub = lambda t: re.sub(r"(?<![A-Za-z0-9_])Synsus(?![A-Za-z0-9_])", DISPLAY_NAME, t)
    for t in fig.findobj(matplotlib.text.Text):
        if "Synsus" in t.get_text():
            t.set_text(sub(t.get_text()))
    for ax in fig.axes:                 # tick labels given as a list are re-read from the formatter at draw time
        for axis in (ax.xaxis, ax.yaxis):
            f = axis.get_major_formatter()
            if isinstance(f, matplotlib.ticker.FixedFormatter):
                f.seq = [sub(x) for x in f.seq]
            elif any("Synsus" in t.get_text() for t in axis.get_ticklabels()):     # e.g. category names as bar positions
                axis.set_major_formatter(matplotlib.ticker.FuncFormatter(lambda x, pos, f=f: sub(f(x, pos))))


# 2026-11-23 (the author: "the figures' text is too small"): text is sized for the PRINTED page. A figure drawn
# wider than the paper prints it (the half-column pairs: 2.0 in drawn, 0.49 of a 3.335-in column = 1.634 in printed)
# shrinks with it, so its 7-pt ticks printed at 5.7 pt and its legends at 4-4.5 pt. save() now rescales every text
# so that, printed, axis labels are 8.5 pt, ticks 7.5 pt and nothing is below 7 pt; in a figure printed narrower
# than 2 in (the half-column pairs, Section 2's row of four) 7.5 / 7 / 6.5 pt, since a longer axis label there no
# longer fits beside its 1.2-in axes. PRINTED maps a figure's drawn width to its printed one (the paper's
# \includegraphics widths); SYNSUS_FIG_TEXT=0 keeps the old sizes. A text with gid "dense" (numbers packed on or between
# bars, where the floor would make neighbours overlap) only grows by a quarter, to at least 5.5 pt.
PRINTED = {2.0: 0.49 * 3.335, 1.7: 0.24 * 7.0, 3.33: 3.335, 7.0: 7.0}
TEXT_SIZES = {"small": (6.5, 7.0, 7.5), "large": (7.0, 7.5, 8.5)}    # floor, ticks, axis labels (printed pt)


def _text_for_print(fig):
    import matplotlib.text
    if os.environ.get("SYNSUS_FIG_TEXT", "1") == "0":
        return
    w = round(fig.get_figwidth(), 2)
    shrink = PRINTED.get(w, w) / w
    TEXT_FLOOR, TEXT_TICK, TEXT_LABEL = TEXT_SIZES["small" if PRINTED.get(w, w) < 2 else "large"]
    seen = set()
    for t in fig.findobj(matplotlib.text.Text):
        if id(t) in seen or not t.get_text():
            continue
        seen.add(id(t))
        old = t.get_fontsize()                      # in drawn points
        if t.get_gid() == "dense":                  # labels packed between bars: 25 % larger, not to the floor
            t.set_fontsize(max(5.5, old * shrink * 1.25) / shrink)
            continue
        if old >= 8:
            new = TEXT_LABEL
        elif old >= 7:
            new = TEXT_TICK
        else:
            new = max(TEXT_FLOOR, old * shrink * 1.2)
        t.set_fontsize(new / shrink)
    for ax in fig.axes:                             # tick labels not yet created are made from these
        for axis in (ax.xaxis, ax.yaxis):
            for which in ("major", "minor"):
                ls = axis._major_tick_kw if which == "major" else axis._minor_tick_kw
                sz = ls.get("labelsize", plt.rcParams["xtick.labelsize"])
                if isinstance(sz, (int, float)):
                    ax.tick_params(axis="x" if axis is ax.xaxis else "y", which=which,
                                   labelsize=(TEXT_TICK if sz >= 7 else max(TEXT_FLOOR, sz * shrink * 1.2)) / shrink)


def in_legend(ax, handles, labels, ncol, **kw):
    """A legend inside the axes on a white box that hides the grid and lines behind it (2026-11-28, the author:
    Figs. 13-18 back inside; was top_legend since 2026-11-23). Compact, in top_legend's font."""
    opts = dict(ncol=ncol, fontsize=6, handlelength=1.4, handletextpad=0.4, columnspacing=0.9, labelspacing=0.2,
                borderaxespad=0.3, borderpad=0.25, frameon=True, framealpha=1.0, facecolor="white", edgecolor="none")
    opts.update(kw)
    return ax.legend(handles, labels, **opts)


def top_legend(fig, handles, labels, ncol, spread=True, **kw):
    """A legend above the axes, outside them (2026-11-23, the author: every half-column figure's legend on top).
    save() makes the figure taller by the legend's height, so the axes keep the size they have without it, and
    centres the legend over the axes."""
    opts = dict(loc="upper center", bbox_to_anchor=(0.5, 1.0), ncol=ncol, frameon=False, fontsize=6,
                handlelength=1.4, handletextpad=0.4, columnspacing=0.9, labelspacing=0.2, borderaxespad=0.1,
                borderpad=0.1)
    opts.update(kw)
    lg = fig.legend(handles, labels, **opts)
    lg._synsus_top = True
    lg._synsus_nospread = not spread      # spread=False: kept compact over the axes' middle (Fig. 13, 2026-11-23)
    return lg


def legend_header(text):
    """A legend entry without a line: a column's heading in a top_legend (handle invisible)."""
    from matplotlib.lines import Line2D
    return Line2D([], [], linestyle="none", marker=None, label=text)


def _blank_handle(h):
    """A legend_header's sample: a line with neither a line nor a marker (it has an extent all the same)."""
    return (getattr(h, "get_linestyle", lambda: "-")() in ("None", "none", "")
            and getattr(h, "get_marker", lambda: "o")() in (None, "None", "none", ""))


def row_major(handles, labels, ncol):
    """A legend's entries given row by row: reordered for matplotlib, which fills a legend column by column
    (the first n % ncol columns one entry longer), so the rows read as given (2026-11-23, the author)."""
    n = len(labels)
    rows = -(-n // ncol)
    idx = [r * ncol + c for c in range(ncol) for r in range(rows) if r * ncol + c < n]
    return [handles[i] for i in idx], [labels[i] for i in idx]


def _capitalize_legends(fig):
    """Every legend entry starts with a capital (2026-11-23, the author): "network" -> "Network",
    "+ lazy TX" -> "+ Lazy TX"; names, numbers and headers are left as they are."""
    for lg in fig.legends + [ax.get_legend() for ax in fig.axes if ax.get_legend()]:
        for t in lg.get_texts():
            x = t.get_text()
            k = 2 if x.startswith("+ ") else 0
            if len(x) > k and x[k].islower() and t.get_gid() != "header":
                t.set_text(x[:k] + x[k].upper() + x[k + 1:])


def _legend_inner(fig, lg):
    """(left, right) in figure fractions of what a legend shows: its visible line samples and its texts, headers
    left out (they are centred in their column afterwards), the legend's own padding left out."""
    r = fig.canvas.get_renderer()
    bb = [t.get_window_extent(r) for t in lg.get_texts() if t.get_gid() != "header"]
    bb += [h.get_window_extent(r) for h in lg.legend_handles if h.get_visible() and not _blank_handle(h)]
    bb = [b for b in bb if b.width > 0.5]
    return min(b.x0 for b in bb) / fig.bbox.width, max(b.x1 for b in bb) / fig.bbox.width


def spread_legends(fig, x0, x1):
    """Distributed alignment (2026-11-23, the author): a figure-level legend of several columns spread so that its
    first line sample starts at the axes' left edge x0 and its last text ends at their right edge x1 (figure
    fractions: the frame of the plot, not its tick labels), its columns evenly apart. A legend that does not fit
    keeps its own spacing (and is centred, possibly wider than the axes).
    matplotlib lays a legend out when it is made, so the legend is made again: once at the printed font size (the
    texts were enlarged after it was made, its spacings were not) to measure, once with the wider column spacing."""
    for lg in list(fig.legends):
        ncol = lg._ncols
        nospread = getattr(lg, "_synsus_nospread", False)   # still remade at the printed size, only not widened
        texts = lg.get_texts()
        size = texts[0].get_fontsize()
        keep = [(t.get_fontweight(), t.get_color(), t.get_gid(), t.get_fontsize()) for t in texts]
        top = getattr(lg, "_synsus_top", False)

        k = lg._fontsize / size      # the spacings in font sizes, kept as long as they were before the enlargement

        def make(cs):
            new = fig.legend(lg.legend_handles, [t.get_text() for t in texts], loc="upper center",
                             bbox_to_anchor=(0.5, 1.0), ncol=ncol, fontsize=size, frameon=False,
                             handlelength=lg.handlelength * k, handletextpad=lg.handletextpad * k,
                             labelspacing=lg.labelspacing * k, borderaxespad=lg.borderaxespad * k,
                             borderpad=lg.borderpad * k, columnspacing=cs)
            for t, (w_, c_, g_, z_) in zip(new.get_texts(), keep):
                t.set_fontweight(w_); t.set_color(c_); t.set_gid(g_); t.set_fontsize(z_)
            new._synsus_top = top
            return new

        lg.remove()
        new = make(lg.columnspacing * k)
        new._synsus_nospread = nospread
        if ncol < 2 or nospread:
            continue
        fig.canvas.draw()
        l0, l1 = _legend_inner(fig, new)
        unit = size * fig.dpi / 72 / fig.bbox.width       # a font size in figure fractions
        if l1 - l0 > 0.99:          # wider than the figure: the columns closer, down to 0.3 font sizes apart
            cs = max(0.3, lg.columnspacing * k - (l1 - l0 - 0.99) / (ncol - 1) / unit)
            new.remove()
            make(cs)
            continue
        if l1 - l0 >= x1 - x0:
            continue
        extra = (x1 - x0 - (l1 - l0)) * fig.bbox.width / (ncol - 1) / (size * fig.dpi / 72)   # in font sizes
        new.remove()
        make(lg.columnspacing * k + extra)


LINE_MAIN = 1.0     # printed pt of every main data line (2026-11-23, the author: one line weight in every figure)


def _lines_for_print(fig):
    """Data lines drawn at 0.85 pt or more (the scripts' 0.9 / 1.2 / 1.4 / 1.6) print at LINE_MAIN; thinner ones
    (fine bins, reference lines, whiskers) are thin on purpose and stay as drawn. Legend handles follow their lines."""
    if os.environ.get("SYNSUS_FIG_TEXT", "1") == "0":
        return
    w = round(fig.get_figwidth(), 2)
    shrink = PRINTED.get(w, w) / w
    lines = [ln for ax in fig.axes for ln in ax.get_lines()]
    lines += [ln for lg in fig.legends + [ax.get_legend() for ax in fig.axes if ax.get_legend()] for ln in lg.get_lines()]
    for ln in lines:
        if ln.get_linewidth() >= 0.85 and ln.get_linestyle() not in ("None", "none", ""):
            ln.set_linewidth(LINE_MAIN / shrink)


def _headers_center(fig):
    """A legend_header's text (gid "header") centred over its column: from the column's first line sample to the
    end of its longest label (2026-11-23, the author; was flush left). A legend's text sits in points inside its
    box, so the offset survives the layout."""
    legends = fig.legends + [ax.get_legend() for ax in fig.axes if ax.get_legend()]
    if not any(t.get_gid() == "header" for lg in legends for t in lg.get_texts()):
        return
    fig.canvas.draw()
    r = fig.canvas.get_renderer()
    for lg in legends:
        texts, handles = lg.get_texts(), lg.legend_handles
        heads = [i for i, t in enumerate(texts) if t.get_gid() == "header"]
        for k, i in enumerate(heads):           # a header and the entries after it up to the next header = its column
            j = heads[k + 1] if k + 1 < len(heads) else len(texts)
            col = [texts[m].get_window_extent(r) for m in range(i + 1, j)]
            col += [b for b in (handles[m].get_window_extent(r) for m in range(i + 1, j)) if b.width > 0.5]
            if not col:
                continue
            c = (min(b.x0 for b in col) + max(b.x1 for b in col)) / 2
            h = texts[i].get_window_extent(r)
            dx = (c - (h.x0 + h.x1) / 2) * 72 / fig.dpi
            x, y = texts[i].get_position()
            texts[i].set_position((x + dx, y))


def line_label(ax, xs, ys, text, at_x, color=None, fontsize=6.5, gap=1.5, below=False):
    """A curve's name written on it (2026-11-23, the author: it should read as part of the line): centred at at_x,
    just above the curve and turned to the curve's slope there. The slope is in display space, so the angle is set
    in save(), after the layout is final."""
    order = np.argsort(xs)
    xs, ys = np.asarray(xs)[order], np.asarray(ys)[order]
    log = ax.get_yscale() == "log"
    f = (lambda x: np.exp(np.interp(x, xs, np.log(ys)))) if log else (lambda x: np.interp(x, xs, ys))
    dx = (xs[-1] - xs[0]) * 0.02
    t = ax.annotate(text, (at_x, f(at_x)), xytext=(0, -gap if below else gap), textcoords="offset points", ha="center",
                    va="top" if below else "bottom",
                    color=color or INK_MUTED, fontsize=fontsize, rotation_mode="anchor")
    t._synsus_slope = (ax, (at_x - dx, f(at_x - dx)), (at_x + dx, f(at_x + dx)))
    return t


def _slope_labels(fig):
    fig.canvas.draw()
    for ax in fig.axes:
        for t in ax.texts:
            if hasattr(t, "_synsus_slope"):
                a, p0, p1 = t._synsus_slope
                (x0, y0), (x1, y1) = a.transData.transform([p0, p1])
                t.set_rotation(np.degrees(np.arctan2(y1 - y0, x1 - x0)))


def save(fig, directory, name, rect=None, center_legend=False, box=None):
    """name.pdf (for the paper) and name.png (to look at), tight around the axes;
    rect leaves room for a figure-level legend (tight_layout ignores it). center_legend: a figure-level legend
    centred over the axes, not over the figure (whose left part is the y label), 2026-10-24."""
    _display_name(fig)
    _capitalize_legends(fig)
    _text_for_print(fig)
    _lines_for_print(fig)
    tops = [lg for lg in fig.legends if getattr(lg, "_synsus_top", False)]
    if tops:        # top_legend: the figure grows by the legend's height, the axes below it keep their size
        fig.canvas.draw()
        L = max(lg.get_window_extent().height for lg in tops) / fig.dpi + 0.04
        H = fig.get_figheight()
        fig.set_figheight(H + L)
        r = rect or (0, 0, 1, 1)                     # a script's own left / bottom / right margins stay
        rect = (r[0], r[1] * H / (H + L), r[2], 1 - L / (H + L))
        center_legend = True
    fig.tight_layout(pad=0.3, rect=rect)
    if box:     # (x0, y0, x1, y1) in figure fractions: one axes placed exactly as a neighbour's (2026-11-03)
        fig.axes[0].set_position([box[0], box[1], box[2] - box[0], box[3] - box[1]])
    if center_legend and fig.legends:
        x0 = min(ax.get_position().x0 for ax in fig.axes)
        x1 = max(ax.get_position().x1 for ax in fig.axes)
        spread_legends(fig, x0, x1)
        fig.canvas.draw()
        for lg in fig.legends:          # its contents centred over the axes, but whole inside the figure
            l0, l1 = _legend_inner(fig, lg)
            shift = (x0 + x1) / 2 - (l0 + l1) / 2
            shift = min(max(shift, 0.004 - l0), 0.996 - l1)
            c = lg.get_bbox_to_anchor().transformed(fig.transFigure.inverted())
            lg.set_bbox_to_anchor(((c.x0 + c.x1) / 2 + shift, 1.0), transform=fig.transFigure)
    _headers_center(fig)
    _slope_labels(fig)
    if os.environ.get("SYNSUS_FIG_DEBUG"):
        fig.canvas.draw()
        r = fig.canvas.get_renderer()
        for lg in fig.legends:
            l0, l1 = _legend_inner(fig, lg)
            a0 = min(ax.get_position().x0 for ax in fig.axes); a1 = max(ax.get_position().x1 for ax in fig.axes)
            print("LEGDBG %s legend %.3f..%.3f axes %.3f..%.3f %s" % (name, l0, l1, a0, a1,
                                                                    [t.get_text() for t in lg.get_texts()]))
    for ext in ("pdf", "png"):
        fig.savefig(os.path.join(directory, name + "." + ext))
    plt.close(fig)
