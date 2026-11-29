"""e14_common.py - E14's loaders (2026-10-25): one replayed incast trace, each system's per-replica timeline moved onto
the trace's time, the latency histograms. Used by e14_1h.py (every burst
of the 1-h runs) and the 1-h runs' plots, e14_mu.py and ptp_incast.py.

Trace time: every run replays the same trace from its senders' start (`started at PHC S` in meta.txt, the senders' RDMA
PTP domain), so burst k is at the same offset in every run. A system's own clock is its cards' PHC (Synsus's PTP domain,
or the Waverunner cards' own ptp4l), which drifts against the RDMA domain by ~1 ppm (2026-10-25: 8.9 ms in 2 h): the
offset card - RDMA is measured on S3, which has a card in each domain, and interpolated linearly in time between
the measurements a run has (meta.txt: `phc_offset_start_card_minus_rdma_ns` before, `phc_offset_synsus_minus_rdma_ns` after;
for runs longer than a few minutes also an OFFSETS file of `unix_s offset_ns bracket_ns` lines sampled during it).
"""
import glob, os, re
import numpy as np
import pandas as pd
import runs


def newest(out, pattern):
    ds = sorted(glob.glob(os.path.join(out, "2026*_" + pattern)))
    return ds[-1] if ds else None


def meta(d):
    return open(os.path.join(d, "meta.txt")).read()


def trace_start(d):
    return int(re.search(r"started at PHC (\d+)", meta(d)).group(1))


def trace_bursts(d, ports=False):
    """array of (on_ms, off_ms) in trace time, from the run's own copy of the trace; with PORTS also each burst's
    destination (the fourth column of xt_trace.py --ports, an index into the run's --dst-mac list; 0 without it)"""
    b = np.loadtxt(os.path.join(d, "xt_trace.txt"), comments="#", dtype=np.int64, ndmin=2)
    on_off = np.c_[b[:, 0], b[:, 0] + b[:, 1]] / 1e6
    if not ports:
        return on_off
    return on_off, (b[:, 3] if b.shape[1] > 3 else np.zeros(len(b), np.int64))


class Offset:
    """card PHC - RDMA PHC (ns) as a function of the RDMA PHC (ns), from the measurements during the run"""

    def __init__(self, d, offsets_file=None):
        mt = meta(d)
        start = trace_start(d)
        t, o = [], []
        secs = float(re.search(r"^command\s+(?:sweep\.sh \S+ |raft_sweep\.sh \S+ \S+ [\d.]+:)(\d+)", mt, re.M).group(1))
        m0 = re.search(r"phc_offset_start_card_minus_rdma_ns (-?\d+)", mt)
        m1 = re.search(r"phc_offset_synsus_minus_rdma_ns (-?\d+)", mt)
        if offsets_file and os.path.exists(offsets_file):
            # sampled every 2 min by the night's script, unix seconds; the RDMA PHC runs ~0.6 s behind unix time on S3,
            # which at ~1 ppm is a ns: unix seconds stand for the PHC
            for line in open(offsets_file):
                w = line.split()
                if len(w) >= 2 and w[1].lstrip("-").isdigit() and abs(int(w[1])) > 1e6:
                    t.append(int(w[0]) * 1e9)
                    o.append(int(w[1]))
        if not t:      # the run's own: before (Waverunner) at the trace's start, after at its end
            if m0:
                t.append(start)
                o.append(int(m0.group(1)))
            if m1:
                t.append(start + secs * 1e9)
                o.append(int(m1.group(1)))
        t, o = np.array(t, float), np.array(o, float)
        # only the samples within the run (+ 3 min after it): a flash between runs resets the card's PHC, and a sample
        # just before the start can predate a PTP domain's convergence (2026-10-26: 1.4 ms and 22 ms steps right after
        # ptp4l started); before the first sample the first segment's slope extrapolates
        k = (t > start - 10e9) & (t < start + (secs + 180) * 1e9)
        t, o = t[k], o[k]
        i = np.argsort(t)
        self.t, self.o = t[i], o[i]
        self.start, self.n = start, len(t)
        # the drift is not constant (2026-10-25: 1.3 ppm right after the RDMA domain's ptp4l started, 0.6 ppm an hour
        # later): piecewise linear between the samples, the end segments' slopes beyond them
        self.a = (self.o[-1] - self.o[0]) / (self.t[-1] - self.t[0]) if self.n >= 2 else 0.0
        self.resid = 0.0

    def __call__(self, rdma_ns):
        x = np.asarray(rdma_ns, float)
        if self.n < 2:
            return np.full(x.shape, self.o[0]) if x.shape else self.o[0]
        y = np.interp(x, self.t, self.o)
        s0 = (self.o[1] - self.o[0]) / (self.t[1] - self.t[0])
        s1 = (self.o[-1] - self.o[-2]) / (self.t[-1] - self.t[-2])
        y = np.where(x < self.t[0], self.o[0] + s0 * (x - self.t[0]), y)
        return np.where(x > self.t[-1], self.o[-1] + s1 * (x - self.t[-1]), y)


