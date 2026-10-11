#!/usr/bin/env python3
"""e5_plot.py - E5, failures: committed throughput through one failure, with
the moments that matter marked on it.

  e5_plot.py [TAG ...]            the newest run of each tag (crash2, crash1_2, watchdog2,
                                  leave2, clock2, link2) in results/e5_failures/
  e5_plot.py --run DIR            one run directory

One figure per run, results/e5_failures/e5_<tag>.{pdf,png}. x: time from the
injection (PHC time: round ids x round length, the same clock on every node and
in ssrd's log stamps, so no host clock enters); y: the requests committed per
second as each node's application receives them (the bench's --series: per round,
the commit set and every node's committed count). A survivor's line is the
cluster's throughput; the victim's drops to zero while it is out.

The marked points come from the records and the logs, all in rounds:
  injection         faults.py read the victim's PHC right before acting
  HALT / LEAVE      the victim's (or a survivor's) record of it
  survivors drop    the first round a survivor commits without the victim
  ready             the victim's ssrd: link up and PTP stable again
  coordinator       ssrd's coordinator acts (bring back / restart), all Prepare
                    replies in, Start sent (its log, stamped from the PHC)
  new run           E: the new configuration's first round (E-1 is the
                    activation's quiet round: no commit anywhere)
  back              the victim's first commit
If the whole sequence fits in 50 ms the figure has one panel; otherwise three:
the run, the fault, the rejoin.
"""
import argparse
import os
import re
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import figstyle as fs  # noqa: E402
from runs import RESULTS  # noqa: E402

RESULTS = os.path.join(RESULTS, "e5_failures")
DEFAULT_TAGS = ["crash2", "crash1_2", "watchdog2", "leave2", "clock2"]
TITLES = {
    "crash": "NIC crash",
    "watchdog": "host / ssrd crash (watchdog)",
    "link": "link down",
    "leave": "planned leave and rejoin",
    "clock": "clock step (PHC +1 us)",
}

def newest(tag):
    runs = sorted(d for d in os.listdir(RESULTS) if d.endswith("_" + tag) and os.path.isdir(os.path.join(RESULTS, d)))
    runs = [r for r in runs if os.path.exists(os.path.join(RESULTS, r, "timeline.txt"))]
    if not runs:
        sys.exit(f"no run tagged {tag} with a timeline in {RESULTS}")
    return os.path.join(RESULTS, runs[-1])


def load(run):
    tl = dict(line.split(None, 1) for line in open(os.path.join(run, "timeline.txt")).read().splitlines())
    hosts = re.search(r"^nodes\s+(.*)$", open(os.path.join(run, "meta.txt")).read(), re.M).group(1).split()
    r = dict(run=run, scenario=tl["scenario"], victims=[int(v) for v in tl["victims"].split()],
             inject=int(tl["inject_round"]), repair=int(tl["repair_round"]), round_ns=int(tl["round_ns"]),
             hosts=hosts, nodes={})
    for i, h in enumerate(hosts):
        log = open(os.path.join(run, h + ".log")).read()
        m = re.search(r"SERIES file=\S+ first_round=(\d+) rounds=(\d+) stride=(\d+)", log)
        raw = np.fromfile(os.path.join(run, h + "_series.bin"), dtype=np.uint8).reshape(-1, int(m.group(3)))
        committed = raw[:, 0] != 0xFF
        counts = np.where(committed[:, None], raw[:, 1:], 0).astype(np.int64)
        events = [(k, int(rr)) for k, rr in re.findall(r"^EVENT t=\S+ (\w+) reason \d+ round (\d+)", log, re.M)]
        node = int(re.search(r"^SUMMARY node=(\d+)", log, re.M).group(1))
        r["nodes"][node] = dict(host=h, first=int(m.group(1)), set=raw[:, 0], committed=committed,
                                total=counts.sum(axis=1), events=events,
                                ssrd=open(os.path.join(run, h + "_ssrd.log")).read())
    return r


def stamp(text, pattern):
    """The rounds of ssrd's log lines matching pattern (they end in "(round N)")."""
    return [int(x) for x in re.findall(pattern + r"[^\n]*\(round (\d+)\)", text)]


