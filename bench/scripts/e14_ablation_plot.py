#!/usr/bin/env python3
"""e14_ablation_plot.py - E14's rejoin-backoff ablation (2026-10-26, the author): Synsus's victim outage per burst against
the burst's duration for each join_margin_max_us, from e14_1h.py's e14h_bursts_<SUFFIX>.tsv (one per configuration,
`e14_1h.py --synsus-tag <cfg>_incast_shared_ptrace_50mops_rand_nogpu --suffix _<name>`).

    e14_ablation_plot.py [--exp e14_incast_1h] NAME=LABEL ...      (default: x8=8 ms x1=1 ms x0=none)

e14h_ablation: the median outage (line) and its 10-90 % band in 0.5-ms classes of burst duration; dotted, the burst.
Prints, per configuration and duration class, the outage's p50 / p90 and how far it reaches past the burst's end.
"""
import argparse, os
import numpy as np
import pandas as pd
from runs import exp_dir
import figstyle as fs

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e14_incast_1h")
ap.add_argument("--min-n", type=int, default=30)
ap.add_argument("--label-fmt", default="Backoff cap %s", help="each line's label, %%s the configuration's")
ap.add_argument("--name", default="e14h_ablation")
ap.add_argument("configs", nargs="*", default=["x8=8 ms", "x1=1 ms", "x0=none"])
a = ap.parse_args()
out = exp_dir(a.exp)
edges = np.arange(0, 21, 0.5)
mid = (edges[:-1] + edges[1:]) / 2
BUCKETS = ((0, 1), (1, 2), (2, 5), (5, 10), (10, 99))

fig, ax = fs.figure("e14h_lost")
ax.plot([0, 20], [0, 20], color=fs.INK_MUTED, lw=0.8, linestyle=":", label="The burst")
for i, cfg in enumerate(a.configs):
    name, label = cfg.split("=", 1)
    R = pd.read_csv(os.path.join(out, "e14h_bursts_%s.tsv" % name), sep="\t")
    y, d = R["synsus_out"].to_numpy(), R["dur"].to_numpy()
    cls = np.digitize(d, edges) - 1
    xs, p10, p50, p90 = [], [], [], []
    for k in range(len(mid)):
        s = cls == k
        if s.sum() >= a.min_n:
            xs.append(mid[k]); p10.append(np.percentile(y[s], 10)); p50.append(np.percentile(y[s], 50)); p90.append(np.percentile(y[s], 90))
    st = fs.variant(i)
    ax.fill_between(xs, p10, p90, color=st["color"], alpha=0.15, lw=0)
    ax.plot(xs, p50, color=st["color"], linestyle=st["linestyle"], lw=1.2, label=a.label_fmt % label)
    print("%-8s %d bursts; victim out %.1f s in all (bursts %.1f s), system stall %.2f s" % (
        label, len(R), y.sum() / 1e3, d.sum() / 1e3, R["synsus_sys_stall"].sum() / 1e3))
    for b0, b1 in BUCKETS:
        s = (d > b0) & (d <= b1)
        print("   (%2d, %2d] ms n %5d: out p50 %6.2f p90 %6.2f, past the end p50 %+5.2f p90 %+5.2f ms" % (
            b0, min(b1, 99), s.sum(), np.percentile(y[s], 50), np.percentile(y[s], 90),
            np.percentile(R["synsus_out_past"][s], 50), np.percentile(R["synsus_out_past"][s], 90)))
ax.set_xlim(0, 20)
ax.set_ylim(0, None)
ax.set_xlabel("Burst duration (ms)")
ax.set_ylabel("Victim's outage (ms)")
fig.legend(*ax.get_legend_handles_labels(), loc="upper center", ncol=2, fontsize=6, bbox_to_anchor=(0.5, 1.0),
           handlelength=2.2, columnspacing=1.0)
fs.save(fig, out, a.name, rect=(0, 0, 1, 0.82), center_legend=True)
print("wrote", os.path.join(out, a.name + ".png"))
