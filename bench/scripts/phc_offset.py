#!/usr/bin/env python3
"""phc_offset.py /dev/ptpA /dev/ptpB - the offset B - A between two PHCs of one host, ns (run as root).

For the cross-traffic runs (docs/xtraffic.md): S6 carries both a Synsus card (its PHC in Synsus's PTP domain) and
a ConnectX (its PHC in the RDMA domain the background senders schedule by), so B - A there maps the senders'
burst times onto Synsus's round ids. Reads A, B, A back to back 200 times and keeps the pair with the shortest
bracket; prints `offset_ns bracket_ns`. (Each read is a clock_gettime on the PHC's dynamic clock id.)
"""
import os, sys, time

def clk(path):
    return ((~os.open(path, os.O_RDONLY)) << 3) | 3          # FD_TO_CLOCKID

a, b = clk(sys.argv[1]), clk(sys.argv[2])
best = None
for _ in range(200):
    a0 = time.clock_gettime_ns(a); b0 = time.clock_gettime_ns(b); a1 = time.clock_gettime_ns(a)
    if best is None or a1 - a0 < best[1]:
        best = (b0 - (a0 + a1) // 2, a1 - a0)
print(best[0], best[1])
