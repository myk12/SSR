#!/usr/bin/env python3
"""nm_parts.py - the NIC and switch latency of nicmeas's measured flow, segment by segment, from the
CSV of `nicmeas --role meas --out` (../DESIGN.md). nicprobe's np_parts.py with nicmeas's file names.

  nm_parts.py RUN.csv [RUN.csv ...] [--tsv OUT.tsv] [--skip-s 0]

Every stamp is the low 32 bits of the card's relative PTP clock in ns, so a segment is a difference
modulo 2^32 (read as integers: a PHC time in float64 keeps only ~256 ns, the 2026-10-30 lesson).
The segments, in the frame's path order:

  gen -> sync_tx          ~0: the generator joins at the sync tap
  sync_tx -> direct_tx    the port's transmit asynchronous FIFO (core clock -> MAC clock)
  direct_tx -> mac_tx     the CMAC's transmit pipeline up to its PTP timestamp
  mac_tx -> mac_rx        CMAC to CMAC: serialisation, RS-FEC, cables, the switch and its queue
  mac_rx -> direct_rx     the CMAC's receive pipeline after its timestamp, to the direct tap
  direct_rx -> sync_rx    the port's receive asynchronous FIFO (MAC clock -> core clock)
  sync_rx -> if_rx        the interface's receive path (frame FIFO, checksum, hash) to the if tap
  mac_rx -> if_rx         the receive side whole
  gen -> if_rx            the whole path

Prints one table per file (n, mean, sd, p1, p50, p99, p99.99, min, max, max-min in ns); --tsv writes them.
"""
import argparse, os, sys
import numpy as np
import pandas as pd

ap = argparse.ArgumentParser()
ap.add_argument("csv", nargs="+")
ap.add_argument("--tsv")
ap.add_argument("--skip-s", type=float, default=0.0, help="drop the first S seconds of frames (t_gen)")
a = ap.parse_args()

STAMPS = ["t_gen", "t_sync_tx", "t_direct_tx", "t_mac_tx", "t_mac_rx", "t_direct_rx", "t_sync_rx", "t_if_rx"]
SEGS = [(STAMPS[k], STAMPS[k + 1]) for k in range(len(STAMPS) - 1)] + [("t_mac_rx", "t_if_rx"), ("t_gen", "t_if_rx")]


def seg(d, x, y):
    v = (d[y].to_numpy(np.int64) - d[x].to_numpy(np.int64)) & 0xFFFFFFFF
    return np.where(v >= 1 << 31, v - (1 << 32), v)


rows = []
for path in a.csv:
    d = pd.read_csv(path, comment="#", dtype="int64")
    n0 = len(d)
    d = d[(d.mac_tx_ok == 1) & (d.bad == 0)]
    if a.skip_s > 0:
        # the time since the first frame: the running sum of t_gen's steps (each < 2^32 ns)
        g = d.t_gen.to_numpy(np.int64)
        el = np.concatenate([[0], np.cumsum((g[1:] - g[:-1]) & 0xFFFFFFFF)])
        d = d[el >= a.skip_s * 1e9]
    print(f"{path}: {len(d)} frames ({n0 - len(d)} left out: no CMAC transmit stamp, a bad frame, or skipped)")
    print(f"  {'segment':<24}{'mean':>8}{'sd':>7}{'p1':>7}{'p50':>7}{'p99':>7}{'p99.99':>8}{'min':>7}{'max':>7}{'max-min':>8}")
    for x, y in SEGS:
        v = seg(d, x, y)
        if not len(v):
            continue
        q = np.percentile(v, [1, 50, 99, 99.99])
        name = f"{x[2:]} -> {y[2:]}"
        print(f"  {name:<24}{v.mean():8.1f}{v.std():7.1f}{q[0]:7.0f}{q[1]:7.0f}{q[2]:7.0f}{q[3]:8.0f}{v.min():7d}{v.max():7d}{v.max() - v.min():8d}")
        rows.append((os.path.basename(path), name, len(v), v.mean(), v.std(), *q, v.min(), v.max()))
if a.tsv:
    with open(a.tsv, "w") as f:
        f.write("run\tsegment\tn\tmean_ns\tsd_ns\tp1_ns\tp50_ns\tp99_ns\tp9999_ns\tmin_ns\tmax_ns\n")
        for r in rows:
            f.write("%s\t%s\t%d" % r[:3] + "".join("\t%.1f" % x for x in r[3:]) + "\n")
    print("wrote", a.tsv)
