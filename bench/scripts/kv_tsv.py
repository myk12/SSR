#!/usr/bin/env python3
"""kv_tsv.py RUN LOAD HOST ... - the key-value store's KVSUMMARY lines of one load point (docs/kvstore.md) appended
to RUN/kv_sweep.tsv, one row a host that printed one: load_pct, host, then the line's fields in its order (the same
fields on every system: kv.c's kv_print_fields, after a few of the system's own). The baselines' sweeps call it
with KV=1 (bench/baselines/*/); synsus-kv's kv_sweep.sh writes sweep.tsv from its SUMMARY lines itself. Prints one
line a host."""
import os, sys

run, load, *hosts = sys.argv[1:]
tsv = os.path.join(run, "kv_sweep.tsv")
for h in hosts:
    log = os.path.join(run, "%s_%s.log" % (h, load))
    if not os.path.exists(log):                     # raft_sweep.sh (Waverunner) names them .out
        log = os.path.join(run, "%s_%s.out" % (h, load))
    lines = [l for l in open(log, errors="replace") if l.startswith("KVSUMMARY ")] if os.path.exists(log) else []
    if not lines:
        print("load %s%% %s: no KVSUMMARY" % (load, h))
        continue
    kv = [x.split("=", 1) for x in lines[-1].split()[1:] if "=" in x]
    if not os.path.exists(tsv) or os.path.getsize(tsv) == 0:
        open(tsv, "w").write("\t".join(["load_pct", "host"] + [k for k, _ in kv]) + "\n")
    open(tsv, "a").write("\t".join([load, h] + [v for _, v in kv]) + "\n")
    d = dict(kv)
    print("load %s%% %s: own %s/s, log %s/s, rejected %s of %s, fill %s, mean %s p99 %s p9999 %s max %s us" % (
        load, h, d.get("own_per_s"), d.get("log_per_s"), d.get("rejected"), d.get("offered"), d.get("fill"),
        d.get("lat_mean_us"), d.get("lat_p99_us"), d.get("lat_p9999_us"), d.get("lat_max_us")))
