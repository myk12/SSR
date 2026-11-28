#!/usr/bin/env python3
"""kv_digest_cmp.py RUN - the replicas' store digests of a kv_sweep.sh run (DIGEST=1) compared round by round.

Every <host>_<load>.digest has `DIGEST round crc` lines: the store's state (every partition's CRC of the PUTs it
applied, in log order) when its apply threads passed that round. Two replicas that applied the same log print the
same crc for every round both reached. Prints, per load, how many rounds all replicas share and how many differ.
"""
import glob, os, re, sys
from collections import defaultdict

run = sys.argv[1]
by_load = defaultdict(dict)
for f in glob.glob(os.path.join(run, "*.digest")):
    m = re.match(r"(.+)_(\d+)\.digest$", os.path.basename(f))
    by_load[int(m.group(2))][m.group(1)] = {int(r): c for _, r, c in (l.split() for l in open(f) if l.startswith("DIGEST"))}
bad = 0
for load in sorted(by_load):
    d = by_load[load]
    common = set.intersection(*(set(v) for v in d.values())) if d else set()
    diff = [r for r in sorted(common) if len({v[r] for v in d.values()}) > 1]
    bad += len(diff)
    print("load %3d%%: %d replicas, %d rounds in common, %d differ%s" % (load, len(d), len(common), len(diff),
          (": first at round %d" % diff[0]) if diff else ""))
sys.exit(1 if bad else 0)