def zero(r):
    """The fault's round, from the most exact source there is: the armed REBOOT
    and the kill stamp it themselves; a leave is ssrd's Hold (stamped as it is
    handled); a PHC step is the time-fault HALT record (the core sees the step
    within a round, earlier than any host-side stamp can say when phc_ctl ran)."""
    v = r["victims"][0]
    n = r["nodes"][v]
    if r["scenario"] == "leave":
        held = [x for x in stamp(n["ssrd"], r"held: kept out") if x >= r["inject"] - 125000]
        return held[0] if held else r["inject"]
    if r["scenario"] == "clock":
        tf = [rr for k, rr in n["events"] if k == "HALT" and rr >= r["inject"] - 125000]
        return tf[0] if tf else r["inject"]
    return r["inject"]


def repair_round(r):
    v = r["victims"][0]
    n = r["nodes"][v]
    if r["scenario"] == "leave":
        x = [y for y in stamp(n["ssrd"], r"released: may rejoin") if y > r["inject"]]
        return x[0] if x else r["repair"]
    if r["scenario"] == "watchdog":
        x = [y for y in stamp(n["ssrd"], r"ssrd: up") if y > r["inject"]]
        return x[0] if x else r["repair"]
    return r["repair"]


def key_points(r):
    """(round relative to the fault, key, text) of the moments that matter; the
    key names the kind of moment (fault, record, drop, survivor_halt, repair,
    ready, refused, act, prepared, start, E), the same in every run of a
    scenario, for e5_paper.py's tables. Coordinator sequences other than the
    last get their keys suffixed with their index."""
    r["inject"] = zero(r)
    r["repair"] = repair_round(r)
    inj, vic = r["inject"], r["victims"]
    vmask = sum(1 << v for v in vic)
    surv = [k for k in r["nodes"] if k not in vic]
    pts = []
    what = {"crash": "NIC crash" if len(vic) == 1 else f"NICs of nodes {', '.join(map(str, vic))} crash",
            "watchdog": "ssrd killed (no more watchdog kicks)", "link": "SSR link down",
            "leave": "leave requested (ssrctl leave: Hold + Stop)",
            "clock": "PHC stepped +1 us: the core sees the step, time fault"}[r["scenario"]]
    pts.append((0, "fault", what + (f" (node {vic[0]})" if len(vic) == 1 else "")))
    # the victim's own record of it
    for v in vic:
        if r["scenario"] == "clock":
            break               # the HALT is the zero itself
        for k, rr in r["nodes"][v]["events"]:
            if rr >= inj - 2 and k in ("HALT", "LEAVE"):
                why = {"HALT": "halts", "LEAVE": "leaves at a round boundary"}[k]
                if r["scenario"] == "clock" and k == "HALT":
                    why = "halts: time fault"
                if r["scenario"] == "watchdog":
                    why = "watchdog: leaves at a round boundary"
                pts.append((rr - inj, "record", f"node {v} {why}"))
                break
    # the survivors drop the victim(s), or halt themselves
    for s in surv:
        n = r["nodes"][s]
        i0 = max(0, inj - n["first"])
        halts = [rr for k, rr in n["events"] if k == "HALT" and rr >= inj]
        if halts:
            pts.append((halts[0] - inj, "survivor_halt", f"node {s} halts: no quorum left"))
            continue
        sets = n["set"][i0:]
        idx = np.nonzero((sets != 0xFF) & ((sets & vmask) == 0))[0]
        if len(idx):
            pts.append((int(idx[0]) + i0 + n["first"] - inj, "drop", "survivors commit without it (dataplane)"))
        break
    if r["repair"]:
        pts.append((r["repair"] - inj, "repair", {"watchdog": "ssrd restarted (its ptp4l with it)", "link": "SSR link up",
                                        "leave": "rejoin requested (ssrctl rejoin: Hold off)"}.get(r["scenario"], "repair")))
    # the new run the victim came back in: its last JOIN
    E = max((rr for v in vic for k, rr in r["nodes"][v]["events"] if k == "JOIN" and rr > inj), default=None)
    for v in vic:
        ready = [int(x) for x in re.findall(r"^ready: yes \(round (\d+)\)", r["nodes"][v]["ssrd"], re.M) if int(x) > inj]
        if ready and E and ready[-1] < E and r["scenario"] != "crash":
            pts.append((ready[-1] - inj, "ready", f"node {v} ready again (link up, PTP stable)"))
            break
    # an attempt the recovery rule refused (a round a node may have voted on
    # without a record, too few others to speak for it): placed at its Prepare
    for m in re.finditer(r"coordinator: run (0x[0-9a-f]+) prepared on every member \(round (\d+)[^\n]*\n"
                         r"coordinator: round (\d+): only (0x[0-9a-f]+) can speak for it \((0x[0-9a-f]+) may have voted",
                         "\n".join(n["ssrd"] for n in r["nodes"].values())):
        if int(m.group(2)) > inj:
            who = ", ".join(str(k) for k in range(8) if int(m.group(5), 16) >> k & 1)
            pts.append((int(m.group(2)) - inj, "refused", f"no decision: node {who} may have voted on round "
                        f"{int(m.group(3)) - inj:+d} without a record; stays down"))
    # every coordinator sequence after the fault whose run became active
    # (a JOIN at its E on some node): acted, all prepared, Start sent, E
    coord = "\n".join(n["ssrd"] for n in r["nodes"].values())
    joins = {rr for n in r["nodes"].values() for k, rr in n["events"] if k == "JOIN" and rr > inj}
    acts = sorted((int(x), t, m) for t, m, x in re.findall(
        r"coordinator: (bringing back|no node running; restarting) (0x[0-9a-f]+)[^\n]*\(round (\d+)\)", coord))
    seqs = [m for m in re.finditer(r"coordinator: run (0x[0-9a-f]+) membership (0x[0-9a-f]+) at round (\d+), (\d+) decisions "
                                   r"\((\d+) new\); Start sent \(round (\d+)\)", coord)
            if int(m.group(3)) in joins and int(m.group(6)) >= inj]
    for si, m in enumerate(seqs):
        run, members, e, nnew, sent = m.group(1), int(m.group(2), 16), int(m.group(3)), int(m.group(5)), int(m.group(6))
        sfx = "" if si == len(seqs) - 1 else "_%d" % si
        who = ", ".join(str(k) for k in range(8) if members >> k & 1)
        prep = re.search(rf"coordinator: run {run} prepared on every member \(round (\d+)[;)]", coord)
        before = [x for x in acts if x[0] <= (int(prep.group(1)) if prep else sent)]
        if before:
            rr, t, nodes = before[-1]
            joiners = ", ".join(str(k) for k in range(8) if int(nodes, 16) >> k & 1)
            pts.append((rr - inj, "act" + sfx, f"control plane: coordinator restarts the cluster with nodes {joiners}" if t.startswith("no node")
                        else f"control plane: coordinator brings node(s) {joiners} back"))
        if prep:
            pts.append((int(prep.group(1)) - inj, "prepared" + sfx, f"Prepare done on {who}" + (f", {nnew} decision(s) made" if nnew else "")))
        pts.append((sent - inj, "start" + sfx, f"Start sent ({run}): new configuration from round E"))
        pts.append((e - inj, "E" + sfx, f"new configuration {{{who}}} in effect (E; E-1 has no commit)"))
    return sorted(pts), E


