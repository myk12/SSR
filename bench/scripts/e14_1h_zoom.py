#!/usr/bin/env python3
"""e14_1h_zoom.py - E14's 1-h runs: both systems' committed rate around single bursts (2026-10-27, the author: zoom into
a burst and compare the timelines), one panel a burst, 1-ms bins on the trace's time axis.

    e14_1h_zoom.py [--exp e14_incast_1h] [--suffix _final] [--bursts K ...] [--offsets FILE ...]

Default bursts (picked from e14h_bursts<SUFFIX>.tsv): a 2-5-ms burst with no other burst 60 ms before or 260 ms after it,
one into a Waverunner follower (not the client's host) that halted the leader's hardware - the common case, 60 % of
the bursts - and one into Waverunner's leader, each the one whose Waverunner stall is closest to the median of its kind.
Lines: Synsus's log (the most any replica committed per ms), Synsus's victim (the replica whose port the burst fills: its own
view of the log), Waverunner (the commits its client sees). Shaded: the bursts, labelled with the port they fill.
"""
import argparse, os
import numpy as np
import pandas as pd
from runs import exp_dir
import figstyle as fs
import e14_common as c

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e14_incast_1h")
ap.add_argument("--load", type=int, default=50)
ap.add_argument("--suffix", default="_final")
ap.add_argument("--synsus-tag", default="e14_shared_c4m500_incast_shared_ptrace_50mops_rand_nogpu_final")
ap.add_argument("--bursts", type=int, nargs="*", help="rows of e14h_bursts<SUFFIX>.tsv")
ap.add_argument("--offsets", nargs="*", default=[])
ap.add_argument("--dur", type=float, nargs=2, default=(2, 5), metavar=("MIN", "MAX"), help="the default picks' burst duration (ms)")
ap.add_argument("--before-ms", type=float, default=20)
ap.add_argument("--window-ms", type=float, default=120)
ap.add_argument("--row", action="append", default=[], metavar="SUFFIX:LOAD:SYNSUS_TAG:OFFSETS:LABEL",
                help="another run of Synsus alone as a row below, the same bursts (the same trace): e.g. Synsus at its own 90 %%")
ap.add_argument("--synsus", metavar="SUFFIX:LOAD:SYNSUS_TAG:OFFSETS", help="the first row's Synsus from another run (Waverunner stays "
                "--suffix's): e.g. Synsus at its own 90 %% beside Waverunner at 50 Mops/s, its own ~90 %%")
ap.add_argument("--norm", action="store_true", help="each line divided by its own median over the --before-ms before the burst "
                "(1 = its rate before it): systems at different loads in one panel")
ap.add_argument("--wvr-events", metavar="OFFSETS", help="mark Waverunner's control-plane events (its leader's hardware off / on, "
                "the software leader, prepare_hw) from its run's .events, OFFSETS = that run's offsets log")
ap.add_argument("--wvr-tag", default="wvr_xtr_shared")
ap.add_argument("--name", help="output name (default e14h_zoom<SUFFIX>)")
a = ap.parse_args()
out = exp_dir(a.exp)
L, CMDS = a.load, 15
PORT_HOST = ("replica-s1", "replica-s3", "replica-s2")
SYNSUS_C, WVR_C = fs.SYSTEMS["Synsus"]["color"], fs.SYSTEMS["Waverunner"]["color"]
R = pd.read_csv(os.path.join(out, "e14h_bursts%s.tsv" % a.suffix), sep="\t")
z = np.load(os.path.join(out, "e14h_series%s.npz" % a.suffix))      # e14_1h_tput.py's cache: synsus (the log), wvr (client)

if a.bursts:
    picks = [(k, "") for k in a.bursts]
else:
    on = R["on"].to_numpy()
    iso = (np.r_[np.inf, np.diff(on)] > 60) & (np.r_[np.diff(on), np.inf] > 260) & (R["dur"] > a.dur[0]) & (R["dur"] < a.dur[1])
    picks = []
    for title, k in (("into a Waverunner follower", iso & (R["wvr_role"] == "follower") & (R["wvr_client"] == 0) & (R["wvr_halt"] == 1)),
                     ("into Waverunner's leader", iso & (R["wvr_role"] == "leader") & (R["wvr_halt"] == 0))):
        s = R[k]
        picks.append((int((s["wvr_sys_stall"] - s["wvr_sys_stall"].median()).abs().idxmin()), title))

def offsets_file(files):
    if not files:
        return None
    f = "/tmp/e14_offsets_%d_%d.txt" % (os.getpid(), len(tmp))
    with open(f, "w") as w:
        for x in files:
            w.write(open(x).read())
    tmp.append(f)
    return f


