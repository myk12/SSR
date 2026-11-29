#!/usr/bin/env python3
"""ptp_incast.py - PTP under E14's incast (2026-10-29, the author): does the clock stay within nanoseconds while
bursts hit the network?

    ptp_incast.py [--exp e14_ptp_incast] [--data RUN] [--ctl RUN] [--none RUN] [--name e14_ptp_incast] [--settle-ms 50]

The runs (scratchpad ptpburst/run.sh, run_ctl.sh): Synsus on S1 / S3 / S2 at 50 Mops/s (e14_shared_c4m500.cfg) for
600 s, with E14's incast (the random-port trace trace_seed7_1h_3ports.txt, its first 600 s; senders A S4's ConnectX,
B S4's fpga4 p1; shared queues: every frame in queue 0 of its egress port, capped at 2 MB)
  data  into the data ports p1 (tag *_ptp_l50; A at 100 Gb/s minus Synsus's own rate into a node)
  ctl   into the control ports p2, where ptp4l and synsusd's gRPC run (tag *_ptp_ctl_l50; A at 99.9 Gb/s,
        switch on manifest_e14ctl.yaml)
  none  without incast (tag none).
Each node's ptp4l (synsusd's, on p2, 128 Syncs a second) is asked for its offset from the grandmaster (node 0) at 128 Hz
(ptp_sample.py --phc auto: ptp_<node>_<host>.csv = monotonic s, master_offset ns, gmPresent, the card's PHC ns). The
grandmaster reads 0 and is left out. Bursts are placed on the cards' clock with e14_common.Offset (card PHC - the
senders' RDMA PHC, sampled on S3 every 10 s: phc_offsets_13.log); the trace's fourth column is the node whose port
a burst goes to.
Per node and run: every sample in the run's 600 s, the samples within a burst (from its start to its end +
--settle-ms: the servo reacts one Sync later), those of bursts into the node's own port, and outside bursts.
Figure: left the CCDF of |offset| per run (both replicas pooled); right Synsus's time out of the 600 s per node (mean
of the three, the bar spans min..max), from each replica's --series.
Writes <exp>/<name>.{pdf,png} and <name>_table.tsv.
"""
import argparse, glob, os, re
import numpy as np
from runs import exp_dir
import e14_common as c
import figstyle as fs

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e14_ptp_incast")
ap.add_argument("--data")
ap.add_argument("--ctl")
ap.add_argument("--none")
ap.add_argument("--tc")
ap.add_argument("--prio")
ap.add_argument("--name", default="e14_ptp_incast")
ap.add_argument("--legend-out", action="store_true",
                help="with --ccdf-only: the legend in one row above the panel, as Section 2's Fig. 3 has it (2026-11-15)")
ap.add_argument("--settle-ms", type=float, default=50)
ap.add_argument("--ccdf-only", action="store_true", help="only the CCDF, at Section 2's panel size (m_ptp_incast; 2026-11-03, "
                "the author: Fig. 4 of the motivation, the bars dropped)")
a = ap.parse_args()
out = exp_dir(a.exp)
SECS = 600
RUNS = [("no incast", a.none or c.newest(out, "*_none_shared_ptrace_50mops_ptp_l50"), None),
        ("incast into the data ports", a.data or c.newest(out, "*_incast_shared_ptrace_50mops_ptp_l50"), True),
        ("incast into the control ports", a.ctl or c.newest(out, "*_incast_shared_ptrace_50mops_ptp_ctl_l50"), True),
        # 2026-10-30: the same incast into the control ports with the Tofino as a transparent clock (fabric_qos_tc),
        # and with PTP in the strict-priority queue
        ("control ports, transparent clock", a.tc or c.newest(out, "*_incast_shared_ptrace_50mops_ptp_ctl_tc_l50"), True),
        ("control ports, PTP prioritised", a.prio or c.newest(out, "*_incast_priority_ptrace_50mops_ptp_ctl_prio_l50"), True)]
RUNS = [r for r in RUNS if r[1]]


def load(d):
    """{node: (phc_ns, offset_ns)} of the replicas that are not the grandmaster"""
    r = {}
    for f in sorted(glob.glob(os.path.join(d, "ptp_node*_*.csv"))):
        node = int(os.path.basename(f)[8])
        x = np.loadtxt(f, comments="#", ndmin=2)
        if (x[:, 2] == 1).any():
            r[node] = (x[:, 3].astype(np.int64), x[:, 1])
    return r


def stats(o):
    m = np.abs(o)
    return (len(o), o.mean(), o.std(), np.percentile(m, 50), np.percentile(m, 99), np.percentile(m, 99.9), m.max(),
            100 * (m > 50).mean())


rows, pooled, epoch, series, ticks = [], {}, {}, {}, {}
print("%-32s %-4s %-20s %6s %9s %9s | %6s %7s %8s %8s %7s" % ("run", "node", "samples", "n", "mean", "sd", "p50",
                                                                "p99", "p99.9", "max", ">50ns%"))