def throughput(n, lo, hi, bucket, round_ns):
    """Requests/s committed at node n, in buckets of `bucket` rounds over [lo, hi) (absolute rounds)."""
    xs, ys = [], []
    for b in range(lo, hi, bucket):
        i, j = b - n["first"], b + bucket - n["first"]
        if j <= 0 or i >= len(n["total"]):
            ys.append(np.nan)
        else:
            ys.append(n["total"][max(i, 0):j].sum() / (bucket * round_ns * 1e-9))
        xs.append(b + bucket / 2)
    return np.array(xs), np.array(ys)


def panel(ax, r, lo, hi, pts, numbered):
    inj, rn = r["inject"], r["round_ns"]
    bucket = max(5, (hi - lo) // 250)     # at least 5 rounds: one round's count is mostly Poisson noise
    unit, scale = ("ms", 1e-6) if (hi - lo) * rn < 2e9 else ("s", 1e-9)
    styles = {}
    for k, n in sorted(r["nodes"].items()):
        victim = k in r["victims"]
        xs, ys = throughput(n, lo, hi, bucket, rn)
        vi = r["victims"].index(k) if victim else 0
        st = dict(color=[fs.SLOTS[1], fs.SLOTS[3]][vi % 2] if victim else fs.SLOTS[0],
                  linestyle=["--", "-."][vi % 2] if victim else "-",
                  linewidth=0.9, alpha=1.0 if (victim or k == min(r["nodes"])) else 0.55)
        ax.plot((xs - inj) * rn * scale, ys / 1e6, **st,
                label=f"node {k} ({'victim' if victim else 'survivor'})")
        styles[k] = st
    ax.set_xlim((lo - inj) * rn * scale, (hi - inj) * rn * scale)
    ymax = max(ax.get_ylim()[1], 1)
    ax.set_ylim(0, ymax * 1.28)
    placed = []
    for i, (rr, _, text) in enumerate(pts):
        if not (lo <= rr + inj <= hi):
            continue
        x = rr * rn * scale
        ax.axvline(x, color=fs.INK_MUTED, linewidth=0.5, linestyle=":")
        # stagger numbers that would overlap
        level = sum(1 for px in placed if abs(px - x) < (hi - lo) * rn * scale * 0.035)
        placed.append(x)
        ax.annotate(str(numbered[i]), (x, ymax * (1.18 - 0.11 * (level % 3))), ha="center", va="center", fontsize=6,
                    color="white", bbox=dict(boxstyle="circle,pad=0.15", fc=fs.INK, ec="none"))
    ax.set_xlabel(f"time from the fault ({unit})")
    return bucket * rn


def plot(run):
    r = load(run)
    pts, E = key_points(r)
    numbered = list(range(1, len(pts) + 1))
    inj = r["inject"]
    last = max(p[0] for p in pts)
    rn = r["round_ns"]
    span_ns = last * rn
    tag = os.path.basename(run).split("_", 2)[2]
    if span_ns <= 50e6:
        fig, ax = fs.figure("e5", 1, 1)
        axes = [ax]
        pad = max(int(2e6 / rn), last // 6)
        b = panel(ax, r, inj - pad, inj + last + pad, pts, numbered)
        ax.set_title(f"bucket {b / 1e3:.0f} us", fontsize=6, loc="right")
    else:
        fig, axes = fs.figure("e5_wide", 1, 3, gridspec_kw=dict(width_ratios=[1.3, 1, 1]))
        # the fault: what happens within 200 ms of it; the rejoin: the last
        # coordinator sequence (from its "coordinator" point to E). Points in
        # between (ssrd restarted, ready again) are in the overview only.
        early = [p for p in pts if p[0] * rn <= 200e6]
        start = max(i for i, p in enumerate(pts) if p[1].startswith("act"))
        late = pts[start:]
        pad_all = max(last // 8, int(0.3e9 / rn))
        b0 = panel(axes[0], r, inj - pad_all, inj + last + pad_all, pts, numbered)
        e_hi = max(p[0] for p in early)
        pad = max(int(1e6 / rn), e_hi // 4)
        b1 = panel(axes[1], r, inj - pad, inj + e_hi + 2 * pad, pts, numbered)
        l_lo, l_hi = min(p[0] for p in late), max(p[0] for p in late)
        pad = max(int(2e6 / rn), (l_hi - l_lo) // 6)
        b2 = panel(axes[2], r, inj + l_lo - pad, inj + l_hi + pad, pts, numbered)
        for ax, t, b in zip(axes, ["the whole failure", "the fault", "the rejoin"], [b0, b1, b2]):
            ax.set_title(f"{t} (bucket {b / 1e3:.0f} us)", fontsize=7)
    axes[0].set_ylabel("committed (M requests/s)")
    handles, labels = axes[0].get_legend_handles_labels()
    fig.legend(handles, labels, loc="upper center", bbox_to_anchor=(0.5, 0.955), ncol=3, fontsize=6, frameon=False,
               handlelength=2.2, columnspacing=1.5)
    key = [f"({n})  {p[0] * rn / 1e6:+9.3f} ms   {p[2]}" for n, p in zip(numbered, pts)]
    fig.suptitle(f"{TITLES.get(r['scenario'], r['scenario'])} on node(s) {', '.join(map(str, r['victims']))}, "
                 f"50 % load, {rn / 1e3:.0f} us rounds", fontsize=8)
    # the key under the axes, one line a point: the figure grows by its height
    w, h = fig.get_size_inches()
    key_h = 0.12 * len(key) + 0.1
    fig.set_size_inches(w, h + key_h)
    fig.text(0.02, 0.01, "\n".join(key), fontsize=6, family="monospace", va="bottom", linespacing=1.35)
    fs.save(fig, RESULTS, f"e5_{tag}", rect=(0, key_h / (h + key_h), 1, 0.91))
    print(f"e5_{tag}:\n  " + "\n  ".join(key))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("tags", nargs="*", default=DEFAULT_TAGS)
    ap.add_argument("--run", action="append", default=[])
    a = ap.parse_args()
    for run in a.run or [newest(t) for t in a.tags]:
        plot(run)


if __name__ == "__main__":
    main()
