#!/usr/bin/env python3
"""motiv_nicmeas.py - Section 2's NIC and switch latency from nicmeas (nicmeas/DESIGN.md), two quarter-width panels.

  motiv_nicmeas.py [--runs DIR] [--exp motivation] [--ccdf-tags idle load33 congested]

--runs is $SYNSUS_RESULTS/nicmeas (one directory a run, <stamp>_<tag>, written by nicmeas/run.sh: meta.txt, meas.csv,
meas.log, load_<host>.log); the newest run of each tag is used. The measured flow: 1 KiB every 10 us (+0..1 us) from
fpga4 p1 through the switch to fpga4 p2; the load: fpga1/2/3 send periodic 1 KiB frames from their p1 into fpga4 p2,
so the switch's egress queue towards p2 is the one contended. Parts, both from stamps on one card's PHC:
  Switch = CMAC tx stamp -> CMAC rx stamp (serialisation, RS-FEC, cables, the Tofino and its queue)
  NIC    = the sending card's sync tap -> CMAC tx stamp + the receiving card's CMAC rx stamp -> if tap
           (the transmit and receive halves of the NIC, as m_breakdown's NIC row)

m_nic_ccdf: CCDF of the switch, one colour a load (idle, the highest load without a standing queue, 3 x 100 Gb/s),
            and of the NIC at every one of those loads in one grey dashed style (its curves coincide); log x in us.
m_nic_load: the switch's p50 and max against the offered load at the contended port (all three load cards + the
            measured flow, in % of 100 Gb/s), log y; the measured flow's loss in the table.
Writes $SYNSUS_RESULTS/<exp>/m_nic_{ccdf,load}.{pdf,png} and m_nic_table.tsv.
"""
import argparse, glob, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import pandas as pd
import figstyle as fs
from runs import RESULTS

ap = argparse.ArgumentParser()
ap.add_argument("--runs", default=os.path.join(RESULTS, "nicmeas"))
ap.add_argument("--exp", default="motivation")
ap.add_argument("--ccdf-tags", nargs="+", default=["idle", "load33", "congested"])
a = ap.parse_args()
out = os.path.join(RESULTS, a.exp)
os.makedirs(out, exist_ok=True)


def newest(tag):
    d = sorted(glob.glob(os.path.join(a.runs, "*_" + tag)))
    return d[-1] if d else None


def seg(d, x, y):
    """y - x modulo 2^32 (the stamps are the PHC's low 32 bits; read as integers, never float64)"""
    v = (d[y].to_numpy(np.int64) - d[x].to_numpy(np.int64)) & 0xFFFFFFFF
    return np.where(v >= 1 << 31, v - (1 << 32), v)


def wire_gbps(log):
    """a load card's rate: the median of its per-second '(X Gb/s of wire)' lines"""
    g = [float(m.group(1)) for m in re.finditer(r"\(([\d.]+) Gb/s of wire\)", open(log).read())]
    return float(np.median(g)) if g else 0.0


def load_run(path):
    d = pd.read_csv(os.path.join(path, "meas.csv"), comment="#", dtype="int64")
    d = d[(d.mac_tx_ok == 1) & (d.bad == 0)]
    sw = seg(d, "t_mac_tx", "t_mac_rx")
    nic = seg(d, "t_sync_tx", "t_mac_tx") + seg(d, "t_mac_rx", "t_if_rx")
    log = open(os.path.join(path, "meas.log")).read()
    sm = re.search(r"SUMMARY role=meas .*?sent=(\d+) .*?seconds=([\d.]+)", log)
    fl = re.search(r"FLOW port=1 flow=0 arrived=(\d+) received=(\d+) lost=(\d+)", log)
    meta = open(os.path.join(path, "meta.txt")).read()
    secs = float(re.search(r"len \d+, .*?, (\d+) s", meta).group(1))
    length = int(re.search(r"len (\d+)", meta).group(1))
    sent = int(sm.group(1))
    meas_gbps = sent * (length + 24) * 8 / secs / 1e9 if sent else 0.0   # 24: FCS, preamble, gap
    loads = [wire_gbps(f) for f in sorted(glob.glob(os.path.join(path, "load_*.log")))]
    return dict(sw=sw, nic=nic, load_pct=sum(loads) + meas_gbps, per_card=loads, sent=sent,
                lost=int(fl.group(3)), arrived=int(fl.group(1)))


tags = ["idle"] + sorted({os.path.basename(p).split("_", 2)[2] for p in glob.glob(os.path.join(a.runs, "*_load*"))},
                         key=lambda t: int(t[4:])) + ["congested"]