def synsus_node(d, host, load, offsets_file=None, chunk=20_000_000):
    """HOST's --series of a Synsus run, onto trace time:
         bins  requests committed (all nodes') per trace ms, NaN before the series starts
         out   (start_ms, end_ms) of every run of rounds without a record at HOST (it was out), round precision
         T, halts"""
    txt = open(os.path.join(d, "%s_%d.log" % (host, load))).read()
    first, rounds, stride, T, O = map(int, re.search(
        r"SERIES file=\S+ first_round=(\d+) rounds=(\d+) stride=(\d+) round_ns=(\d+) round_offset=(\d+)", txt).groups())
    halts = int(re.search(r"ev_halt=(\d+)", txt).group(1))
    off = Offset(d, offsets_file)
    start = trace_start(d)
    raw = np.memmap(os.path.join(d, host + "_series.bin"), dtype=np.uint8, mode="r", shape=(rounds, stride))

    def tms(r):                    # trace ms of round index r: card PHC -> RDMA PHC (offset at that time) -> trace
        phc = (np.asarray(r, np.float64) + first - O) * T
        return (phc - off(phc) - start) / 1e6

    n = int(tms(rounds - 1)) + 2
    bins = np.zeros(n)
    outs, was_down, down_from = [], False, 0
    for c0 in range(0, rounds, chunk):
        blk = np.asarray(raw[c0:c0 + chunk])
        down = blk[:, 0] == 0xFF
        seen = np.where(down, 0, blk[:, 1:].astype(np.int64).sum(1))
        t = tms(np.arange(c0, c0 + len(blk)))
        ok = t >= 0
        ti = t[ok].astype(np.int64)
        if len(ti):
            bins[:ti.max() + 1] += np.bincount(ti, weights=seen[ok])
        e = np.flatnonzero(np.diff(np.r_[int(was_down), down.astype(np.int8)]))     # transitions, chunk-relative
        for i in e:
            if not was_down:
                down_from, was_down = c0 + i, True
            else:
                outs.append((down_from, c0 + i))
                was_down = False
    if was_down:
        outs.append((down_from, rounds))
    lo = int(np.ceil(max(tms(0), 0)))
    bins[:lo] = np.nan
    o = np.array(outs, float).reshape(-1, 2)
    return dict(bins=bins, out=np.c_[tms(o[:, 0]), tms(o[:, 1])] if len(o) else o, T=T, halts=halts, offset=off)


def wvr_node(d, host, load, offsets_file=None, res_ms=1.0, timeline=True):
    """HOST's timeline of a Waverunner run (raft_sweep's .tl) and its events, onto trace time:
         cols   DataFrame indexed by trace bin (RES_MS wide: index i = [i, i+1) x RES_MS ms of the trace): own_committed,
                log_applied, own_lat_max_us, own_lat_mean_us, ... (the file's bins, 100 us since 2026-11-03, re-binned)
         roles  [(trace_ms, 'leader' | 'follower' | 'off')]: the replica's hardware role from its events
         events [(trace_ms, line)]
       timeline=False: cols None, the events only (a 1-h .tl at 100 us is 1.3 GB of text)"""
    ev = open(os.path.join(d, "%s_%d.events" % (host, load))).read()
    sched = int(re.search(r"schedule (\d+) \.\.", ev).group(1))
    off = Offset(d, offsets_file)
    start = trace_start(d)
    tl = None
    if timeline:
        tl = runs.wvr_tl(os.path.join(d, "%s_%d.tl" % (host, load)))
        if tl.attrs["bin_ms"] > res_ms * 1.0001:
            raise SystemExit("%s: its .tl has %g-ms bins, coarser than %g" % (d, tl.attrs["bin_ms"], res_ms))
        phc = sched + tl["t_ms"].to_numpy(float) * 1e6
        tl = runs.tl_rebin(tl, np.floor((phc - off(phc) - start) / 1e6 / res_ms).astype(np.int64))
    roles, events = [], []
    for m in re.finditer(r"^EV (\d+) \S+ (.*)$", ev, re.M):
        p = int(m.group(1))
        t = (p - off(p) - start) / 1e6
        events.append((t, m.group(2)))
        r = re.match(r"hw_on as=(\w+)", m.group(2))
        if r:
            roles.append((t, r.group(1)))
        elif m.group(2).startswith("hw_off"):
            roles.append((t, "off"))
    return dict(cols=tl, roles=roles, events=events, offset=off)


def role_at(roles, t_ms):
    """the role in effect at each of T_MS (array) from wvr_node's roles"""
    if not roles:
        return np.array(["?"] * len(t_ms))
    rt = np.array([r[0] for r in roles])
    rr = np.array([r[1] for r in roles])
    i = np.searchsorted(rt, t_ms, side="right") - 1
    return np.where(i >= 0, rr[np.clip(i, 0, None)], "start")


def hist(d, hosts, load):
    """merged latency histogram of HOSTS: (lo_ns array, counts array), the overflow bins folded in"""
    bins = {}
    for h in hosts:
        f = os.path.join(d, "%s_%d.hist" % (h, load))
        if not os.path.exists(f):
            continue
        for line in open(f):
            if line.startswith("# over"):
                w = line.split()
                if int(w[2]):
                    bins[int(w[4])] = bins.get(int(w[4]), 0) + int(w[2])
                continue
            if line.startswith("#") or not line.strip():
                continue
            lo, n = line.split()
            bins[int(lo)] = bins.get(int(lo), 0) + int(n)
    if not bins:
        return None
    k = np.array(sorted(bins))
    return k, np.array([bins[x] for x in k])


def hist_ccdf(d, hosts, load):
    h = hist(d, hosts, load)
    if h is None:
        return None
    k, n = h
    c = np.cumsum(n)
    return (k + 5) / 1e3, 1.0 - c / c[-1] + 1e-12


def pct(xy, p):
    x, y = xy
    return x[np.argmax(y <= 1 - p)] if (y <= 1 - p).any() else x[-1]
