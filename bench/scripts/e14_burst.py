#!/usr/bin/env python3
"""e14_burst.py - E14's 1-h runs: Synsus and Waverunner through ONE incast burst, with what each system does when
(2026-11-03, the author: one representative burst into a Waverunner follower's port, one into its leader's, each a
figure the size of e4_cdf, to explain every moment of an incast).

    e14_burst.py --kind follower|leader [--on MS] [--before-ms 2] [--window-ms 20] [--name e14h_burst_<kind>]

Runs: Synsus at 90 % of its capacity (*_own_l90, 223 Mops/s), Waverunner 20261026_220511 at 50 Mops/s (~86 % of its own);
both replay trace_seed7_1h_3ports. Default bursts (from e14h_bursts_synsus90wvr.tsv; 2026-11-03, the author: other bursts
may be near, one is followed): among the bursts >= 1 ms of a kind (into a follower that halts the leader's hardware, not
the client's host / into the leader without a halt) that start from a steady state (both systems >= 90 % of their rate
over the 5 ms before; 74 % of all bursts) and leave Synsus's log above half its rate, the one whose duration, Waverunner
stall, Waverunner return and Synsus return past the burst are closest to the medians of their kind: 1395087.59 (1.81 ms
into S3; median 1.89) and 3463184.54 (2.02 ms into S1; median 1.90). (A first pick, 2026-11-03, also asked for no
burst within 60 ms and 2-3.5 ms: 3031256.99 / 1904157.55.) Then (the same day, the author: a Synsus victim that tries
several times and comes back quickly after the last) the defaults are bursts with >= 2 failed Synsus rejoins and the victim
back < 0.7 ms past the burst (0.8 % of the bursts >= 1 ms; the median is 1.5 ms past), from a steady state, of similar
length: 1533510.73 (5.86 ms into S3: three failed tries, back 0.27 ms after it; Waverunner's leader halts twice, back
32 ms after the burst, typical of 5-6 ms follower bursts) and 3571410.80 (5.76 ms into S1: three failed tries, back
0.54 ms after it). Then (the author: Waverunner's double halt there is not the normal case) the follower burst is
2784419.18 (4.29 ms into S2: two failed tries, back 0.31 ms after it; Waverunner's leader halts once, back 11 ms after
the burst, the median of follower bursts 12), and the window ends at 25 ms (before the leader window's next burst).
Waverunner's 1-ms bins are drawn as a line through their middles (the author; finer bins need a rerun).
Then (2026-11-04, the author: redraw with the 100-us rerun 20261103_234050, the newest wvr_xtr_shared_l50, its 2-min
offsets.log and e14h_bursts_synsus90wvr100.tsv) 2784419.18 is no longer typical (Waverunner's leader halts twice, back
34.5 ms after the burst; p90 of 3.5-5 ms follower bursts 32.3): the follower burst is 3438869.80 (4.25 ms into S2, two
failed Synsus tries, back 0.46 ms after it; Waverunner stall 15 / back +10.9 ms, the medians 15 / 12.1 of 3.5-5.5 ms
follower bursts, one halt). The leader burst stays (stall 5 / back -0.55 there, the medians 5 / -0.5).
Every burst in the window is shaded, the followed one darker.
Then (2026-11-23, the author: Waverunner's spikes in Fig. 17 rose above its hardware rate, its line after the leader
burst looked too flat) both systems in 0.4-ms bins. The spikes are the software leader committing one AppendEntries
(up to 1 MiB, ~1087 requests) every ~1.2 ms, each into one 0.1-ms bin: their height is batch / bin width (81 Mops/s at
0.2 ms against the hardware's 59; ~40 at 0.4), the software path's mean is ~12 Mops/s. The flat line after the leader
burst is the leader draining a 12 k-request backlog at its capacity (58.9 Mops/s, sd < 1 % a bin) until ~26 ms.
Then (2026-11-23, the author: a shorter leader burst, so that the figure shows the drain ending) the leader burst is
3201359.075 (2.26 ms into S1, no halt): among the leader bursts of 2-2.5 ms without a halt, with no other burst from
5 ms before to 30 ms after and Waverunner steady before (>= 45 Mops/s, mean latency < 20 us), the one closest to their
medians of duration, rate during the burst (13 Mops/s), drain end (12.0 ms from the start; ~5.3 x the duration at every
length), Synsus's return past the burst (0.9 ms) and Waverunner's; of the four closest it needs the smallest Synsus shift
(-0.4 ms; ~-2.6 ms for the others, near 850 s). Synsus: one failed try (1.88 ms), back at 3.43 ms, 1.17 ms after the burst.

Lines: Synsus's log (per bin the most any replica committed), Synsus's victim (the replica whose port the burst fills: what
it committed; 0 while it is out), both from the replicas' per-round series (_series.bin, 8-us rounds) in 0.25-ms bins;
Waverunner, the commits its client sees (1-ms timeline). Marks: the victim's HALT and JOIN events (synsusd's log; a JOIN
followed by a HALT in the same round is a failed try) and Waverunner's control-plane events (its .events: the leader's
hardware off, the software leader, the hardware leader back).

Clock alignment. The runs' card-PHC -> trace mapping here is the runs' own (offsets at the start and the end, linear);
the 2-min offset samples of the night are gone. For Waverunner that holds within ~0.3 ms (checked: its client's rate
drops in the 1-ms bin holding the start of bursts into the leader's port, at 1890 s and 3020 s alike). For Synsus it is off
by 0.5-1.7 ms (a victim would halt 0.6 / 1.7 ms after the burst started), so Synsus's series and events are shifted by
the difference between this mapping's outage end and the table's (e14_1h.py with the samples), which puts the
victim's halt 0.04 ms after the burst's start, as e14_common's check of every outage found.
"""
import argparse, os, re
import numpy as np
import pandas as pd
from runs import exp_dir
import runs
import figstyle as fs
import e14_common as c

