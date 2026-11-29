#!/usr/bin/env python3
"""e14_window.py - E14's 1-h incast runs: Synsus and Waverunner through one stretch of the trace with several bursts
(2026-11-03, the author: both near 90 % of their own capacity, no Mu; the bursts and their durations in the background).

    e14_window.py [--exp e14_incast_1h] [--start-ms T] [--window-ms 600] [--name e14h_window]

Series: e14_1h_tput.py's per-ms caches on the trace's time axis. Synsus (e14h_series_synsus90.npz, run *_own_l90: 223 Mops/s,
90 % of its capacity) is the log, the most any replica committed per ms; Waverunner (e14h_series_final.npz, run
20261026_220511_wvr_xtr_shared_l50: 50 Mops/s, ~86 % of wvr-bench's 58.5) is the commits its client sees. Both runs
replay the same trace (trace_seed7_1h_3ports.txt), so the bursts are the same in both panels.

Default window (2026-11-03, the author: dense bursts): of the 600-ms stretches that start >= 60 ms after a burst and in
which Synsus's log never stalls and no Synsus replica stays out more than 2.5 ms past a burst's end, the one with the most
bursts (19; the longest Synsus outage past its burst 2.2 ms, the hour's median 1.5). (The densest without the stall
condition, 1795346.7, held two moments where a replica was still rejoining when the next burst hit another one, and
Synsus's log stopped for ~2 ms each.) The bursts are shaded, their durations not labelled.
An earlier pick (1414284.7 - 40) held a 0.55-ms burst after which a Synsus replica stayed out 10.3 ms: the coordinator's
Prepare waited 9.8 ms for both other replicas' replies (usually ~0.25 ms), a control-plane outlier (~1.9 % of bursts
leave a replica out > 5 ms past their end).
The paper shows 200..400 ms of that 600-ms stretch (2026-11-03, the author). Then (the same day) two windows instead,
one kind of burst each: --start-ms 2670901.89 (five bursts, all into Waverunner followers, every one halting its leader's
hardware) -> e14h_window_follower, and 1271477.41 (six bursts into Waverunner's leader, none halting it) ->
e14h_window_leader; both found among the 200-ms windows with >= 3 bursts of one role, 60 ms quiet before, and no Synsus log
stall nor a Synsus outage > 2.5 ms past a burst.
"""
import argparse, os
import numpy as np
from runs import exp_dir
import figstyle as fs
import e14_common as c

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e14_incast_1h")
ap.add_argument("--start-ms", type=float, default=1461116.99 - 40 + 200, help="the window's start on the trace (ms)")
ap.add_argument("--window-ms", type=float, default=200)
ap.add_argument("--synsus-tag", default="e14_shared_c4m500_incast_shared_ptrace_rand_nogpu_own_l90")
ap.add_argument("--name", default="e14h_window")
a = ap.parse_args()
out = exp_dir(a.exp)
CMDS = 15
PORT_HOST = ("replica-s1", "replica-s3", "replica-s2")
synsus = np.load(os.path.join(out, "e14h_series_synsus90.npz"))["synsus"]
wvr = np.load(os.path.join(out, "e14h_series_final.npz"))["wvr"]
B, PORT = c.trace_bursts(c.newest(out, a.synsus_tag), ports=True)

w0 = int(a.start_ms)
w1 = w0 + int(a.window_ms)
x = (np.arange(w0, w1) - w0)
inb = np.flatnonzero((B[:, 1] > w0) & (B[:, 0] < w1))
# one panel in Mops/s (2026-11-03, the author: the throughput gap itself, not normalised)
fig, ax = fs.figure("e14h_window")
for i in inb:
    ax.axvspan(B[i, 0] - w0, B[i, 1] - w0, color=fs.INK_MUTED, alpha=0.18, lw=0, zorder=0)
for name, v in (("Waverunner", wvr), ("Synsus", synsus)):                    # Synsus drawn last, on top
    y = v[w0:w1] * 1000 * CMDS / 1e6                                   # requests per ms -> Mops/s
    med = np.nanmedian(v[:3598 * 1000]) * 1000 * CMDS / 1e6
    ax.plot(x, y, color=fs.SYSTEMS[name]["color"], lw=0.9, zorder=2, label=name)
    print("%-10s median of the hour %.1f Mops/s; in the window min %.1f, ms below half %d" % (
        name, med, np.nanmin(y), int((y < med / 2).sum())))
ax.set_ylim(0, 300)
ax.set_ylabel("Throughput (Mops/s)")
h, l = ax.get_legend_handles_labels()
ax.legend(h[::-1], l[::-1], loc="upper left", fontsize=6, ncol=2, handlelength=1.6, columnspacing=1.0, frameon=True,
          framealpha=1, edgecolor="none", borderaxespad=0.2, borderpad=0.2)
axes = [ax]
for i in inb:
    print("burst at %+7.1f ms, %.2f ms, into -%s" % (B[i, 0] - w0, B[i, 1] - B[i, 0], PORT_HOST[PORT[i]][-2:]))
axes[-1].set_xlabel("Time (ms)")
axes[-1].set_xlim(0, a.window_ms)
fs.save(fig, out, a.name)
print("wrote", os.path.join(out, a.name + ".png"))