tmp = []
# rows: (label, series cache, run, load, offsets, with Waverunner); the first is the main run's
if a.synsus:
    suf, ld, tag, offs = a.synsus.split(":", 3)
    rows = [("", np.load(os.path.join(out, "e14h_series%s.npz" % suf)), c.newest(out, "%s_l%d" % (tag, int(ld))), int(ld),
             offsets_file([offs] if offs else []), True)]
else:
    rows = [("Both at %d Mops/s" % L, z, c.newest(out, "%s_l%d" % (a.synsus_tag, L)), L,
             offsets_file(a.offsets), True)]
for spec in a.row:
    suf, ld, tag, offs, label = spec.split(":", 4)
    rows.append((label, np.load(os.path.join(out, "e14h_series%s.npz" % suf)), c.newest(out, "%s_l%d" % (tag, int(ld))), int(ld),
                 offsets_file([offs] if offs else []), False))
B, PORT = c.trace_bursts(rows[0][2], ports=True)


def wvr_marks(evs):
    """Waverunner's leader-side events as (t, label) and its hardware-off spans [(t0, t1)]: a leader's hw_off starts one,
    the next hw_on as=leader ends it; neighbours within 1.5 ms share a label"""
    marks, spans, t_off = [], [], None
    for t, l in sorted(evs):
        w = l.split()
        kv = dict(x.split("=", 1) for x in w[1:] if "=" in x)
        if w[0] == "hw_off" and kv.get("role") == "leader":
            lab = {"hw_halt_retx": "hw halt: retx buffer full", "append_reject": "hw halt: append reject"}.get(kv.get("why"), "hw off")
            t_off = t if t_off is None else t_off
        elif w[0] == "leader" and kv.get("fpga") == "0":
            lab = "sw leader"
        elif w[0] == "prepare_hw":
            lab = "prepare hw, %s reachable" % kv.get("reachable")
        elif w[0] == "hw_on" and kv.get("as") == "leader":
            lab = "hw on"
            if t_off is not None:
                spans.append((t_off, t))
                t_off = None
        else:
            continue
        if marks and t - marks[-1][0] < 1.5:
            marks[-1] = (marks[-1][0], marks[-1][1] + ", " + lab)
        else:
            marks.append((t, lab))
    if t_off is not None:
        spans.append((t_off, np.inf))
    return marks, spans


wev = None
if a.wvr_events:
    wd = c.newest(out, "%s_l%d" % (a.wvr_tag, L))
    wev = [e for h in PORT_HOST for e in c.wvr_node(wd, h, L, a.wvr_events)["events"]]

