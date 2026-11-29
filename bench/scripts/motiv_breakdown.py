#!/usr/bin/env python3
"""motiv_breakdown.py - Section 2's latency breakdown in one quarter-width panel: where along the path a packet's
latency is predictable.

  motiv_breakdown.py LABEL=SOURCE [LABEL=SOURCE ...] [--name m_breakdown] [--exp motivation] [--nicprobe CSV] [--ccdf]

A SOURCE that is a directory is a Synsus run of collect.sh (selfint_synsus.sh: Synsus's own stamps under the host's bulk
traffic, see SYNSUS_PARTS); a file is one vartest MEAS run (testbed-fabric experiments/vartest results/meas/*.csv: per probe the kernel, PCIe/DMA,
NIC and switch parts in ns, transmit and receive summed as in plot_apsys_latency_ccdf.py). One row a part, one range a
run: a thick bar from p1 to p99.99, a dot at the median, a tick at the maximum, on a log axis (the parts span 300 ns to
ms, so the 2x2 CCDF of the APSys paper needed four axes; at a quarter of the text width four axes are unreadable).
Samples <= 0 (the PCIe/DMA part is a difference of host and NIC clocks and goes negative when they disagree) are left
out and counted in the table. --nicprobe CSV (2026-10-30, the author's call): the NIC and Switch rows come from nicprobe
instead (bench/baselines/nicprobe, an if-tap run: the FPGA's own probe, 1 KiB, one card p1 -> switch -> p2): NIC = the
sending NIC's interface tx up to its CMAC tx stamp + the receiving NIC's CMAC rx stamp up to its interface; Switch =
CMAC tx stamp to CMAC rx stamp (serialisation, RS-FEC, cables, switch). The probe never touches the host, so those
two rows are one grey bar, not one a run. --ccdf (2026-10-30): the APSys paper's 2 x 2 CCDF instead, one panel a part
(host and PCIe/DMA on a log axis in us, NIC and switch on a linear axis in ns), the same runs and colours. Writes $SYNSUS_RESULTS/<exp>/<name>.{pdf,png} and <name>_table.tsv.
"""
import argparse, glob, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import pandas as pd
import figstyle as fs
from runs import RESULTS

ap = argparse.ArgumentParser()
ap.add_argument("runs", nargs="+", help="LABEL=CSV, drawn in this order")
ap.add_argument("--name", default="m_breakdown")
ap.add_argument("--exp", default="motivation")
ap.add_argument("--nicprobe", help="nicprobe CSV (if injection) for the NIC and Switch rows")
ap.add_argument("--ccdf", action="store_true", help="a 2 x 2 CCDF, one panel a part, instead of the ranges")
a = ap.parse_args()
out = os.path.join(RESULTS, a.exp)
os.makedirs(out, exist_ok=True)

PARTS = {"Kernel": ("tx_kernel_ns", "rx_kernel_ns"), "PCIe/DMA": ("tx_pcie_ns", "rx_pcie_ns"),
         "NIC": ("tx_nic_ns", "rx_nic_ns"), "Switch": ("switch_ns",)}
# Synsus's own stamps (collect.sh CSV, every peer row; all on the PHC but t0 / t6, the bench's raw clock mapped onto it).
# Every part is real hardware (vartest's NIC stamps came from the FPGA simulation): host software = the sender's
# application up to the NIC seeing the doorbell + the receiver's record written back and polled; PCIe/DMA = the
# NIC's read of the request; NIC = the receiver's MAC to its rx engine; switch = the sender's tx engine to the
# receiver's MAC (sender NIC tx ~0.17 us + links + switch). The round's own waits (window, deadline) are no part.
SYNSUS_PARTS = {"Host": lambda d: (d.t_db - d.t0_app) + (d.t6_seen - d.t5_decide),
             "PCIe/DMA": lambda d: d.t2_nic - d.t_issue,
             "NIC": lambda d: d.t4_rx - d.t_mac_rx,
             "Switch": lambda d: d.t_mac_rx - d.t3_wire}
runs = []
for r in a.runs:
    label, path = r.split("=", 1)
    if os.path.isdir(path):
        cols = ["t0_app", "t2_nic", "t3_wire", "t4_rx", "t5_decide", "t6_seen", "t_db", "t_issue", "t_mac_rx"]
        # Int64, not the default: own rows leave the NIC columns empty, pandas then reads them as float64, whose
        # 53-bit mantissa holds a PHC time (~1.8e18 ns) only to 256 ns (this read every stamp as a multiple of 256
        # until 2026-10-30; the bench's CSV has full ns)
        d = pd.concat([pd.read_csv(f, usecols=cols, dtype="Int64") for f in sorted(glob.glob(os.path.join(path, "*.csv")))])
        d = d.dropna().astype("int64")             # own rows carry no NIC stamps
        PARTS = SYNSUS_PARTS
        runs.append((label, {p: fn(d).to_numpy(dtype=np.int64) for p, fn in SYNSUS_PARTS.items()}))
        continue
    d = pd.read_csv(path, usecols=["received"] + [c for cs in PARTS.values() for c in cs])
    d = d[d["received"] == True]
    runs.append((label, {p: d[list(cs)].sum(axis=1).to_numpy() for p, cs in PARTS.items()}))

probe = {}
if a.nicprobe:
    d = pd.read_csv(a.nicprobe, comment="#", dtype="int64")
    d = d[(d.mac_tx_ok == 1) & (d.bad == 0)]
    s = lambda x, y: (d[y].to_numpy(np.int64) - d[x].to_numpy(np.int64)) & 0xFFFFFFFF   # 32-bit ns stamps
    probe = {"NIC": s("t_gen", "t_mac_tx") + s("t_mac_rx", "t_if_rx"), "Switch": s("t_mac_tx", "t_mac_rx")}

