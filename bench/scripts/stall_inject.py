#!/usr/bin/env python3
"""stall_inject.py - the slow-node experiment (EVALUATION.md E9): freeze a replica's host software for D ms every P ms.

    sudo stall_inject.py --names wvr-raft --period-ms 100 --stall-ms 2 --seconds 32 [--delay 3.5] [--cpu 0]

A host that pauses now and then (a scheduling hiccup, a noisy neighbour, a GC pause: "fail-slow", Gunawi et al.,
FAST'18; "gray failure", Huang et al., HotOS'17) is the perturbation; the measurement is what it does to the OTHER
replicas. The processes named (comm, exact) are waited for (up to 60 s), moved into /sys/fs/cgroup/synsus_stall and
frozen / thawed through cgroup v2's freezer (cgroup.freeze) - not SIGSTOP: a process started under sudo stops its
sudo too when it is stopped, and that sudo stays stopped after a SIGCONT to the child alone (the flood of
2026-10-06). Frozen tasks show no stop to their parents. The first stall starts --delay seconds after the processes
are found, then one every --period-ms for --seconds, or until they are gone; at the end everything is thawed and
moved back to the cgroup it came from. The injector runs SCHED_FIFO on --cpu (off the bench cores).

Prints one STALL_SUMMARY line: stalls, requested ms, the measured time from the freeze request to `frozen 1` in
cgroup.events (mean / max us; ~0.3 ms) and the frozen interval (`frozen 1` seen to the thaw, mean / max ms), which is
the one --stall-ms sets.
"""
import argparse, os, subprocess, sys, time

ap = argparse.ArgumentParser()
ap.add_argument("--names", required=True, help="comma-separated process names (comm)")
ap.add_argument("--period-ms", type=float, required=True)
ap.add_argument("--stall-ms", type=float, required=True)
ap.add_argument("--seconds", type=float, required=True)
ap.add_argument("--delay", type=float, default=0.0)
ap.add_argument("--cpu", type=int, default=0)
a = ap.parse_args()

CG = "/sys/fs/cgroup/synsus_stall"
os.sched_setaffinity(0, {a.cpu})
os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(50))


def pids_of(names):
    out = []
    for n in names:
        r = subprocess.run(["pgrep", "-x", n], capture_output=True, text=True)
        out += [int(p) for p in r.stdout.split()]
    return out


names = a.names.split(",")
t_wait = time.monotonic()
pids = pids_of(names)
while len(pids) < len(names):
    if time.monotonic() - t_wait > 60:
        sys.exit("stall_inject: %s not found within 60 s (found %s)" % (a.names, pids))
    time.sleep(0.01)
    pids = pids_of(names)
os.makedirs(CG, exist_ok=True)
home = {}
for p in pids:
    home[p] = open("/proc/%d/cgroup" % p).read().strip().split("::", 1)[1]
    open(CG + "/cgroup.procs", "w").write(str(p))
print("stall_inject: %s -> %s (from %s)" % (pids, CG, sorted(set(home.values()))), flush=True)


def freeze(v):
    with open(CG + "/cgroup.freeze", "w") as f:
        f.write("1" if v else "0")


def frozen():
    return "frozen 1" in open(CG + "/cgroup.events").read()


def alive():
    return any(os.path.exists("/proc/%d" % p) for p in pids)


def sleep_until(t):
    while True:
        d = t - time.perf_counter_ns()
        if d <= 0:
            return
        if d > 300_000:
            time.sleep((d - 200_000) / 1e9)


P, D = int(a.period_ms * 1e6), int(a.stall_ms * 1e6)
t0 = time.perf_counter_ns() + int(a.delay * 1e9)
t_end = t0 + int(a.seconds * 1e9)
lat, held = [], []
i = 0
try:
    while D > 0:
        t = t0 + i * P
        if t >= t_end:
            break
        sleep_until(t)
        if not alive():
            break
        ts = time.perf_counter_ns()
        freeze(1)
        while not frozen():
            pass
        tf = time.perf_counter_ns()             # D counts from here: the request takes ~0.3 ms to complete
        lat.append(tf - ts)
        sleep_until(tf + D)
        freeze(0)
        held.append(time.perf_counter_ns() - tf)
        i += 1
finally:
    freeze(0)
    for p in pids:
        if os.path.exists("/proc/%d" % p):
            try:
                open("/sys/fs/cgroup" + home[p] + "/cgroup.procs", "w").write(str(p))
            except OSError as e:
                print("stall_inject: could not move %d back to %s: %s" % (p, home[p], e), flush=True)
    try:
        os.rmdir(CG)
    except OSError:
        pass
n = len(held)
print("STALL_SUMMARY stalls=%d period_ms=%g stall_ms=%g freeze_lat_mean_us=%.1f freeze_lat_max_us=%.1f "
      "held_mean_ms=%.3f held_max_ms=%.3f" % (n, a.period_ms, a.stall_ms, sum(lat) / max(1, n) / 1e3,
                                              max(lat or [0]) / 1e3, sum(held) / max(1, n) / 1e6, max(held or [0]) / 1e6),
      flush=True)
