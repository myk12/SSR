#!/usr/bin/env python3
"""e14_wvr_halts.py - Waverunner under E14's incast: what turns the leader's hardware off, burst by burst.

    e14_wvr_halts.py RUN_DIR [OFFSETS]

RUN_DIR is one xtraffic_base.sh wvr run at 50 % (the trace's fourth column picks the victim port, -12 / -13 / -11);
OFFSETS the card - RDMA PHC samples taken during it (the run's offsets.log). Prints every hw_off event by host, cause
and role; the triggers (a leader's hw_halt_retx / append_reject, a follower's election on silence) and how many fall
inside a burst's window [on, min(next on, on + 200 ms)); per burst, by the victim's hardware role when it starts and
by duration: the share of bursts whose first trigger is none / retx / reject / silent, triggers a burst, and the p50
lag from the burst's start to its first trigger.  (Written 2026-11-06 for the 11-03 rerun; in the repository since
2026-11-07, e14_wvr_retx.)"""
import sys, re, collections
import numpy as np
sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
import e14_common as c

d = sys.argv[1]
offs = sys.argv[2] if len(sys.argv) > 2 else None
HOSTS = ("inet-p4lab-12", "inet-p4lab-13", "inet-p4lab-11")
B, P = c.trace_bursts(d, ports=True)
W = {h: c.wvr_node(d, h, 50, offs, timeline=False) for h in HOSTS}

# triggers: a leader's hardware turned off by the hardware or by a follower's reject, or a follower's election on silence
trig = []          # (t_ms, host, cause)
allcause = collections.Counter()
for h in HOSTS:
    for t, e in W[h]["events"]:
        if e.startswith("hw_off"):
            why = re.search(r"why=(\S+)", e).group(1)
            role = re.search(r"role=(\S+)", e)
            allcause[(h[-2:], why, role.group(1) if role else "?")] += 1
            if why in ("hw_halt_retx", "append_reject") and role and role.group(1) == "leader":
                trig.append((t, h, why))
        elif e.startswith("election why=leader_silent") or e.startswith("election why=timeout"):
            trig.append((t, h, e.split()[1][4:]))
trig.sort()
print("run", d.split("/")[-1])
print("hw_off events (host, why, role):")
for k, v in sorted(allcause.items(), key=lambda x: -x[1]):
    print("   %s %-14s %-9s %6d" % (k[0], k[1], k[2], v))
T = np.array([x[0] for x in trig]); C = np.array([x[2] for x in trig])
print("triggers:", collections.Counter(C).most_common())

# windows: [on, min(next on, on + 200 ms))
nxt = np.r_[B[1:, 0], np.inf]
w1 = np.minimum(nxt, B[:, 0] + 200)
lo, hi = max(0, T.min() - 1000), T.max() + 1000
ins = (B[:, 0] > 2000) & (B[:, 1] < hi - 300)          # skip the start-up
i0 = np.searchsorted(T, B[:, 0]); i1 = np.searchsorted(T, w1)
dur = B[:, 1] - B[:, 0]
inb = np.zeros(len(T), bool)
for a, b in zip(i0[ins], i1[ins]):
    inb[a:b] = True
print("triggers inside some burst window: %d of %d; outside: %s" % (inb.sum(), len(T), collections.Counter(C[~inb]).most_common()))

# per burst: the victim's hardware role at the start, the first trigger's cause, the number of triggers
role = {h: None for h in HOSTS}
rows = []
for k in np.flatnonzero(ins):
    v = HOSTS[P[k]]
    r = c.role_at(W[v]["roles"], np.array([B[k, 0]]))[0]
    cs = C[i0[k]:i1[k]]
    first = cs[0] if len(cs) else "none"
    lag = T[i0[k]] - B[k, 0] if len(cs) else np.nan
    rows.append((dur[k], r, first, len(cs), lag, P[k]))
rows = np.array(rows, dtype=object)
BUCK = ((0, 0.1), (0.1, 0.5), (0.5, 1), (1, 2), (2, 5), (5, 10), (10, 99))
for role_sel in ("follower", "leader", "off"):
    sel = rows[rows[:, 1] == role_sel]
    print("\nbursts into a %s's port: %d" % (role_sel, len(sel)))
    print("   %-10s %6s %8s %8s %8s %8s %10s %12s" % ("dur ms", "n", "none %", "retx %", "reject %", "silent %", "trig/burst", "lag p50 ms"))
    for a, b in BUCK:
        s = sel[(sel[:, 0] >= a) & (sel[:, 0] < b)]
        if not len(s):
            continue
        f = s[:, 2]
        lg = np.array([x for x in s[:, 4] if x == x], float)
        print("   %4.1f-%-5.1f %6d %8.1f %8.1f %8.1f %8.1f %10.2f %12s" % (a, b, len(s), 100 * (f == "none").mean(),
              100 * (f == "hw_halt_retx").mean(), 100 * (f == "append_reject").mean(),
              100 * np.isin(f, ("leader_silent", "timeout")).mean(), s[:, 3].astype(float).mean(),
              "%.2f" % np.median(lg) if len(lg) else "-"))