for lab, d, incast in RUNS:
    P = load(d)
    pooled[lab], epoch[lab] = [], []
    if incast:
        start = c.trace_start(d)
        off = c.Offset(d, os.path.join(d, "phc_offsets_13.log"))
        B, PORT = c.trace_bursts(d, ports=True)
        keep = B[:, 0] < SECS * 1e3
        B, PORT = B[keep], PORT[keep]
        on = start + B[:, 0] * 1e6
        on = on + off(on)
        end = start + B[:, 1] * 1e6
        end = end + off(end)
        s0 = start + off(start)
        print("%s: %s, %d bursts (offset card - RDMA from %d samples)" % (lab, os.path.basename(d), len(B), off.n))
    for node in sorted(P):
        t, o = P[node]
        if incast:
            k = (t >= s0) & (t < s0 + SECS * 1e9)
            t, o = t[k], o[k]
            i = np.searchsorted(on, t, side="right") - 1          # the latest burst that started before the sample
            j = np.maximum(i, 0)
            inb = (i >= 0) & (t <= end[j] + a.settle_ms * 1e6)
            own = inb & (PORT[j] == node)
            epoch[lab].append(np.c_[np.where(i >= 0, (t - on[j]) / 1e6, np.inf), o])
            if node == 1:
                series[lab] = ((t - s0) / 1e9, o)
                ticks[lab] = (on[PORT == 1] - s0) / 1e9
            sets = (("every sample", o), ("within a burst", o[inb]), ("burst into own port", o[own]),
                    ("outside bursts", o[~inb]))
        else:
            o = o[-int(SECS * 128):]
            sets = (("every sample", o),)
        pooled[lab].append(o)
        for sl, x in sets:
            s = stats(x)
            rows.append((lab, node, sl) + s)
            print("%-32s %-4d %-20s %6d %9.1f %9.1f | %6.0f %7.0f %8.0f %8.0f %7.3f" % ((lab, node, sl) + s))
with open(os.path.join(out, a.name + "_table.tsv"), "w") as f:
    f.write("run\tnode\tsamples\tn\tmean_ns\tsd_ns\tp50_abs\tp99_abs\tp999_abs\tmax_abs\tpct_over_50ns\n")
    for r in rows:
        f.write("%s\t%d\t%s\t%d\t%.2f\t%.2f\t%.0f\t%.0f\t%.0f\t%.0f\t%.4f\n" % r)

HOSTS = ("replica-s1", "replica-s3", "replica-s2")


def out_s(d, host):
    """seconds of the run in which HOST committed no record: rounds marked 0xFF in its --series x the round length"""
    m = re.search(r"SERIES file=\S+ first_round=(\d+) rounds=(\d+) stride=(\d+) round_ns=(\d+)", open(os.path.join(d, "%s_50.log" % host)).read())
    rounds, stride, T = int(m.group(2)), int(m.group(3)), int(m.group(4))
    raw = np.memmap(os.path.join(d, host + "_series.bin"), dtype=np.uint8, mode="r", shape=(rounds, stride))
    return int((np.asarray(raw[:, 0]) == 0xFF).sum()) * T / 1e9


SHORT = {"no incast": "none", "incast into the data ports": "data\nports", "incast into the control ports": "ctl\nports",
         "control ports, transparent clock": "ctl +\nTC", "control ports, PTP prioritised": "ctl +\nprio"}
d_of = {lab: d for lab, d, _ in RUNS}
bars = []
# offsets of microseconds (the incast into p2): both axes logarithmic, offsets below 1 ns at 1 ns so that 0 has a place
big = max(np.abs(np.concatenate(v)).max() for v in pooled.values()) > 200
if a.ccdf_only:
    fig, ax = fs.figure("m_ptp_incast")
    bx = None
else:
    fig, (ax, bx) = fs.figure("e14_ptp_incast", 1, 2)
STY = {"no incast": (fs.INK_MUTED, ":"), "incast into the data ports": (fs.SLOTS[0], "-"),
       "incast into the control ports": (fs.SLOTS[1], "-"), "control ports, transparent clock": (fs.SLOTS[2], "-"),
       "control ports, PTP prioritised": (fs.SLOTS[3], "-")}
