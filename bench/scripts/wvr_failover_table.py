#!/usr/bin/env python3
"""wvr_failover_table.py - one line per Waverunner failure run (failover.sh): how long until the hardware ran
again after the fault (halt or removal) and after the return (resume or re-add), how often the hardware was
enabled after the fault (more than ~3 means the control plane went round in circles), snapshots installed.

    wvr_failover_table.py [RUN_DIR ...]      default: every e5_failures/*_wvr_* run

Times are PHC (every replica's events carry the card's PHC). "first" is the first hardware enable of a leader
more than 2 ms after the event, "last" the last one in the run.
"""
import glob
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from runs import RESULTS  # noqa: E402


def events(run):
    ev = []
    for f in glob.glob(os.path.join(run, "*.events")):
        node = int([l for l in open(f) if l.startswith("# node")][0].split()[2])
        for l in open(f):
            if l.startswith("EV "):
                w = l.split()
                ev.append((int(w[1]), node, w[3], " ".join(w[4:])))
    return sorted(ev)


def ms(x):
    return "%8.1f ms" % x if x is not None else "   never  "


runs = sys.argv[1:] or sorted(d for d in glob.glob(os.path.join(RESULTS, "e5_failures", "*_wvr_*")) if os.path.isdir(d))
for run in runs:
    ev = events(run)
    t0 = next((t for t, n, k, r in ev if k in ("halted", "leave")), None)
    t1 = next((t for t, n, k, r in ev if k in ("resumed", "rejoin")), None)
    if t0 is None:
        print("%-40s no fault" % os.path.basename(run))
        continue
    hw = [t for t, n, k, r in ev if k == "hw_on" and "as=leader" in r]
    a = next((t for t in hw if t > t0 + 2e6 and (t1 is None or t < t1)), None)
    b = [t for t in hw if t1 and t > t1 + 2e6]
    print("%-40s fault->hw %s | back->hw first %s last %s | hw_on %3d | snapshots %d" % (
        os.path.basename(run), ms((a - t0) / 1e6 if a else None), ms((b[0] - t1) / 1e6 if b else None),
        ms((b[-1] - t1) / 1e6 if b else None), sum(1 for t in hw if t > t0),
        sum(1 for t, n, k, r in ev if k == "install_snapshot" and t > t0)))
