#!/usr/bin/env python3
"""raw_phc_pairs.py PHC SECONDS - (CLOCK_MONOTONIC_RAW, PHC) pairs once a second for SECONDS, to stdout (run as root).

For Mu's incast runs (2026-10-27): Mu's main-ol stamps its per-ms series with CLOCK_MONOTONIC_RAW (as a user it cannot
open the PHC), the senders schedule the bursts by the RDMA port's PHC; these pairs, taken on the leader's host next to
the run, map one onto the other (the two drift by ppm, so one pair at the start is not enough over minutes).
Each pair is the best of 20 reads raw, PHC, raw (the shortest bracket): `PAIR raw_ns phc_ns bracket_ns`.
"""
import os, sys, time

phc = ((~os.open(sys.argv[1], os.O_RDONLY)) << 3) | 3          # FD_TO_CLOCKID
end = time.monotonic() + float(sys.argv[2])
R = time.CLOCK_MONOTONIC_RAW
while time.monotonic() < end:
    best = None
    for _ in range(20):
        a = time.clock_gettime_ns(R); p = time.clock_gettime_ns(phc); b = time.clock_gettime_ns(R)
        if best is None or b - a < best[2]:
            best = ((a + b) // 2, p, b - a)
    print("PAIR %d %d %d" % best, flush=True)
    time.sleep(1)