ap = argparse.ArgumentParser()
ap.add_argument("--exp", default="e14_incast_1h")
ap.add_argument("--kind", choices=("follower", "leader"), required=True)
ap.add_argument("--on", type=float, help="the burst's start on the trace (ms); default: the representative one")
ap.add_argument("--before-ms", type=float, default=3)
ap.add_argument("--window-ms", type=float, default=28)
ap.add_argument("--bin-ms", type=float, default=0.4, help="Synsus's bins (a multiple of 0.2 ms: whole 8-us rounds and whole 0.1-ms .tl bins; 0.25 alternated 31 and 32 rounds, +3 %% every fourth bin)")
ap.add_argument("--wvr-bin-ms", type=float, help="Waverunner's bins (default --bin-ms), rounded to a whole number of its .tl's "
                "bins: 0.1 ms since the rerun of 2026-11-03, 1 ms before")
ap.add_argument("--wvr-offsets", help="card - RDMA offsets sampled during the Waverunner run (default its offsets.log, which the "
                "2026-11-03 rerun has; else the run's own start/end mapping)")
ap.add_argument("--synsus-tag", default="e14_shared_c4m500_incast_shared_ptrace_rand_nogpu_own_l90")
ap.add_argument("--wvr-tag", default="wvr_xtr_shared_l50")
ap.add_argument("--table", default="e14h_bursts_synsus90wvr100.tsv", help="the per-burst table (Synsus's columns from the 90 %% run, "
                "Waverunner's from --wvr-tag's): e14h_bursts_synsus90wvr100.tsv for the 2026-11-03 rerun with 100-us timelines")
ap.add_argument("--name")
a = ap.parse_args()
out = exp_dir(a.exp)
CMDS = 15
H = ("replica-s1", "replica-s3", "replica-s2")
on = a.on if a.on is not None else {"follower": 3438869.80, "leader": 3201359.075}[a.kind]
M = pd.read_csv(os.path.join(out, a.table), sep="\t")
r = M.loc[(M["on"] - on).abs().idxmin()]
on, dur, victim = float(r["on"]), float(r["dur"]), H[int(r["port"])]
lo, hi = -a.before_ms, a.window_ms - a.before_ms
sd, wd = c.newest(out, a.synsus_tag), c.newest(out, a.wvr_tag)

# Synsus: every replica's per-round series around the burst
off, start = c.Offset(sd), c.trace_start(sd)
series, O, T = {}, None, None
for h in H:
    txt = open(os.path.join(sd, "%s_90.log" % h)).read()
    first, rounds, stride, T, O = map(int, re.search(
        r"SERIES file=\S+ first_round=(\d+) rounds=(\d+) stride=(\d+) round_ns=(\d+) round_offset=(\d+)", txt).groups())
    raw = np.memmap(os.path.join(sd, h + "_series.bin"), dtype=np.uint8, mode="r", shape=(rounds, stride))
    phc0 = (on + lo - 5) * 1e6 + start
    phc0 += off(phc0)
    i0 = int(phc0 / T + O) - first
    blk = np.asarray(raw[i0:i0 + int((hi - lo + 10) * 1e6 / T)])
    down = blk[:, 0] == 0xFF
    series[h] = (np.arange(len(blk)) + i0 + first, np.where(down, 0, blk[:, 1:].astype(np.int64).sum(1)), down)


def tr(rid):                                     # round id -> ms from the burst's start, the runs' own mapping
    phc = (np.asarray(rid, np.float64) - O) * T
    return (phc - off(phc) - start) / 1e6 - on


rid, _, down = series[victim]
k = np.flatnonzero(down & (tr(rid) > -1))
end_here = tr(rid[k[np.flatnonzero(np.diff(np.r_[k, 1 << 62]) > 1)[0]]] + 1)    # the end of the outage around the burst
shift = (dur + r["synsus_out_past"]) - end_here
print("Synsus shift %+.3f ms (outage end here %+.3f, table %+.3f)" % (shift, end_here, dur + r["synsus_out_past"]))
nb = int((hi - lo) / a.bin_ms)
edges = lo + a.bin_ms * np.arange(nb + 1)
synsus_bins = {}
for h in H:
    rid, seen, _ = series[h]
    t = tr(rid) + shift
    synsus_bins[h] = np.histogram(t, edges, weights=seen)[0] / a.bin_ms * 1000 * CMDS / 1e6
