#!/usr/bin/env python3
"""nm_host_parts.py - a host frame's latency in four parts (Host, PCIe/DMA, NIC, Switch) from nmhost's CSV and
its clock samples (../DESIGN.md section 11).

  nm_host_parts.py RUN/host.csv [RUN/host.csv ...] [--c-tx 99.0] [--c-rx 206.5] [--skip-s 1]

Three time bases meet in a row: CLOCK_REALTIME (t_app, t_sw_tx, t_sw_rx, t_app_rx), the PHC's time of day
(Corundum's CMAC stamps t_hw_tx, t_hw_rx) and the card's relative clock, 32 bits (the slots). They are joined so:
  relative -> PHC  one offset for the run, from the receive side (see below). The CMAC stamps are on the PHC; the direct taps, a fixed pipeline
                   away from them, are on the relative clock: CMAC tx = direct_tx + C_TX, CMAC rx = direct_rx - C_RX,
                   C_TX / C_RX from nicmeas's own idle run (direct_tx -> mac_tx 99.0, mac_rx -> direct_rx 206.5,
                   sd ~4 ns, the same at every load). The offset is the run's median of the receive side (no
                   queue between the CMAC's rx stamp and the direct rx tap); the transmit side's is printed
                   as a check: equal within a few ns unless the host's own frames share the measured frame's
                   transmit port (then the CMAC holds it behind them).
  PHC -> REALTIME  the clock samples (PTP_SYS_OFFSET_EXTENDED every 10 ms): offset = bracket midpoint - PHC,
                   a running median of 21 samples, interpolated at each stamp.
The parts (transmit + receive):
  Host      (t_sw_tx - t_app) + (t_app_rx - t_sw_rx)        the kernel's UDP stack and the application's wake-up
  PCIe/DMA  (if_tx - t_sw_tx) + (t_sw_rx - if_rx)           doorbell, descriptor and payload DMA; DMA write,
                                                            completion, interrupt, NAPI
  NIC       (CMAC tx - if_tx) + (if_rx - CMAC rx)           the card's transmit and receive pipelines
  Switch    t_hw_rx - t_hw_tx                               serialisation, RS-FEC, cables, the switch and its queue
Only PCIe/DMA depends on the PHC -> REALTIME mapping, its transmit and receive halves in opposite directions.
--idle IDLE/host.csv moves the NIC's queueing into PCIe/DMA (the author's partition, 2026-11-14): NIC = the card's
processing, PCIe/DMA = getting the frame between host memory and the port, waiting for the port included. The
card's taps split each half into segments: transmit if->sync (the interface's tx FIFO), sync->direct (the port's
async FIFO), direct->CMAC stamp (inside the CMAC, waiting for the wire); receive direct->sync, sync->if (towards
the DMA engine). (CMAC rx -> direct rx is the fixed C_RX the offset comes from.) A segment's queueing is what it
takes beyond the longest it took in the idle run, where nothing shared the port (a segment longer than that
queued); such a segment keeps its idle median in the NIC and the rest is queueing (--keep median, the default since
2026-11-26; --keep max keeps the idle maximum: a lower bound on the queueing, the 2026-11-14 rule). The idle run's NIC is unchanged by construction.
Cross-host runs (../run_x.sh, DESIGN.md section 13: the sender's card and host, the receiver's card and host) are
recognised by RUN/tx_clk.csv: the transmit stamps are on the sender's clocks, the receive stamps on the receiver's.
Then each card has its own relative -> PHC offset (the sender's from the transmit side, the median above, its p10
printed as a check; the receiver's from the receive side), each host its own PHC -> REALTIME map, and the Switch
part, t_hw_rx - t_hw_tx, spans the two PHCs that PTP keeps together. The two hosts' REALTIME clocks are not
synchronised, so total = the sum of the parts.
Writes RUN/parts.npz (--npz) (the four parts and their halves, ns) and prints a table.
"""
import argparse, os, sys
import numpy as np
import pandas as pd

ap = argparse.ArgumentParser()
ap.add_argument("csv", nargs="+")
ap.add_argument("--c-tx", type=float, default=99.0)
ap.add_argument("--c-rx", type=float, default=206.5)
ap.add_argument("--skip-s", type=float, default=1.0, help="drop the first S seconds (start-up)")
ap.add_argument("--npz", default="parts.npz", help="the file written next to each csv (parts_qdma.npz with --idle)")
ap.add_argument("--idle", help="an idle run's host.csv: move each NIC segment's time beyond its idle maximum to PCIe/DMA")
ap.add_argument("--keep", choices=["median", "max"], default="median",
                help="with --idle: what a segment that queued keeps in the NIC: the idle median (default, 2026-11-26) "
                     "or the idle maximum (the 2026-11-14 rule)")
a = ap.parse_args()


