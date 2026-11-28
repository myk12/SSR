#!/usr/bin/env python3
"""nm_join.py - the two ends of a cross-host run (nmhost --mode tx on the sender, --mode rx on the receiver;
../run_x.sh, ../DESIGN.md section 13) joined by seq into the CSV that nmhost --mode both writes.

  nm_join.py RUN    reads RUN/tx.csv, RUN/rx.csv, RUN/tx.log, RUN/rx.log; writes RUN/host.csv and a SUMMARY line
                    (sent, received, lost) appended to RUN/host.log. The clock samples stay apart: RUN/tx_clk.csv
                    (the sender's PHC against its REALTIME), RUN/rx_clk.csv (the receiver's); nm_host_parts.py
                    reads them when host.csv has no host_clk.csv beside it.
"""
import os, sys
import pandas as pd

run = sys.argv[1]
tx = pd.read_csv(os.path.join(run, "tx.csv"), comment="#", dtype="int64")
rx = pd.read_csv(os.path.join(run, "rx.csv"), comment="#", dtype="int64")
d = rx.merge(tx, on="seq", how="inner")
cols = ["seq", "t_app", "t_sw_tx", "t_hw_tx", "t_hw_rx", "t_sw_rx", "t_app_rx", "valid", "if_tx", "sync_tx",
        "direct_tx", "direct_rx", "sync_rx", "if_rx", "if_tx_old", "if_rx_old"]
with open(os.path.join(run, "host.csv"), "w") as f:
    f.write("# nm_join.py: tx.csv (sender's host and card) + rx.csv (receiver's) by seq; t_app, t_sw_tx on the sender's "
            "REALTIME, t_sw_rx, t_app_rx on the receiver's; t_hw_tx on the sender's PHC, t_hw_rx on the receiver's\n")
    d[cols].to_csv(f, index=False)


def summary(log):
    for ln in open(os.path.join(run, log)):
        if ln.startswith("SUMMARY"):
            return dict(w.split("=", 1) for w in ln.split()[1:])
    return {}


st, sr = summary("tx.log"), summary("rx.log")
sent = int(st.get("sent", len(tx)))
line = (f"SUMMARY role=host_x sent={sent} received={len(rx)} joined={len(d)} lost={sent - len(d)} "
        f"send_fail={st.get('send_fail', '?')} late={st.get('late', '?')} no_sw_tx={st.get('no_sw_tx', '?')} "
        f"no_hw_tx={st.get('no_hw_tx', '?')} bad_seq={sr.get('bad_seq', '?')} load_sent={st.get('load_sent', '?')} "
        f"load_received={sr.get('load_received', '?')}\n")
with open(os.path.join(run, "host.log"), "a") as f:
    f.write(line)
print(line, end="")
