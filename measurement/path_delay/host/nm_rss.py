#!/usr/bin/env python3
"""nm_rss.py - the ethtool -X weights that keep a receive load off the measured flow's queue (../METHOD.md).

  nm_rss.py SRC_IP DST_IP SPORT DPORT [--queues 48] [--table 256] [--load 8]

Corundum spreads received frames by the Toeplitz hash of (src IP, dst IP, src port, dst port) with the fixed
Microsoft key (Corundum's fpga/common/rtl/mqnic_ingress.v) through a 256-entry indirection table; mqnic's default table maps
entry i to queue i % 48, and p2's receive queue q interrupts on the card's vector q. A load that reaches the host
(iperf's frames past the congested switch queue) would share the measured flow's queue, interrupt and core, and
by default its other queues' interrupts sit on the cores nmhost is pinned to. So: the measured flow's entry m keeps
its default queue Q = m % 48 (its interrupt and core are the idle runs'), every other entry goes to load queues,
whose interrupts run_host.sh moves to the other NUMA node. ethtool -X takes only weights, which fill the table in
contiguous blocks in queue order, so the load queues below Q take entries [0, m) and those above take (m, 255].
Prints: m Q weights... (one weight a queue) and the load queues.
"""
import argparse, ipaddress

KEY = bytes.fromhex("6d5a56da255b0ec24167253d43a38fb0d0ca2bcbae7b30b477cb2da38030f20c6a42b73bbeac01fa")


def toeplitz(data):
    k, kl, h = int.from_bytes(KEY, "big"), len(KEY) * 8, 0
    for i, byte in enumerate(data):
        for j in range(8):
            if byte & (0x80 >> j):
                h ^= (k >> (kl - 32 - (i * 8 + j))) & 0xFFFFFFFF
    return h


def flow_hash(s, d, sp, dp):
    return toeplitz(ipaddress.ip_address(s).packed + ipaddress.ip_address(d).packed
                    + sp.to_bytes(2, "big") + dp.to_bytes(2, "big"))


ap = argparse.ArgumentParser()
ap.add_argument("src"); ap.add_argument("dst"); ap.add_argument("sport", type=int); ap.add_argument("dport", type=int)
ap.add_argument("--queues", type=int, default=48)
ap.add_argument("--table", type=int, default=256)
ap.add_argument("--load", type=int, default=8, help="load queues on each side of the measured one")
a = ap.parse_args()
assert flow_hash("66.9.149.187", "161.142.100.80", 2794, 1766) == 0x51ccc178     # the key's reference vector

m = flow_hash(a.src, a.dst, a.sport, a.dport) % a.table
q = m % a.queues
below = list(range(max(0, q - a.load), q))
above = list(range(max(q + 1, a.queues - a.load), a.queues))
if (m > 0 and not below) or (m < a.table - 1 and not above):
    raise SystemExit(f"entry {m} -> queue {q}: no load queue on one side; change the source port")
w = [0] * a.queues
w[q] = 1
for qs, n in ((below, m), (above, a.table - 1 - m)):
    for i, lq in enumerate(qs):
        w[lq] = n // len(qs) + (i < n % len(qs))
print(m, q, " ".join(map(str, w)))
print(" ".join(map(str, below + above)))