def sdiff32(x, y):
    """x - y for 32-bit ns stamps, signed"""
    v = (np.asarray(x, np.int64) - np.asarray(y, np.int64)) & 0xFFFFFFFF
    return np.where(v >= 1 << 31, v - (1 << 32), v)


def load(path):
    d = pd.read_csv(path, comment="#", dtype="int64")
    n0 = len(d)
    d = d[(d.t_sw_tx > 0) & (d.t_hw_tx > 0) & (d.t_hw_rx > 0) & (d.t_sw_rx > 0) & ((d.valid & 0x3C6) == 0x3C6)]
    return d[d.t_app >= d.t_app.min() + a.skip_s * 1e9], n0


def offsets(d):
    # relative -> PHC: the offset that turns a 32-bit relative stamp into the PHC's low 32 bits
    return (np.median(sdiff32(d.t_hw_tx.to_numpy() - round(a.c_tx), d.direct_tx.to_numpy())),
            np.median(sdiff32(d.t_hw_rx.to_numpy() + round(a.c_rx), d.direct_rx.to_numpy())))


def segments(d, off):
    """the NIC halves' segments, ns: transmit (if->sync, sync->direct, direct->CMAC), receive (direct->sync, sync->if)"""
    return ([sdiff32(d.sync_tx, d.if_tx), sdiff32(d.direct_tx, d.sync_tx),
             sdiff32(d.t_hw_tx.to_numpy(), d.direct_tx.to_numpy() + off)],
            [sdiff32(d.sync_rx, d.direct_rx), sdiff32(d.if_rx, d.sync_rx)])


def cross(path):
    return os.path.exists(os.path.join(os.path.dirname(path), "tx_clk.csv"))


def card_offsets(d, path):
    """(sender card's, receiver card's) relative -> PHC offset: one card's receive side, or each card its own side"""
    o_tx, o_rx = offsets(d)
    return (int(round(o_tx)) if cross(path) else int(round(o_rx))), int(round(o_rx))


def rt_map(clk):
    mid = (clk.sys_before.to_numpy() + clk.sys_after.to_numpy()) // 2
    cp = clk.phc.to_numpy()
    o = pd.Series(mid - cp).rolling(21, center=True, min_periods=1).median().to_numpy()
    return (lambda x: x + np.interp(x, cp, o).astype(np.int64)), (mid - cp) - o, clk


if a.idle:
    di, _ = load(a.idle)
    idle_off_a = card_offsets(di, a.idle)[0]
    st, sr = segments(di, idle_off_a)
    cap_tx, cap_rx = [s.max() for s in st], [s.max() for s in sr]
    med_tx, med_rx = [int(np.median(s)) for s in st], [int(np.median(s)) for s in sr]
    keep_tx, keep_rx = (med_tx, med_rx) if a.keep == "median" else (cap_tx, cap_rx)
    print(f"idle segment maxima (ns): transmit {cap_tx}, receive {cap_rx}; medians {med_tx}, {med_rx}; keep {a.keep}")