for lab, _, incast in RUNS:
    if a.ccdf_only and lab == ("incast into the data ports" if a.legend_out else "no incast"):
        continue                    # the motivation's panel (2026-11-03): no incast lies on the data-port curve; with
                                    # --legend-out (2026-11-15) the "Normal" curve is the run without incast itself
    col, ls = STY[lab]
    if a.legend_out and lab == "no incast":
        col, ls = fs.SLOTS[0], "-"  # blue, as Normal in Section 2's Fig. 3
    # 2026-11-23 (the author): offsets below 1 ns drawn at 1 ns on the log axis (was |offset| + 1)
    v = np.sort(np.abs(np.concatenate(pooled[lab])))
    if big:
        v = np.maximum(v, 1)
    ax.plot(v, 1 - np.arange(len(v)) / len(v), drawstyle="steps-post", color=col, ls=ls, lw=1.1, label=lab)
    if bx is None:
        continue
    # right: Synsus's time out of the run per node (the --series of each replica; e14_common.synsus_node)
    outs = []
    for h in HOSTS:
        outs.append(out_s(d_of[lab], h))
    xi = len(bars)
    bars.append(lab)
    bx.bar(xi, np.mean(outs), color=col, width=0.65)
    bx.errorbar(xi, np.mean(outs), yerr=[[np.mean(outs) - min(outs)], [max(outs) - np.mean(outs)]], color=fs.INK, lw=0.6, capsize=1.5)
    print("%-32s Synsus out per node: %s s" % (lab, " / ".join("%.1f" % x for x in outs)))
ax.set_yscale("log")
ax.set_xlabel("|Offset| (ns)")
ax.set_ylabel("CCDF")
# one legend above both panels (the bars share the curves' colours); inside the CCDF it covered the curves
LEG = {"no incast": "no incast", "incast into the data ports": "incast: data ports",
       "incast into the control ports": "incast: control ports", "control ports, transparent clock": "control + transparent clock",
       "control ports, PTP prioritised": "control + PTP priority"}
h, l = ax.get_legend_handles_labels()
if bx is None:
    # the author, 2026-11-03: four plain names (PTP isolated from the bursts on its own port / sharing their queue,
    # with priority, with the switch as a transparent clock), the legend inside, the TC curve's maximum as its bound
    NAME = {"incast into the data ports": "Isolated", "control ports, transparent clock": "+TC",
            "control ports, PTP prioritised": "+Priority", "incast into the control ports": "Burst"}
    if a.legend_out:   # the author, 2026-11-15: the conditions as the text names them
        # 2026-11-23 (the advisor): "Normal" -> "No incast", "+TC" / "+Priority" spelled out as the text names them
        # 2026-11-24 (the author): "No incast" -> "Idle network", "Congested" -> "Congested network"
        NAME = {"no incast": "Idle network", "control ports, transparent clock": "+Transparent clock",
                "control ports, PTP prioritised": "+Strict priority", "incast into the control ports": "Congested network"}
    order = [l.index(k) for k in NAME if k in l]
    # top right, two columns: above the Burst plateau (~2e-2), clear of every curve
    if a.legend_out:
        # the author, 2026-11-15: Congested first, Normal last; 2026-11-16: Normal first, the rest as they were
        order = order[:1] + order[:0:-1]
        # two rows since the print-size text (2026-11-23): one row of four was wider than the figure
        fig.legend([h[i] for i in order], [NAME[l[i]] for i in order], loc="upper center", ncol=2, fontsize=5, labelspacing=0.15,
                   handlelength=0.9, handletextpad=0.3, columnspacing=0.5, borderaxespad=0.1, frameon=False)
    else:
        ax.legend([h[i] for i in order], [NAME[l[i]] for i in order], loc="upper right", ncol=2, fontsize=4.8,
                  handlelength=1.2, handletextpad=0.4, labelspacing=0.2, columnspacing=0.8, borderaxespad=0.3, frameon=False)
    for ln in ax.get_lines():
        ln.set_linewidth(0.9)
    tc = "control ports, transparent clock"
    if tc in pooled:                 # +TC's largest offset, its bound: a quiet grey line, labelled at the foot
        mx = np.abs(np.concatenate(pooled[tc])).max()
        ax.axvline(mx + (1 if big else 0), color="0.6", ls="--", lw=0.5, zorder=0)
        ax.annotate("%.0f ns" % mx, (mx + (1 if big else 0), 0.0), xycoords=("data", "axes fraction"), xytext=(2, 2),
                    textcoords="offset points", fontsize=4.8, color="0.5", ha="left", va="bottom")
    if big:
        ax.set_xscale("log")
    fs.save(fig, out, a.name, rect=(0, 0, 1, 1 - 0.22 / fig.get_figheight()) if a.legend_out else None, center_legend=a.legend_out)   # two legend rows = 0.22 in at any height (2026-11-23)
    print("wrote", os.path.join(out, a.name + ".png"))
    raise SystemExit
fig.legend(h, [LEG[x] for x in l], loc="upper center", ncol=3, fontsize=5.5, bbox_to_anchor=(0.5, 1.0),
           handlelength=2.2, columnspacing=1.0, frameon=False)
if big:
    ax.set_xscale("log")
    bx.set_yscale("log")
bx.set_xticks(range(len(bars)))
bx.set_xticklabels([SHORT[b] for b in bars], fontsize=5.5)
bx.set_ylabel("Synsus out (s / 10 min)")
fs.save(fig, out, a.name, rect=(0, 0, 1, 0.84), center_legend=True)
print("wrote", os.path.join(out, a.name + ".png"))
