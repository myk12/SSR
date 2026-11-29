#!/usr/bin/env python3
"""e3_breakdown.py - E3: where a commit's time goes, and which side of the split owns its variance (EVALUATION.md E3).

    e3_breakdown.py [--tag TAG] [--stamp STAMP] [--label TEXT] [--window N] [--start F]

The run is the newest tagged TAG (default zc) in results/e3_breakdown (runs.py;
collect.sh e3_breakdown/zc 60 250000: zero-copy, 4000 Poisson req/s per node). Every peer row
carries the stamps of one request on the PHC: the application's (t0 created,
t1 handed over, t6 its record seen; the bench's CLOCK_MONOTONIC_RAW mapped onto
the PHC), and the NICs' (rev104, synsus_packet.vh THE LATENCY PROBE):

  t_db      the sender's NIC saw the doorbell that covers the request
  t_issue   its proposal reader issued the DMA read
  t2        the read completed: the NIC has the piece
  t3        the tx engine started the frame (window and pacing allowing)
  t_mac_rx  the receiver's MAC took the frame (its PTP timestamp)
  t4        the receiver's rx engine took the header
  t_landed  the round's last page reached the receiver's host memory
  t_last_frag / t_last_ctrl   the round's last counted fragment / the deciding
            round's last control frame at the receiver
  t5        the receiver's core decided the round

THE PARTITION: four parts that follow each other and add up to t6 - t0 (the
author's, 2026-10-07):

  host TX      t0 -> t2        the application, the library, the doorbell write,
                               the NIC's DMA read of the request: the request
                               going from the application into the NIC
  round wait   t2 -> t3        the send window (cutoff, pacing)
               t4 -> t5        the rest of the payload period, then the control
                               period (every node's control frame to the
                               deadline, the evaluation)
  network      t3 -> t4        NIC tx, wire, switch, NIC rx
  host RX      t5 -> t6        the record written back and polled

The round wait is one part: all of it is the synchronous round's structure, set
by the configuration (round length, cutoff, deadline) and kept by the NIC's
timing; given the phase of the round at which the NIC had the request it is
known to ~0.1 us (e3_phase), and it is bounded by a round plus the deadline.
The control period inside it is a constant (F -> t5 = 2.164 us, sd 1 ns, at 8 us, D = 1;
F the instant the request's round's counts freeze: (round + D) x round_ns + (x - settle),
D = pipe_depth and x = ctrl_offset_ns of the run's synsus.cfg, docs/pipeline.md; with D = 1
and the control frame at the round's start, the boundary ending the request's round).
--exp names the experiment directory (default e3_breakdown). The finer
segments (doorbell, DMA read, MAC to rx engine, ...) are in breakdown.tsv.

THREE FIGURES (figstyle SIZES):
  e3_series  --window consecutive requests (default 300) at the first receiver (default the
             stretch where the host side varies most; --start 0..1 a fixed
             place), the parts stacked from the steadiest up, each request a
             point on its band's edge;
  e3_ccdf    one CCDF (log y, to the sample's resolution) of the four parts and
             the total: the dataplane parts are steps or end at a hard bound,
             the host parts are narrow with a long tail;
  e3_phase   the round wait against the phase at which the NIC had the request
             (phase_figure).
Figures and breakdown.tsv go to results/e3_breakdown/. breakdown.tsv: mean, sd, p50, p99, p99.99, max of every part, of the finer
segments (doorbell, queue, DMA read, MAC to rx engine, ...) and of the timing
margins the dataplane keeps (the last control frame before the deadline, the
last fragment before the boundary, the payload in host memory before the
decision), per receiving node and overall.
"""
import argparse, csv, os
import numpy as np
from runs import exp_dir, run_dir, cfg_value, wire_bytes
import figstyle as fs

COLS = ("node seq round t0 t1 t2 t3 t4 t5 t6 db issue macrx landed lastfrag lastctrl").split()
C = {n: i for i, n in enumerate(COLS)}


def load(path):
    """Every peer row with all its stamps, int64 ns, columns as COLS (own rows have no t2..t4)."""
    rows = []
    with open(path) as f:
        r = csv.reader(f)
        next(r)
        for p in r:
            if len(p) >= len(COLS) and all(p[i] for i in range(len(COLS))):
                rows.append([int(x) for x in p[:len(COLS)]])
    return np.array(rows, dtype=np.int64).reshape(-1, len(COLS))


def col(t, n):
    return t[:, C[n]]


SETTLE = 32     # BUILD: the tracker's settle (derive_round)