for path in a.csv:
    d, n0 = load(path)
    x = cross(path)
    rd = lambda f: pd.read_csv(f, comment="#", dtype="int64")
    if x:
        rt_tx, res_tx, clk_tx = rt_map(rd(os.path.join(os.path.dirname(path), "tx_clk.csv")))
        rt_rx, res_rx, clk_rx = rt_map(rd(os.path.join(os.path.dirname(path), "rx_clk.csv")))
    else:
        rt_tx, res_tx, clk_tx = rt_map(rd(path[:-4] + "_clk.csv"))
        rt_rx, res_rx, clk_rx = rt_tx, res_tx, clk_tx
    off_tx, off_rx = offsets(d)
    off_a, off_b = card_offsets(d, path)
    if x and a.idle:
        # The sender card's offset comes from its transmit side (direct tap -> CMAC tx = C_TX), which holds only while
        # nothing queues inside the CMAC. With the port at line rate (2026-11-26: 16 iperf flows from the sender
        # itself) most measured frames wait there behind host frames, the median moved by 115 ns and every NIC
        # transmit read 115 ns short (1.3 % below the idle minimum). The offset is a fixed relation between two
        # clocks on one card (the same to the ns across runs and hours), so a cross-host run takes the idle run's.
        off_a = idle_off_a
    # the receive side only: nothing queues between the CMAC's receive stamp and the direct rx tap, while on the
    # transmit side a frame waits inside the CMAC behind the host's own frames when they share the port (the first
    # UDP load run: off_tx 58 ns above off_rx, off_rx the idle runs' value to the ns). off_tx stays a check: equal
    # to off_rx within a few ns whenever nothing queues in front of the measured frame's transmit.
    def phc(rel, near, off):
        """a relative stamp on the PHC, using a nearby PHC time for the upper bits"""
        return near + sdiff32(np.asarray(rel, np.int64) + off, near)

    if_tx = phc(d.if_tx, d.t_hw_tx.to_numpy(), off_a)
    if_rx = phc(d.if_rx, d.t_hw_rx.to_numpy(), off_b)
    host_tx = d.t_sw_tx.to_numpy() - d.t_app.to_numpy()
    host_rx = d.t_app_rx.to_numpy() - d.t_sw_rx.to_numpy()
    pcie_tx = rt_tx(if_tx) - d.t_sw_tx.to_numpy()
    pcie_rx = d.t_sw_rx.to_numpy() - rt_rx(if_rx)
    nic_tx = d.t_hw_tx.to_numpy() - if_tx
    nic_rx = if_rx - d.t_hw_rx.to_numpy()
    sw = d.t_hw_rx.to_numpy() - d.t_hw_tx.to_numpy()
    total = d.t_app_rx.to_numpy() - d.t_app.to_numpy()
    q_tx = q_rx = np.zeros(len(d), np.int64)
    if a.idle:      # the NIC's queueing, moved to PCIe/DMA (see the docstring)
        st, sr = segments(d, off_a)
        # a segment queued when it took longer than its idle maximum; it then keeps keep_* (the idle median by
        # default: waiting does not slow the stage's own work, so it keeps its typical time; the maximum, the
        # 2026-11-14 rule, left every queued stage at its upper end and the busy host's NIC ~20 ns high)
        q_tx = sum(np.where(s > c, s - k, 0) for s, c, k in zip(st, cap_tx, keep_tx))
        q_rx = sum(np.where(s > c, s - k, 0) for s, c, k in zip(sr, cap_rx, keep_rx))
        nic_tx, pcie_tx = nic_tx - q_tx, pcie_tx + q_tx
        nic_rx, pcie_rx = nic_rx - q_rx, pcie_rx + q_rx
    parts = {"Host": host_tx + host_rx, "PCIe/DMA": pcie_tx + pcie_rx, "NIC": nic_tx + nic_rx, "Switch": sw,
             "host_tx": host_tx, "host_rx": host_rx, "pcie_tx": pcie_tx, "pcie_rx": pcie_rx,
             "nic_tx": nic_tx, "nic_rx": nic_rx, "nic_queue_tx": q_tx, "nic_queue_rx": q_rx, "total": total}
    if x:   # two REALTIME clocks: the end-to-end time is the parts' sum
        parts["total"] = total = parts["Host"] + parts["PCIe/DMA"] + parts["NIC"] + parts["Switch"]
    np.savez_compressed(os.path.join(os.path.dirname(path), a.npz), **parts)
    if x:
        p10 = np.percentile(sdiff32(d.t_hw_tx.to_numpy() - round(a.c_tx), d.direct_tx.to_numpy()), 10)
        print(f"{path}: {len(d)} of {n0} frames, cross-host; sender card relative->PHC {off_tx:.0f} (p10 {p10:.0f}, used {off_a}), "
              f"receiver card {off_rx:.0f}; clock samples tx {len(clk_tx)} / rx {len(clk_rx)}, bracket p50 "
              f"{np.median(clk_tx.sys_after - clk_tx.sys_before):.0f} / {np.median(clk_rx.sys_after - clk_rx.sys_before):.0f}"
              f" ns, residual sd {res_tx.std():.0f} / {res_rx.std():.0f} ns")
    else:
        print(f"{path}: {len(d)} of {n0} frames; relative->PHC offset from tx {off_tx:.0f}, from rx {off_rx:.0f} "
              f"(differ {off_tx - off_rx:+.0f} ns); clock samples {len(clk_tx)}, bracket p50 "
              f"{np.median(clk_tx.sys_after - clk_tx.sys_before):.0f} ns, residual sd {res_tx.std():.0f} ns")
    if a.idle:
        print(f"  NIC queueing moved to PCIe/DMA: transmit in {np.mean(q_tx > 0):.2%} of frames (max {q_tx.max()} ns), "
              f"receive in {np.mean(q_rx > 0):.2%} (max {q_rx.max()} ns)")
    print(f"  {'part':<10}{'mean':>9}{'sd':>8}{'p1':>8}{'p50':>8}{'p99':>9}{'p99.9':>9}{'p99.99':>10}{'min':>8}{'max':>10}")
    for k, v in parts.items():
        q = np.percentile(v, [1, 50, 99, 99.9, 99.99])
        print(f"  {k:<10}{v.mean():9.0f}{v.std():8.0f}{q[0]:8.0f}{q[1]:8.0f}{q[2]:9.0f}{q[3]:9.0f}{q[4]:10.0f}"
              f"{v.min():8d}{v.max():10d}")
    # the check that sum of parts = the end-to-end time (the mapping cancels)
    if not x:
        err = parts["Host"] + parts["PCIe/DMA"] + parts["NIC"] + parts["Switch"] - total
        print(f"  sum of parts - total: max |{np.abs(err).max()}| ns")