log = np.max(np.vstack(list(synsus_bins.values())), axis=0)

# Synsus's victim's events
ev_synsus = []
for line in open(os.path.join(sd, victim + "_synsusd.log")):
    m = re.match(r"event: (HALT|JOIN) reason \d+ round (\d+)", line)
    if m:
        t = float(tr(int(m.group(2)))) + shift
        if lo <= t <= hi:
            ev_synsus.append((t, m.group(1)))

# Waverunner: the client's commits and the control-plane events of every node
# a whole number of the file's bins (0.25 of 0.1-ms bins alternated 2 and 3 of them: a sawtooth of +-20 %)
fb = runs.tl_bin_ms(os.path.join(wd, "%s_50.tl" % H[0]))
wb = fb * max(1, round((a.wvr_bin_ms or a.bin_ms) / fb))
woff = a.wvr_offsets or (os.path.join(wd, "offsets.log") if os.path.exists(os.path.join(wd, "offsets.log")) else None)
wn = c.wvr_node(wd, H[0], 50, woff, res_ms=wb)
cols = wn["cols"]["own_committed"]
wt = np.arange(int(np.floor((on + lo) / wb)), int(np.ceil((on + hi) / wb)) + 1)        # trace bins of wb ms
wy = np.array([cols.get(i, np.nan) for i in wt]) / wb * 1000 * CMDS / 1e6
print("Waverunner: %g-ms bins, offsets %s" % (wb, woff or "the run's own"))
ev_wvr = []
for h in H:
    for t, l in (wn if h == H[0] else c.wvr_node(wd, h, 50, woff, timeline=False))["events"]:
        if on + lo <= t <= on + hi:
            w = l.split()
            kv = dict(x.split("=", 1) for x in w[1:] if "=" in x)
            if w[0] == "hw_off" and kv.get("role") == "leader":
                ev_wvr.append((t - on, "leader's hardware halts (%s)" % kv.get("why")))
            elif w[0] == "leader" and kv.get("fpga") == "0":
                ev_wvr.append((t - on, "software leader elected"))
            elif w[0] == "hw_on" and kv.get("as") == "leader":
                ev_wvr.append((t - on, "hardware leader back"))
for t, l in sorted(ev_synsus):
    print("Synsus  %+6.2f  %s" % (t, l))
for t, l in sorted(ev_wvr):
    print("WVR  %+6.2f  %s" % (t, l))
print("burst %.2f ms into -%s; Waverunner %s" % (dur, victim[-2:], r["wvr_role"]))

fig, ax = fs.figure("e14h_burst")
for b in c.trace_bursts(sd):
    if b[1] > on + lo and b[0] < on + hi:
        ax.axvspan(b[0] - on, b[1] - on, color=fs.INK_MUTED, alpha=0.18 if abs(b[0] - on) < 1e-3 else 0.08, lw=0, zorder=0)
SC, WC = fs.SYSTEMS["Synsus"]["color"], fs.SYSTEMS["Waverunner"]["color"]
ax.plot((wt + 0.5) * wb - on, wy, color=WC, lw=0.9, label="Waverunner", zorder=2)   # bins at their middles
# 2026-11-23 (the author): the victim replica's own line dropped; its tries stay as the marks above Synsus's line
ax.plot(edges[:-1] + a.bin_ms / 2, log, color=SC, lw=0.9, label="Synsus", zorder=4)
# marks: Synsus's tries above its line, Waverunner's events above its own
joins = [t for t, l in ev_synsus if l == "JOIN"]
for t in joins:
    ok = not any(l == "HALT" and abs(u - t) < 0.02 for u, l in ev_synsus)
    ax.plot(t, 262, marker="v" if ok else "x", ms=3 if ok else 2.6, mew=0.7, color=SC, zorder=5, clip_on=False)
# 2026-11-23 (the author): Waverunner's events are not marked in the figure (were circled numbers 1-3, then named
# lines); the text gives their times, printed above as "WVR ..." lines.
ax.set_xlim(lo, hi)
ax.set_ylim(0, 300)
ax.set_xlabel("Time from the burst's start (ms)")
ax.set_ylabel("Throughput (Mops/s)")
h, l = ax.get_legend_handles_labels()
# above the axes since 2026-11-23 (the author; was inside, between the two systems' lines), two columns
fs.in_legend(ax, h[::-1], l[::-1], ncol=1, loc="center right", bbox_to_anchor=(1.0, 0.45))   # one column, right of the burst, between the lines (2026-11-28, the author)
name = a.name or "e14h_burst_" + a.kind
fs.save(fig, out, name)
print("wrote", os.path.join(out, name + ".png"))
