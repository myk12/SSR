#!/usr/bin/env python3
"""xt_trace.py - one incast trace, drawn once, replayed for every system (2026-10-25, the author: the same trace for
Synsus and Waverunner, so the cross traffic is not a variable between them).

    xt_trace.py OUT [--seconds 330] [--seed 7] [--qcap 1999500] [--ports N]

The model is docs/xtraffic.md's (IMC'24, Canel et al., service storage, read off the figures; the same tables as
xtraffic_run.sh): every second draws a burst rate from Fig. 2a, bursts arrive as a Poisson process at that rate (one
that would start inside the previous burst starts at its end), each burst's duration comes from Fig. 2b (1-ms bins:
uniform within the bin drawn), and its queue peak from Fig. 4a as a fraction of the 2-MB queue (--qcap bytes).

--ports N (2026-10-26, the author: the incast into a random one of the replicas' ports, burst by burst) adds a fourth
column, the burst's destination 0..N-1, uniform, from a random stream of its own: the bursts themselves stay the ones
the same seed draws without it.

OUT gets one line a burst, `offset_ns duration_ns peak_bytes [port]` (offset from the trace's start), after a header of
`#` lines with the parameters and the trace's statistics against the tables. xburst --trace replays it: sender A at
its --rate-gbps over each burst's duration, sender B (--trace-peak) the burst's peak_bytes paced over it.
"""
import argparse, math, random

ap = argparse.ArgumentParser()
ap.add_argument("out")
ap.add_argument("--seconds", type=float, default=330, help="the trace's length: a 300-s point + the start-up")
ap.add_argument("--seed", type=int, default=7)
ap.add_argument("--qcap", type=int, default=1999500, help="the queue the peaks are fractions of (apply_qos.py QCAP_BYTES)")
ap.add_argument("--ports", type=int, default=1, help="destinations to draw one from a burst (a fourth column when > 1)")
a = ap.parse_args()

DUR_CDF = [(1, .55), (2, .77), (3, .87), (4, .915), (5, .94), (6, .955), (7, .965), (8, .975), (10, .98), (12, .99),
           (15, .995), (20, 1)]                                                   # Fig. 2b: ms : CDF (1-ms bins)
RATE_CDF = [(2, 0), (4.7, .1), (5.6, .2), (7.4, .4), (8.4, .6), (11.4, .8), (13.7, .85), (16.6, .92), (23.7, .95),
            (28.3, .98), (37, 1)]                                                 # Fig. 2a: bursts/s : CDF
PEAK_CDF = [(.265, 0), (.297, .05), (.36, .1), (.40, .2), (.45, .3), (.47, .4), (.51, .5), (.56, .6), (.61, .7),
            (.67, .8), (.72, .85), (.77, .9), (.87, .95), (.93, .97), (1, 1)]     # Fig. 4a: queue fraction : CDF
rng = random.Random(a.seed)


def draw_lin(cdf):          # linear between the points
    u = rng.random()
    for (x0, p0), (x1, p1) in zip(cdf, cdf[1:]):
        if u <= p1:
            return x0 + (x1 - x0) * ((u - p0) / (p1 - p0) if p1 > p0 else 0)
    return cdf[-1][0]


def draw_dur_ms():          # 1-ms bins: uniform over the bin of the step drawn
    u, lo = rng.random(), 0.5
    for x, p in DUR_CDF:
        if u <= p:
            return lo + rng.random() * (x + 0.5 - lo)
        lo = x + 0.5
    return DUR_CDF[-1][0]


bursts, t, free_at, sec = [], 0.0, 0.0, 0
end = a.seconds * 1e9
while sec * 1e9 < end:
    rate = draw_lin(RATE_CDF)
    t = sec * 1e9
    while True:
        t += -math.log(1 - rng.random()) / rate * 1e9
        if t >= (sec + 1) * 1e9 or t >= end:
            break
        on = max(t, free_at)
        if on >= end:
            break
        d = draw_dur_ms() * 1e6
        bursts.append((int(on), int(d), int(draw_lin(PEAK_CDF) * a.qcap)))
        free_at = on + d
    sec += 1

durs = sorted(b[1] / 1e6 for b in bursts)
peaks = sorted(b[2] / a.qcap for b in bursts)
per_s = [0] * int(math.ceil(a.seconds))
for on, _, _ in bursts:
    per_s[int(on // 1e9)] += 1
frac_le = lambda xs, v: sum(1 for x in xs if x <= v) / len(xs)
q = lambda xs, p: xs[min(len(xs) - 1, int(p * len(xs)))]
with open(a.out, "w") as f:
    f.write("# xt_trace.py: IMC'24 storage incast (docs/xtraffic.md), seed %d, %.0f s, queue %d B\n" % (a.seed, a.seconds, a.qcap))
    f.write("# bursts %d (%.1f a second), on %.2f %% of the time, longest %.1f ms\n" % (
        len(bursts), len(bursts) / a.seconds, 100 * sum(b[1] for b in bursts) / end, durs[-1]))
    f.write("# duration <= 1 / 2 / 10 ms: %.3f / %.3f / %.3f (Fig. 2b: 0.55 / 0.77 / 0.98)\n" % (
        frac_le(durs, 1.5), frac_le(durs, 2.5), frac_le(durs, 10.5)))
    f.write("# bursts a second p10 / p50 / p90: %d / %d / %d (Fig. 2a: 4.7 / 8.4 / ~15)\n" % (
        q(sorted(per_s), .1), q(sorted(per_s), .5), q(sorted(per_s), .9)))
    f.write("# queue peak p10 / p50 / p90: %.2f / %.2f / %.2f of the queue (Fig. 4a: 0.36 / 0.51 / 0.77)\n" % (
        q(peaks, .1), q(peaks, .5), q(peaks, .9)))
    prng = random.Random(a.seed * 1000003 + 17)
    if a.ports > 1:
        f.write("# destination: one of %d ports a burst, uniform (its own stream)\n" % a.ports)
    f.write("# offset_ns duration_ns peak_bytes%s\n" % (" port" if a.ports > 1 else ""))
    for b in bursts:
        f.write(("%d %d %d %d\n" % (b + (prng.randrange(a.ports),))) if a.ports > 1 else ("%d %d %d\n" % b))
print(open(a.out).read().split("# offset_ns")[0], end="")
