#!/usr/bin/env python3
"""ptp_sample.py - sample this node's PTP offset from the grandmaster (Motivation, the clock figure).

  sudo ptp_sample.py OUT.csv SECONDS [--hz 16] [--uds /var/run/ptp4l]

Asks the node's ptp4l (the one synsusd runs on the FPGA's control port) for TIME_STATUS_NP through pmc at --hz and
writes one line a sample: seconds since the start (CLOCK_MONOTONIC), master_offset (ns, the servo's last
measurement of this clock against the grandmaster), gmPresent. The grandmaster itself reports 0. 16 Hz is ptp4l's
Sync rate here (--logSyncInterval=-4): a sample may repeat the previous measurement or skip one, which a scatter
over 30 minutes does not show.
"""
import argparse, shutil, subprocess, time, os
ap = argparse.ArgumentParser()
ap.add_argument("out"); ap.add_argument("seconds", type=float)
ap.add_argument("--hz", type=float, default=16); ap.add_argument("--uds", default="/var/run/ptp4l")
ap.add_argument("--domain", type=int, default=0, help="the PTP domain of that ptp4l (synsusd's: 0)")
ap.add_argument("--phc", help="also stamp each sample with this PHC's time (a /dev/ptpN, or auto = the Synsus card's): "
                "places the samples on Synsus's time base, e.g. against the incast's bursts (2026-10-29)")
a = ap.parse_args()
phc = None
if a.phc:
    dev = a.phc if a.phc != "auto" else "/dev/" + os.listdir("/sys/class/synsus/synsus0/device/../ptp")[0]
    phc = ((~os.open(dev, os.O_RDONLY)) << 3) | 3          # FD_TO_CLOCKID
pmc = shutil.which("pmc") or "/usr/sbin/pmc"
if not os.path.exists(pmc):
    pmc = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../opt/bin/pmc")   # the repository's opt/ (git-ignored)
# one pmc for the whole run, a command a sample on its stdin (a pmc each cost ~100 ms: 10 Hz at most)
cmd = [pmc, "-u", "-b", "0", "-d", str(a.domain), "-s", a.uds]
p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
t0 = time.monotonic(); period = 1.0 / a.hz; nxt = t0
with open(a.out, "w") as f:
    f.write("# t_s master_offset_ns gm_present%s\n" % (" phc_ns" if phc else ""))
    while time.monotonic() - t0 < a.seconds:
        now = time.monotonic()
        if now < nxt:
            time.sleep(nxt - now)
        nxt += period
        p.stdin.write("GET TIME_STATUS_NP\n"); p.stdin.flush()
        off = gm = None
        while True:                       # the reply ends with gmIdentity
            w = p.stdout.readline().split()
            if not w:
                continue
            if w[0] == "master_offset" and len(w) == 2: off = int(w[1])
            if w[0] == "gmPresent" and len(w) == 2: gm = 1 if w[1] == "true" else 0
            if w[0] == "gmIdentity":
                break
        if off is not None:
            f.write("%.4f %d %d%s\n" % (time.monotonic() - t0, off, gm if gm is not None else -1,
                                         " %d" % time.clock_gettime_ns(phc) if phc else ""))
            f.flush()
p.stdin.close(); p.terminate()
