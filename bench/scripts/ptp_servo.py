#!/usr/bin/env python3
"""ptp_servo.py - what ptp4l's PI servo does under the incast (2026-10-30, the author): per-Sync servo lines.

    ptp_servo.py RUN_DIR [--host inet-p4lab-13] [--bad-ns 500]

RUN_DIR is an e14_ptp_incast run whose slaves ran ptp4l with --summary_interval=-7 (<host>_ptp4l_persync.log: one
"master offset X sS freq F path delay D" line a Sync; S = the servo state the sample returned: 0 unlocked, 1 jump,
2 locked). linuxptp 3.1's pi_sample (pi.c): locked, |offset| > step_threshold (500 ns) -> s0 and the servo starts over
(count 0, the clock untouched); count 0 keeps that sample's successor as o0; count 1 then waits until
0.016 / ki = 0.371 s (128 Syncs a second) have passed and sets drift += (o1 - o0) / dt, stepping by o1 (s1) if
|o1| > 500 ns, else locking (s2). So a delay X in o0 sets the frequency X / 0.371 s wrong (no step: the clock runs off);
a delay X in o1 steps the clock by -X and sets the frequency -X / 0.371 s wrong.
Per episode (a run of s0 lines after a locked sample): the trigger reading, o0, o1 and the outcome, the median |offset|
over the 0.4 s after the servo re-locks. Bursts are placed from the 128-Hz CSV (ptp_<node>_<host>.csv, the card's PHC per
sample): the same distinctive offsets appear in both, their (mono, PHC) pairs give the mapping.
Prints the episode table by kind and the share of each kind that left a real clock error (> 50 ns after re-lock).
"""
import argparse, glob, os, re
import numpy as np
import e14_common as c

ap = argparse.ArgumentParser()
ap.add_argument("run")
ap.add_argument("--host", default="inet-p4lab-13")
ap.add_argument("--bad-ns", type=float, default=500)
a = ap.parse_args()
d = a.run
node = {"inet-p4lab-13": 1, "inet-p4lab-11": 2}[a.host]
rx = re.compile(r"ptp4l\[([0-9.]+)\]: master offset\s+(-?\d+) s(\d) freq\s+([-+]?\d+) path delay\s+(-?\d+)")
L = [(float(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4))) for m in map(rx.search, open(os.path.join(d, "%s_ptp4l_persync.log" % a.host))) if m]
t, o, s, f = (np.array(x) for x in zip(*L))
print("%s: %d servo lines, %.0f s; states s0 %d s1 %d s2 %d" % (a.host, len(t), t[-1] - t[0], (s == 0).sum(), (s == 1).sum(), (s == 2).sum()))

# mono -> card PHC from distinctive offsets present in both logs
csv = np.loadtxt(glob.glob(os.path.join(d, "ptp_node%d_*.csv" % node))[0], comments="#")
big_csv = {}
for v, p in zip(csv[:, 1], csv[:, 3]):
    if abs(v) > 2000:
        big_csv.setdefault(int(v), p)
pairs = [(tt, big_csv[v]) for tt, v in zip(t, o) if abs(v) > 2000 and v in big_csv]
dm = np.array([p - tt * 1e9 for tt, p in pairs])
shift = np.median(dm)
print("mono -> PHC from %d matched offsets: spread (p5..p95) %.2f ms" % (len(dm), (np.percentile(dm, 95) - np.percentile(dm, 5)) / 1e6))
phc = t * 1e9 + shift
start = c.trace_start(d)
off = c.Offset(d, os.path.join(d, "phc_offsets_13.log"))
tr = (phc - off(phc) - start) / 1e6                  # trace ms
B, P = c.trace_bursts(d, ports=True)
k = B[:, 0] < 620e3
B, P = B[k], P[k]


def in_burst(x, port=None):
    j = np.searchsorted(B[:, 0], x) - 1
    if j < 0:
        return False
    ok = x <= B[j, 1] + 0.1
    return ok and (port is None or P[j] == port)


# episodes: s0 lines that follow a locked (s2) line
eps = []
i = 1
while i < len(s):
    if s[i] == 0 and s[i - 1] == 2:
        j = i
        while j < len(s) and s[j] == 0:
            j += 1
        if j >= len(s) or j - i < 3:
            i = j
            continue
        trig, o0, o1, end_state = o[i], o[i + 1], o[j], s[j]
        after = (t > t[j]) & (t < t[j] + 0.4)
        # the median |offset| of the 0.4 s after re-lock: a clock that runs off keeps it high, a later single
        # delayed Sync does not
        worst = np.median(np.abs(o[after])) if after.any() else np.nan
        eps.append(dict(t=tr[i], trig=trig, o0=o0, o1=o1, end=end_state, n=j - i, wait=t[j] - t[i + 1], worst=worst,
                        trig_burst=in_burst(tr[i], node), o0_burst=in_burst(tr[i + 1], node), o1_burst=in_burst(tr[j], node),
                        fmin=f[i:j + 2].min(), fmax=f[i:j + 2].max(), f_after=f[j]))
        i = j
    else:
        i += 1
E = eps
print("episodes %d; window o0 -> o1 p50 %.3f s; trigger inside a burst into this node's port %.0f %%" % (
    len(E), np.median([e["wait"] for e in E]), 100 * np.mean([e["trig_burst"] for e in E])))
bad = a.bad_ns


def kind(e):
    b0, b1 = abs(e["o0"]) > bad, abs(e["o1"]) > bad
    return {(False, False): "o0 ok, o1 ok", (True, False): "o0 delayed", (False, True): "o1 delayed", (True, True): "both delayed"}[(b0, b1)]


print("\n%-14s %5s | %-34s | %s" % ("kind", "count", "median |offset| over 0.4 s after re-lock", "freq set at re-lock (ppb)"))
for kd in ("o0 ok, o1 ok", "o0 delayed", "o1 delayed", "both delayed"):
    sel = [e for e in E if kind(e) == kd]
    if not sel:
        continue
    w = np.array([e["worst"] for e in sel])
    fa = np.array([e["f_after"] for e in sel])
    print("%-14s %5d | p50 %8.0f  max %8.0f  > 50 ns: %3d | p50 %+8.0f  min %+8.0f  max %+8.0f" % (
        kd, len(sel), np.nanmedian(w), np.nanmax(w), (w > 50).sum(), np.median(fa), fa.min(), fa.max()))
print("\nexamples (trace ms: trigger, o0, o1 ns, end state, wait s, then the median |offset| ns over 0.4 s, freq at re-lock):")
for kd in ("o0 delayed", "o1 delayed", "o0 ok, o1 ok"):
    for e in [e for e in E if kind(e) == kd][:3]:
        print("  %-12s %9.1f: trig %8d  o0 %8d (in burst %d)  o1 %8d (in burst %d)  s%d  %.3f s -> worst %8.0f  freq %+8d" % (
            kd, e["t"], e["trig"], e["o0"], e["o0_burst"], e["o1"], e["o1_burst"], e["end"], e["wait"], e["worst"], e["f_after"]))