fig, axes = fs.figure("e14h_zoom" if len(rows) == 1 else "e14h_zoom2", len(rows), len(picks), sharex="col", squeeze=False)
handles = {}
for ri, (rlabel, zz, sd, ld, off, with_wvr) in enumerate(rows):
    node = {}
    for ci, (k, title) in enumerate(picks):
        ax = axes[ri][ci]
        r = R.loc[k]
        p = int(r["port"])
        if p not in node:
            node[p] = c.synsus_node(sd, PORT_HOST[p], ld, off)["bins"]
        w0 = int(r["on"] - a.before_ms)
        x = np.arange(w0, w0 + int(a.window_ms)) - r["on"]
        for i in np.flatnonzero((B[:, 1] > w0) & (B[:, 0] < w0 + a.window_ms)):
            ax.axvspan(B[i, 0] - r["on"], B[i, 1] - r["on"], color=fs.INK_MUTED, alpha=0.15, lw=0)
            if ri == 0:
                ax.text((B[i, 0] + B[i, 1]) / 2 - r["on"], 1.0, "-%s" % PORT_HOST[PORT[i]][-2:], transform=ax.get_xaxis_transform(),
                        ha="center", va="bottom", fontsize=5.5, color=fs.INK_MUTED)
        mops = lambda v: v[w0:w0 + int(a.window_ms)] * 1000 * CMDS / 1e6
        at = lambda v: " at %.0f Mops/s" % (np.nanmedian(v[:3598 * 1000]) * 1000 * CMDS / 1e6) if a.synsus else ""   # the hour's median
        lines = [(zz["synsus"], "Synsus%s, the log" % at(zz["synsus"]), SYNSUS_C, "-"), (node[p], "Synsus, the victim's view", SYNSUS_C, "--")]
        if with_wvr:
            lines.append((z["wvr"], "Waverunner" + at(z["wvr"]), WVR_C, "-"))
        for v, lab, col, ls in lines[::-1]:                  # Synsus drawn last, on top
            y = mops(v)
            pre = np.nanmedian(y[:int(a.before_ms)])
            print("  %-16s %-30s burst %d: before %.1f, min %.1f Mops/s (%.2f of before)" % (rlabel, lab, k, pre, np.nanmin(y), np.nanmin(y) / pre))
            h, = ax.plot(x, y / pre if a.norm else y, color=col, linestyle=ls, lw=1.0, label=lab)
            handles.setdefault(lab, h)
        if wev is not None and with_wvr:
            marks, spans = wvr_marks([(t - r["on"], l) for t, l in wev if w0 - 50 <= t < w0 + a.window_ms])
            ytop = 1.15 * np.nanmedian(mops(z["wvr"])[:int(a.before_ms)]) / (1 if not a.norm else
                                                                              np.nanmedian(mops(z["wvr"])[:int(a.before_ms)]))
            for t0, t1 in spans:
                h = ax.fill_between([max(t0, x[0]), min(t1, x[-1])], 0, ytop, color=WVR_C, alpha=0.10, lw=0, zorder=0.5)
                handles.setdefault("Waverunner's hardware off (software Raft)", h)
            key = []                                     # numbered markers above Waverunner's line, the key in the empty band
            for i, (t, lab) in enumerate(m for m in marks if x[0] <= m[0] <= x[-1]):
                ax.plot([t, t], [0, ytop], color=WVR_C, lw=0.5, linestyle=":", zorder=1)
                ax.text(t, ytop * (1.12 + 0.22 * (i % 2)), str(i + 1), ha="center", va="center", fontsize=5, color=WVR_C,
                        bbox=dict(boxstyle="circle,pad=0.15", fc="white", ec=WVR_C, lw=0.4))
                key.append("%d  %s" % (i + 1, lab))
                print("  wvr event %+7.2f ms  %s" % (t, lab))
            h2 = (len(key) + 1) // 2                     # two columns between Waverunner's line and Synsus's
            for col, (xk, ks) in enumerate(((0.40, key[:h2]), (0.73, key[h2:])) if key else ()):
                ax.text(xk, 0.53, ("Waverunner's leader\n" if col == 0 else "\n") + "\n".join(ks), transform=ax.transAxes,
                        ha="left", va="top", fontsize=5.5, color=WVR_C, linespacing=1.2)
            if not marks:
                ax.text(0.98, ytop * 1.04, "no Waverunner control-plane event: hardware on throughout", ha="right", va="bottom",
                        fontsize=5, color=WVR_C, transform=ax.get_yaxis_transform())
        ax.set_xlim(x[0], x[-1])
        ax.set_ylim(0, 1.25 if a.norm else 1.25 * np.nanmedian(mops(zz["synsus"])[:int(a.before_ms)]))
        if ri == 0:
            ax.set_title("%s (%.1f ms)" % (title or "burst %d" % k, r["dur"]), fontsize=fs.plt.rcParams["axes.titlesize"], pad=9)
        if ri == len(rows) - 1:
            ax.set_xlabel("Time from the burst's start (ms)")
        if ci == 0:
            unit = "Rate / rate before" if a.norm else "Mops/s"
            ax.set_ylabel(("%s\n%s" % (rlabel, unit)) if len(rows) > 1 else unit if a.norm else "Throughput (%s)" % unit)
    if ri == 0:
        for k, title in picks:
            r = R.loc[k]
            print("burst %d: trace %.1f ms, %.2f ms into -%s; Waverunner %s, stall %d ms, back %+.1f ms after it; Synsus victim out "
                  "%.2f ms (%+.2f past it), log stall %d ms" % (k, r["on"], r["dur"], PORT_HOST[int(r["port"])][-2:], r["wvr_role"],
                                                              r["wvr_sys_stall"], r["wvr_sys_back"], r["synsus_out"], r["synsus_out_past"],
                                                              r["synsus_sys_stall"]))
hl = sorted(handles.items(), key=lambda kv: ("the log" not in kv[0], not kv[0].startswith("Synsus")))   # the log, the victim, Waverunner
fig.legend([h for _, h in hl], [l for l, _ in hl], loc="upper center", ncol=3, fontsize=6, bbox_to_anchor=(0.5, 1.0),
           handlelength=2.2, columnspacing=1.2)
name = a.name or "e14h_zoom" + a.suffix
fs.save(fig, out, name, rect=(0.012, 0, 1, 0.86 if len(rows) == 1 else 0.92), center_legend=True)
for f in tmp:
    os.remove(f)
print("wrote", os.path.join(out, name + ".png"))
