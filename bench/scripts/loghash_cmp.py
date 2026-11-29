#!/usr/bin/env python3
"""loghash_cmp.py - is the log the same on every node? (local delivery, docs/local_delivery.md, 2026-11-01)

    loghash_cmp.py RUN_DIR [LOAD ...]

synsus-bench --loghash (sweep.sh LOGHASH=1) writes, per block of 4096 rounds, the number of rounds the node
committed and a CRC32C over them: each round's id and counts, then every node's committed pieces in node order
(its own from its proposal ring, the peers' from its payload ring). A block every node committed the same rounds
of must have one CRC on all of them; a node that missed rounds (a halt) has another count there, and a block
a node marked stale (its checker fell more than the payload ring behind and read later rounds' pages) is not
compared either. Prints, per load, the blocks compared, equal and different, and exits 1 on any difference.
"""
import glob, os, sys
from collections import defaultdict

run = sys.argv[1]
loads = sys.argv[2:] or sorted({os.path.basename(f).rsplit("_", 1)[1].split(".")[0]
                                for f in glob.glob(os.path.join(run, "*_*.loghash"))}, key=int)
bad = 0
for load in loads:
    files = sorted(glob.glob(os.path.join(run, f"*_{load}.loghash")))
    blocks = defaultdict(dict)          # block -> host -> (first, rounds, crc)
    for f in files:
        host = os.path.basename(f).rsplit("_", 1)[0]
        for line in open(f):
            w = line.split()
            b, first, n, crc = w[:4]
            blocks[int(b)][host] = (int(first), int(n), crc, len(w) > 4)   # "stale": that node's checker fell behind
    hosts = [os.path.basename(f).rsplit("_", 1)[0] for f in files]
    full = sorted(b for b, v in blocks.items() if len(v) == len(hosts))
    # the first and the last block of a run are cut by the start and the end at different moments
    inner = full[1:-1]
    stale = [b for b in inner if any(v[3] for v in blocks[b].values())]
    cmp_ = [b for b in inner if len({v[1] for v in blocks[b].values()}) == 1 and b not in set(stale)]
    diff = [b for b in cmp_ if len({v[2] for v in blocks[b].values()}) != 1]
    rounds = sum(next(iter(blocks[b].values()))[1] for b in cmp_)
    print(f"load {load}: {len(hosts)} nodes, {len(inner)} inner blocks, {len(cmp_)} with the same rounds everywhere "
          f"({rounds} rounds), {len(cmp_) - len(diff)} equal, {len(diff)} DIFFERENT"
          + (f"; skipped: {len(stale)} where a node's checker fell behind (stale pages), "
             f"{len(inner) - len(cmp_) - len(stale)} where the rounds differ" if len(inner) != len(cmp_) else ""))
    for b in diff[:5]:
        print(f"   block {b}: " + ", ".join(f"{h} {v[1]} rounds crc {v[2]}" for h, v in sorted(blocks[b].items())))
    bad += len(diff)
sys.exit(1 if bad else 0)
