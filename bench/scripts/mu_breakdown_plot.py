#!/usr/bin/env python3
"""mu_breakdown_plot.py - Mu's commit latency in parts (2026-10-27, the author): one request at the leader, 10 % load.

    mu_breakdown_plot.py [--exp mu_breakdown] [--name mu_breakdown]

Top bar, measured: the means of main-ol's MU_PROBE parts (bench/baselines/mu/README.md) of the newest *_probe_on run,
in time order (they add up to the total): queue, lock + slot, post, wait for the first follower's completion,
commit + return. Bottom bar, the wait split by perftest between the two GPU servers (perftest_gpu01_gpu02.txt):
a 1 KiB RDMA write until the remote CPU sees it (ib_write_lat, typical) and the rest, the ACK back + the completion
+ the poll; an estimate (another host pair, perftest's own loop), drawn hatched, under the wait it splits.
"""
import argparse, glob, os, re
from runs import exp_dir
import figstyle as fs

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="mu_breakdown")
ap.add_argument("--name", default="mu_breakdown")
a = ap.parse_args()
out = exp_dir(a.exp)
run = sorted(glob.glob(os.path.join(out, "*_probe_on")))[-1]
log = open(glob.glob(os.path.join(run, "inet-p4lab-14_*.log"))[0]).read()
m = {k: float(v) for k, v in re.findall(r"^PROBE part=(\w+) n=\d+ mean_us=([0-9.]+)", log, re.M)}
pt = open(os.path.join(out, "perftest_gpu01_gpu02.txt")).read()
w1k = float(re.search(r"ib_write_lat size 1024 \| min \S+ typical ([0-9.]+)", pt).group(1))

parts = [("Queue", m["queue"] + m["call"], fs.SLOTS[3]), ("Lock + log slot", m["slot"], fs.SLOTS[4]),
         ("Post 2 RDMA writes", m["post"], fs.SLOTS[1]), ("Wait for the first ACK", m["wait"], fs.SLOTS[0]),
         ("Commit + return", m["commit"] + m["return"], fs.SLOTS[2])]
total = m["total"]
fig, ax = fs.figure("mu_breakdown")
x = 0
for lab, v, col in parts:
    ax.barh(1, v, left=x, height=0.55, color=col, edgecolor="white", lw=0.4, label="%s %.2f" % (lab, v))
    if v > 0.3:
        ax.text(x + v / 2, 1, "%.2f" % v, ha="center", va="center", fontsize=6, color="white")
    if lab.startswith("Wait"):
        w0, wv = x, v
    x += v
ax.text(x + 0.08, 1, "%.2f µs" % total, ha="left", va="center", fontsize=6.5)
est = [("1 KiB write reaches the follower (perftest)", w1k), ("ACK back, CQE, poll", wv - w1k)]
xx = w0
for (lab, v), hatch in zip(est, ("////", "....")):
    ax.barh(0, v, left=xx, height=0.55, facecolor="white", edgecolor=fs.SLOTS[0], hatch=hatch, lw=0.6)
    ax.text(xx + v / 2, 0, "%.2f" % v, ha="center", va="center", fontsize=6,
            bbox=dict(facecolor="white", edgecolor="none", pad=0.6))
    ax.text(xx + v / 2, -0.42, lab, ha="center", va="top", fontsize=5.5, color=fs.INK_MUTED)
    xx += v
ax.plot([w0, w0], [0.28, 0.72], color=fs.INK_MUTED, lw=0.5, ls=":")
ax.plot([w0 + wv, w0 + wv], [0.28, 0.72], color=fs.INK_MUTED, lw=0.5, ls=":")
ax.set_yticks([1, 0])
ax.set_yticklabels(["Measured", "Wait, est."], fontsize=6.5)
ax.set_ylim(-0.95, 1.45)
ax.set_xlim(0, total + 0.9)
ax.set_xlabel("Latency (µs), means")
ax.grid(axis="y", visible=False)
fig.legend(*ax.get_legend_handles_labels(), loc="upper center", ncol=3, fontsize=5.5, bbox_to_anchor=(0.5, 1.0),
           handlelength=1.2, columnspacing=0.8)
fs.save(fig, out, a.name, rect=(0, 0, 1, 0.78), center_legend=True)
print("run", run)
for lab, v, _ in parts:
    print("%-26s %.3f us (%4.1f %%)" % (lab, v, 100 * v / total))
print("total %.3f us; wait = write %.2f + rest %.2f" % (total, w1k, wv - w1k))
print("wrote", os.path.join(out, a.name + ".png"))