def ccdf_xy(v, k=4000):
    # the empirical CCDF P(X > x) on a log-spaced subset of ranks, so 1.4 M samples draw as ~k points and the tail
    # (the last few samples) is kept exactly
    v = np.sort(v)
    n = len(v)
    idx = np.unique(np.concatenate([np.minimum(np.geomspace(1, n, k).astype(np.int64), n) - 1,
                                    np.arange(max(0, n - 200), n)]))
    return v[idx], 1.0 - idx / n


if a.ccdf:
    fig, axs = fs.figure(a.name, 2, 2)
    rows = []
    LOGX = {"Host", "PCIe/DMA"}
    for k, p in enumerate(PARTS):
        ax = axs.flat[k]
        series = [("FPGA probe", fs.INK_MUTED, probe[p])] if p in probe else \
                 [(label, fs.SLOTS[i], parts[p][parts[p] > 0]) for i, (label, parts) in enumerate(runs)]
        for label, col, v in series:
            x, y = ccdf_xy(v)
            x = x / 1e3 if p in LOGX else x
            ax.plot(x, np.maximum(y, 0.5 / len(v)), color=col, lw=0.9, drawstyle="steps-post", label=label)
            rows.append((label, p, len(v), 0, v.min(), *np.percentile(v, [1, 50, 99, 99.99]), v.max()))
        ax.set_yscale("log")
        ax.set_ylim(3e-7, 1.5)
        ax.set_yticks([1e0, 1e-2, 1e-4, 1e-6])
        if p in LOGX:
            ax.set_xscale("log")
        ax.set_title(p + (" (\u00b5s)" if p in LOGX else " (ns)"), fontsize=6, pad=1.5)   # the unit here, no x label
        ax.tick_params(labelsize=5, pad=1.5, length=2)
        ax.grid(True, which="major", linewidth=0.3)
        if k % 2:
            ax.set_yticklabels([])
        else:
            ax.set_ylabel("CCDF", fontsize=6, labelpad=1)
        ax.tick_params(which="minor", length=1)
    h, l = [], []
    for ax in axs.flat:
        for hh, ll in zip(*ax.get_legend_handles_labels()):
            if ll not in l:
                h.append(hh); l.append(ll)
    fig.legend(h, l, loc="upper center", ncol=3, fontsize=5, handlelength=1.2, columnspacing=0.6,
               borderaxespad=0.1, frameon=False)
    fig.tight_layout(pad=0.2, h_pad=0.2, w_pad=0.3, rect=(0, 0, 1, 0.92))
    for ext in ("pdf", "png"):
        fig.savefig(os.path.join(out, a.name + "." + ext))
else:
    fig, ax = fs.figure(a.name)
    rows = []
    n = len(runs)
    for i, (label, parts) in enumerate(runs):
        col = fs.SLOTS[i]
        for j, p in enumerate(PARTS):
            if p in probe:
                continue
            v = parts[p]
            neg = int((v <= 0).sum())
            v = v[v > 0]
            p1, p50, p9999 = np.percentile(v, [1, 50, 99.99])
            y = j + (i - (n - 1) / 2) * 0.28
            ax.plot([p1, p9999], [y, y], color=col, lw=3.0, solid_capstyle="butt", label=label if j == 0 else None)
            ax.plot([p50], [y], "o", color="white", ms=2.2, mec=col, mew=0.7)
            ax.plot([v.max()], [y], "|", color=col, ms=4, mew=0.9)
            rows.append((label, p, len(v), neg, v.min(), p1, p50, np.percentile(v, 99), p9999, v.max()))
    for j, p in enumerate(PARTS):
        if p not in probe:
            continue
        v = probe[p]
        p1, p50, p9999 = np.percentile(v, [1, 50, 99.99])
        ax.plot([p1, p9999], [j, j], color=fs.INK_MUTED, lw=3.0, solid_capstyle="butt", label="FPGA probe" if p == "NIC" else None)
        ax.plot([p50], [j], "o", color="white", ms=2.2, mec=fs.INK_MUTED, mew=0.7)
        ax.plot([v.max()], [j], "|", color=fs.INK_MUTED, ms=4, mew=0.9)
        rows.append(("nicprobe", p, len(v), 0, v.min(), p1, p50, np.percentile(v, 99), p9999, v.max()))
    ax.set_xscale("log")
    ax.set_yticks(range(len(PARTS)))
    ax.set_yticklabels(list(PARTS), fontsize=6)
    ax.set_ylim(len(PARTS) - 0.4, -0.6)
    ax.set_xlim(1e2, 2e7)
    ax.set_xlabel("Latency (ns)")
    ax.legend(loc="lower center", fontsize=5, frameon=False, handlelength=1.0, borderaxespad=0.1)   # the empty middle of the NIC and switch rows
    fs.save(fig, out, a.name)
with open(os.path.join(out, a.name + "_table.tsv"), "w") as f:
    f.write("run\tpart\tn\tdropped_le0\tmin_ns\tp1_ns\tp50_ns\tp99_ns\tp9999_ns\tmax_ns\n")
    for r in rows:
        f.write("%s\t%s\t%d\t%d" % r[:4] + "".join("\t%.0f" % x for x in r[4:]) + "\n")
        print("%-14s %-9s n %7d le0 %5d  min %9.0f p1 %9.0f p50 %9.0f p99 %9.0f p99.99 %9.0f max %9.0f" % r)
print("wrote", os.path.join(out, a.name + ".png"))