runs = {t: load_run(newest(t)) for t in tags if newest(t)}


def ccdf_xy(v, k=4000):
    v = np.sort(v)
    n = len(v)
    idx = np.unique(np.concatenate([np.linspace(0, n - 1, k).astype(int), np.arange(max(0, n - k), n)]))
    return v[idx], 1.0 - idx / n


def label(t):
    r = runs[t]
    return "Idle" if t == "idle" else "%.0f%% load" % r["load_pct"]


# ---- m_nic_ccdf ----
fig, ax = fs.figure("m_nic_ccdf")
for i, t in enumerate(a.ccdf_tags):
    r = runs[t]
    x, y = ccdf_xy(r["sw"])
    ax.plot(x / 1e3, np.maximum(y, 0.5 / len(r["sw"])), color=fs.SLOTS[i], lw=0.9, drawstyle="steps-post",
            label="Switch, " + label(t).lower().replace("idle", "idle"))
for j, t in enumerate(a.ccdf_tags):
    r = runs[t]
    x, y = ccdf_xy(r["nic"])
    ax.plot(x / 1e3, np.maximum(y, 0.5 / len(r["nic"])), color=fs.INK_MUTED, lw=0.9, ls="--",
            drawstyle="steps-post", label="NIC, every load" if j == 0 else None)
ax.set_xscale("log")
ax.set_yscale("log")
ax.set_xlim(0.2, 400)
ax.set_ylim(1e-6, 1.5)
ax.set_xlabel("Latency (µs)")
ax.set_ylabel("CCDF")
ax.legend(loc="center", bbox_to_anchor=(0.6, 0.45), fontsize=5, frameon=False, handlelength=1.6, borderaxespad=0.2,
          labelspacing=0.25)
fs.save(fig, out, "m_nic_ccdf", rect=(0.05, 0, 1, 1))

# ---- m_nic_load ----
fig, ax = fs.figure("m_nic_load")
order = sorted(runs, key=lambda t: runs[t]["load_pct"])
xs = np.array([runs[t]["load_pct"] for t in order])
for stat, fn, i in (("p50", np.median, 0), ("max", np.max, 0)):
    ys = np.array([fn(runs[t]["sw"]) for t in order]) / 1e3
    st = fs.STATS[stat]
    ax.plot(xs, ys, color=fs.SLOTS[i], ls=st["linestyle"], lw=st["linewidth"], marker=st.get("marker", "o"),
            ms=2.5, mfc=fs.SLOTS[i] if st["fill"] else "white", mec=fs.SLOTS[i],
            label="Switch, " + ("median" if stat == "p50" else stat))
ys = np.array([np.median(runs[t]["nic"]) for t in order]) / 1e3
ax.plot(xs, ys, color=fs.SLOTS[1], ls="--", lw=0.9, marker="s", ms=2.5, mfc=fs.SLOTS[1], mec=fs.SLOTS[1],
        label="NIC, median")
ax.axvline(100, color=fs.INK_MUTED, lw=0.6, ls=":")
ax.set_yscale("log")
ax.set_ylim(0.2, 400)
ax.set_xlim(0, max(xs) * 1.05)
ax.set_xlabel("Offered load (%)")
ax.set_ylabel("Latency (µs)")
ax.legend(loc="center right", bbox_to_anchor=(1.0, 0.45), fontsize=5, frameon=False, handlelength=1.6,
          borderaxespad=0.2, labelspacing=0.25)
fs.save(fig, out, "m_nic_load", rect=(0.05, 0, 1, 1))

with open(os.path.join(out, "m_nic_table.tsv"), "w") as f:
    f.write("tag\tload_pct\tper_card_gbps\tsent\tlost\tlost_pct\tsw_p50\tsw_p99\tsw_p9999\tsw_max\tnic_p50\tnic_max\n")
    for t in order:
        r = runs[t]
        q = np.percentile(r["sw"], [50, 99, 99.99])
        f.write("%s\t%.1f\t%s\t%d\t%d\t%.2f\t%.0f\t%.0f\t%.0f\t%d\t%.0f\t%d\n" % (
            t, r["load_pct"], ",".join("%.2f" % g for g in r["per_card"]) or "-", r["sent"], r["lost"],
            100.0 * r["lost"] / r["sent"], q[0], q[1], q[2], r["sw"].max(), np.median(r["nic"]), r["nic"].max()))
print(open(os.path.join(out, "m_nic_table.tsv")).read())
print("wrote", os.path.join(out, "m_nic_ccdf.png"), os.path.join(out, "m_nic_load.png"))