def geometry(d):
    """The round's shape from the run's synsus.cfg, as derive_round derives it (bench/scripts/derive.py):
    round, D, x, the control deadline (offset in a round), the cutoff, the pre-window's end, the
    first start after the control frame."""
    def opt(k, dflt):
        try:
            return cfg_value(d, k)
        except KeyError:
            return dflt
    T, D, x = cfg_value(d, "round_ns"), opt("pipe_depth", 1), opt("ctrl_offset_ns", SETTLE)
    prop, guard = cfg_value(d, "prop_ns"), cfg_value(d, "guard_ns")
    ctrl_prop = opt("ctrl_prop_ns", prop)
    n = sum(1 for line in open(os.path.join(d, "synsus.cfg")) if line.strip().startswith("[node"))
    wire_bits = wire_bytes(d) * 8
    frame = -(-wire_bits // 100)
    period = int(np.ceil(wire_bits * (n - 1) / 100 * 250 / 1000 * 1.02)) * 4
    deadline = x + guard + ctrl_prop + (n - 1) * 6 + SETTLE
    cutoff = min(D * T + (x - SETTLE) - frame - prop - guard - SETTLE, T - frame, T + x - (prop - ctrl_prop))
    pre_end = 0
    if x > SETTLE:
        pre_end = min(x - (prop - ctrl_prop), x - frame - 16)
        if pre_end < 24 + period:
            pre_end = 0
    return dict(T=T, D=D, x=x, deadline=deadline, cutoff=cutoff, pre_end=pre_end, first=x + 120)


def boundary(t, g):
    """F: the PHC time at which the request's round's counts freeze (its ack leaves)."""
    return (col(t, "round") + g["D"]) * g["T"] + (g["x"] - SETTLE)


def parts(t, rnd):
    """The four parts, ns, in time order: (key, label, side, values)."""
    return [
        ("host_tx",    "host TX",    "host",  col(t, "t2") - col(t, "t0")),
        ("round_wait", "round wait", "round", (col(t, "t3") - col(t, "t2")) + (col(t, "t5") - col(t, "t4"))),
        ("network",    "network",    "NIC",   col(t, "t4") - col(t, "t3")),
        ("host_rx",    "host RX",    "host",  col(t, "t6") - col(t, "t5")),
    ]


def segments(t, g):
    """The finer segments and the margins, ns: (name, values)."""
    B = boundary(t, g)
    deadline_at = (col(t, "round") + g["D"]) * g["T"] + g["deadline"]
    d = lambda a, b: col(t, b) - col(t, a)
    return [
        ("app t0->t1", d("t0", "t1")),
        ("doorbell t1->t_db", d("t1", "db")),
        ("NIC queue t_db->t_issue", d("db", "issue")),
        ("DMA read t_issue->t2", d("issue", "t2")),
        ("window wait t2->t3", d("t2", "t3")),
        ("tx+wire+switch t3->t_mac_rx", d("t3", "macrx")),
        ("NIC rx t_mac_rx->t4", d("macrx", "t4")),
        ("payload period t4->F", B - col(t, "t4")),
        ("control F->t5", col(t, "t5") - B),
        ("record to app t5->t6", d("t5", "t6")),
        ("page DMA: last fragment stored -> its page in host memory t_last_frag->t_landed", d("lastfrag", "landed")),
        ("margin: payload in memory before decision t_landed->t5", d("landed", "t5")),
        ("margin: last fragment before the freeze t_last_frag->F", B - col(t, "lastfrag")),
        ("margin: last control frame before the deadline", deadline_at - col(t, "lastctrl")),
        ("evaluation t_last_ctrl->t5", d("lastctrl", "t5")),
        ("host = host TX + host RX", (col(t, "db") - col(t, "t0")) + d("t5", "t6")),
        ("dataplane t_db->t5", d("db", "t5")),
        ("total t0->t6", d("t0", "t6")),
    ]


V = fs.VARIANT_SLOTS     # the parts in the variants' palette (2026-11-23; with "orig" the colours they always had)
COLOR = {"host_tx": V[1], "round_wait": V[2], "network": V[0], "host_rx": V[3]}


def stats(v):
    return dict(mean=v.mean(), sd=v.std(), p50=np.percentile(v, 50), p99=np.percentile(v, 99),
                p9999=np.percentile(v, 99.99), max=v.max())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", default="zc")
    ap.add_argument("--stamp", help="a run other than the newest of the tag")
    ap.add_argument("--label", default="")
    ap.add_argument("--window", type=int, default=200, help="consecutive requests in e3_series")
    ap.add_argument("--start", type=float, default=None,
                    help="where in the run the window starts, 0..1; default: where the host varies most")
    ap.add_argument("--exp", default="e3_breakdown", help="the experiment directory under $SYNSUS_RESULTS")
    ap.add_argument("--prefix", default="e3", help="the figures' file names: PREFIX_series, PREFIX_ccdf, PREFIX_phase")
    ap.add_argument("--sender", type=int, help="only the requests this node proposed (seen at every other node): keeps "
                    "one host's noise as sender out (2026-11-22: S3's producer stalled in the 90 %% run)")
    a = ap.parse_args()
    d = run_dir(a.exp, a.tag, a.stamp)
    out = exp_dir(a.exp)
    print("run:", d)
    rnd = cfg_value(d, "round_ns")
    g = geometry(d)
    print("geometry:", g)
    hosts = sorted(f[:-4] for f in os.listdir(d) if f.endswith(".csv"))
    stamps = {h: load(os.path.join(d, h + ".csv")) for h in hosts}
    if a.sender is not None:
        stamps = {h: v[v[:, C["node"]] == a.sender] for h, v in stamps.items()}
        hosts = [h for h in hosts if len(stamps[h])]
        print("sender %d: %s" % (a.sender, {h: len(stamps[h]) for h in hosts}))
    stamps["all"] = np.concatenate([stamps[h] for h in hosts])
    t = stamps["all"]
    us = lambda ns: ns / 1e3          # differences are taken in int64 ns first: no float rounding

    with open(os.path.join(out, "breakdown.tsv"), "w") as f:
        f.write("# run: %s\n" % os.path.basename(d))
        f.write("receiver\tn\tpart\tmean\tsd\tp50\tp99\tp99.99\tmax\n")
        for h in hosts + ["all"]:
            tt = stamps[h]
            rows = [(lab, us(v)) for _, lab, _, v in parts(tt, rnd)] + [(n, us(v)) for n, v in segments(tt, g)]
            for k, v in rows:
                s = stats(v)
                f.write("%s\t%d\t%s\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\n" % (
                    h, len(tt), k, s["mean"], s["sd"], s["p50"], s["p99"], s["p9999"], s["max"]))

    P = parts(t, rnd)
    part = {k: us(v) for k, _, _, v in P}
    label = {k: lab for k, lab, _, _ in P}
    side = {k: sd for k, _, sd, _ in P}
    total = us(col(t, "t6") - col(t, "t0"))

    # ---- e3_series: request after request at one receiver, the parts stacked
    # from the steadiest up, so a band wobbles only with its own part
    fig_s, axa = fs.figure("e3_series")
    rx = stamps[hosts[0]]
    rx = rx[np.argsort(col(rx, "t4"), kind="stable")]       # in the order they reached the receiver
    w = min(a.window, len(rx))
    Prx = {k: us(v) for k, _, _, v in parts(rx, rnd)}
    host_us = Prx["host_tx"] + Prx["host_rx"]
    if a.start is None:
        # the window where the host side varies most (rolling variance from
        # cumulative sums): the panel is meant to show the host's wobble, and
        # the caption must say the window was picked this way
        c1 = np.concatenate([[0.0], np.cumsum(host_us)])
        c2 = np.concatenate([[0.0], np.cumsum(host_us * host_us)])
        var = (c2[w:] - c2[:-w]) / w - ((c1[w:] - c1[:-w]) / w) ** 2
        s0 = int(np.argmax(var))
        where = "%d consecutive" % w
    else:
        s0 = int((len(rx) - w) * a.start)
        where = "%d consecutive" % w
    xs = np.arange(w)
    stack = ("network", "host_tx", "host_rx", "round_wait")
    base = np.zeros(w)
    for k in stack:
        top = base + Prx[k][s0:s0 + w]
        axa.fill_between(xs, base, top, color=COLOR[k], alpha=0.35, linewidth=0)
        axa.plot(xs, top, color=COLOR[k], linewidth=1.0)
        base = top
    axa.set_xlim(0, w - 1)
    axa.set_ylim(0, max(base.max(), np.quantile(total, 0.999)) * 1.1)
    axa.set_xlabel("Request (%s)%s" % (where, ("  " + a.label) if a.label else ""))
    axa.set_ylabel("Latency (µs)")
    axa.grid(False)
    from matplotlib.patches import Patch
    axa.legend(handles=[Patch(color=COLOR[k], label=label[k]) for k in reversed(stack)],
               ncol=len(stack), loc="lower left", bbox_to_anchor=(0.0, 1.0), borderaxespad=0.2, handlelength=1.0,
               columnspacing=1.2, fontsize=7)
    fs.save(fig_s, out, a.prefix + "_series")

    # ---- e3_ccdf: one CCDF of the four parts and the total
    fig_c, axb = fs.figure("e3_ccdf")
    n = len(total)
    probs = np.logspace(0, np.log10(1.0 / n), 400)
    q = lambda v: np.quantile(v, 1.0 - probs)
    # 2026-11-23 (the author): the total stays as a grey line without a legend entry; the text says what it is
    axb.plot(q(total), probs, color=fs.GRID, linewidth=1.6, label="_total")
    fs.line_label(axb, q(total), probs, "Total", 16.0)   # on its flat tail
    for k, lab, sd, _ in P:          # host parts dotted, the others solid
        axb.plot(q(part[k]), probs, color=COLOR[k], linewidth=1.6, linestyle=":" if sd == "host" else "-",
                 label=lab)
    axb.set_yscale("log")
    axb.set_ylim(1.0 / n, 1.3)
    axb.set_xlim(0, np.quantile(total, 1.0 - 1.0 / n) * 1.03)
    axb.set_xlabel("Latency (µs)" + ("  " + a.label if a.label else ""))
    axb.set_ylabel("CCDF")
    h, l = axb.get_legend_handles_labels()
    # rows host TX / host RX and network / round wait (2026-11-23, the author)
    order = ["host TX", "host RX", "network", "round wait"]
    if sorted(order) == sorted(l):
        h, l = fs.row_major([h[l.index(k)] for k in order], order, 2)
    fs.in_legend(axb, [h[k] for k in (0, 2, 1, 3)], [l[k] for k in (0, 2, 1, 3)], ncol=1, loc="upper right")   # inside again, one column right of the curves (2026-11-28, the author)
    fs.save(fig_c, out, a.prefix + "_ccdf")
    phase_figure(g, out, t, a.label, a.prefix)
    print(open(os.path.join(out, "breakdown.tsv")).read())


def phase_figure(g, out, t, label, prefix="e3"):
    """The round wait against the phase, in its round, at which the NIC had the
    request (t2 mod round_ns; round boundaries are multiples of round_ns of the
    PHC on every node). Each request one dot. If the dataplane is a
    deterministic function of that phase, the dots lie on lines: inside a send
    window the request leaves at once and waits for its round's decision,
    (round + D) x round_ns + deadline; outside it waits for the next window.
    The send windows (green: before the control frame [24, pre_end) when it is
    mid-round, and after it, to the cutoff) are where a fragment may start; no
    fragment starts in the rest (red). Written as e3_phase.pdf / .png, and the
    spread around the phase's median is printed: it is what is NOT the phase."""
    rnd = g["T"]
    ph = col(t, "t2") % rnd
    rw = ((col(t, "t3") - col(t, "t2")) + (col(t, "t5") - col(t, "t4"))) / 1e3
    # 10-ns bins: a 100-ns bin straddling the cutoff mixed both lines (2 us, D = 2: p99 1.9 us)
    b = ph // 10
    order = np.argsort(b, kind="stable")
    res = np.empty_like(rw)
    bs = b[order]
    edges = np.flatnonzero(np.diff(bs)) + 1
    for grp in np.split(order, edges):
        res[grp] = rw[grp] - np.median(rw[grp])
    print("phase: round wait sd %.2f us; around its phase's median (10-ns bins): p99 |dev| %.3f us, "
          "p99.99 %.3f us (a request that slips a round)" % (rw.std(), np.percentile(abs(res), 99),
                                                                  np.percentile(abs(res), 99.99)))
    fig, ax = fs.figure("e3_phase")
    send_c, idle_c, dot_c = V[2], V[4], V[3]      # the variants' blue-green palette (2026-11-23, the author)
    windows = ([(24, g["pre_end"])] if g["pre_end"] else []) + [(g["first"], g["cutoff"])]
    edges_ = [0] + [e for w in windows for e in w] + [rnd]
    for lo, hi in zip(edges_[0::2], edges_[1::2]):            # the gaps between the windows
        if hi > lo:
            ax.axvspan(lo / 1e3, hi / 1e3, color=idle_c, alpha=0.16, linewidth=0)
    for lo, hi in windows:
        ax.axvspan(lo / 1e3, min(hi, rnd) / 1e3, color=send_c, alpha=0.2, linewidth=0)
    ax.axvline(g["x"] / 1e3, color=fs.INK_MUTED, linewidth=0.6, linestyle=":")
    pick = np.random.default_rng(1).choice(len(rw), size=min(len(rw), 200000), replace=False)
    ax.scatter(ph[pick] / 1e3, rw[pick], s=0.3, color=dot_c, linewidths=0, rasterized=True)
    lo, hi = windows[-1]
    ax.text((lo + min(hi, rnd)) / 2e3, 0.4, "send window", ha="center", va="bottom", fontsize=6.5, color=V[5])
    ax.set_xlim(0, rnd / 1e3)
    ax.set_ylim(0, np.percentile(rw, 99.99) * 1.1)
    ax.set_xlabel("Time into the round (µs)" + ("  " + label if label else ""))
    ax.set_ylabel("Round wait (µs)")
    fs.save(fig, out, prefix + "_phase")


if __name__ == "__main__":
    main()
