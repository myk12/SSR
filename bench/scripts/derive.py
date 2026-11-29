#!/usr/bin/env python3
"""derive.py - control/synsusd.cpp's derive_round, offline: the round's instants and
the most fragments a round can carry, for choosing frags_per_round in synsus.cfg.

    derive.py ROUND_NS PROP_NS [--ctrl-prop NS] [--depth D] [--ctrl-offset NS|scan]
              [--page 1024] [--nodes 3]

Mirrors derive_round (keep the two together): frame and control-frame wire time,
the control frame at x = --ctrl-offset (default the settle, the round's start;
docs/pipeline.md "The control-frame offset x"), the deadline, the skew gap, the
pace period (start to start, N-1 frames x 1.02), the cutoff (the earliest of the
arrival bound D x round + (x - settle) - frame - prop - guard - settle, round -
frame, and round + x - (prop - ctrl_prop)), the pre-window before the control
frame (x mid-round), and the starts of f fragments with the core clock's spread
spectrum (x 1.005) and 20 ns of ToD wander. Prints the derived numbers, the
largest frags_per_round that fits and the decision instant of a round (D x round
+ deadline + the evaluation settle, from the round's start). --ctrl-offset scan
prints one line per x in steps of 100 ns.
"""
import argparse, math

ap = argparse.ArgumentParser()
ap.add_argument("round_ns", type=int)
ap.add_argument("prop_ns", type=int)
ap.add_argument("--ctrl-prop", type=int, default=None)
ap.add_argument("--depth", type=int, default=1)
ap.add_argument("--ctrl-offset", default=None)
ap.add_argument("--guard", type=int, default=50)
ap.add_argument("--page", type=int, default=1024)
ap.add_argument("--nodes", type=int, default=3)
ap.add_argument("--settle", type=int, default=32)       # BUILD: the tracker's settle
ap.add_argument("--eval-settle", type=int, default=8)   # BUILD: cycles
a = ap.parse_args()

clk, rate, N, T, D = 250, 100, a.nodes, a.round_ns, a.depth
prop = a.prop_ns
ctrl_prop = a.ctrl_prop if a.ctrl_prop is not None else prop
wire_bits, ctrl_bits = (a.page + 24) * 8, 64 * 8
frame_ns, ctrl_ns = -(-wire_bits // rate), -(-ctrl_bits // rate)
cycles = lambda ns: -(-ns * clk // 1000)
pay_gap = cycles(2 * a.guard + ctrl_ns)
pace = math.ceil(wire_bits * (N - 1) / rate * clk / 1000.0 * 1.02)
period_ns = pace * 1000 // clk
SSC, WANDER, PRE_FIRST = 0.005, 20, 24
cmds = (a.page - 64) // 64


def derive(x):
    deadline = x + a.guard + ctrl_prop + (N - 1) * ctrl_ns + a.settle
    ok_ctrl = deadline + a.eval_settle * 1000 // clk + 100 < T
    cutoff = min(D * T + (x - a.settle) - frame_ns - prop - a.guard - a.settle, T - frame_ns, T + x - (prop - ctrl_prop))
    pre_end = 0
    if x > a.settle:
        pre_end = min(x - (prop - ctrl_prop), x - frame_ns - 16)
        if pre_end < PRE_FIRST + period_ns:
            pre_end = 0
    n_pre = max(0, math.floor((pre_end - PRE_FIRST - WANDER) / (period_ns * (1 + SSC))) + 1) if pre_end else 0
    first = x + 2 * 1000 // clk + (pay_gap + 1) * 1000 // clk
    last = lambda f: x + 2 * 1000 // clk + math.ceil((pay_gap + 1 + (f - 1) * pace) * 1000.0 / clk * (1 + SSC)) + WANDER
    post = 0
    while last(post + 1) <= cutoff:
        post += 1
    decide = D * T + deadline + a.eval_settle * 1000 // clk
    return dict(x=x, deadline=deadline, ok=ok_ctrl, cutoff=cutoff, pre_end=pre_end, n_pre=n_pre, first=first,
                post=post, frags=n_pre + post, decide=decide)


def show(r):
    f = r["frags"]
    print(f"round {T} depth {D} x {r['x']}: frame {frame_ns} ns, pace {pace} cycles ({period_ns} ns), deadline {r['deadline']}"
          f" ({'ok' if r['ok'] else 'NO ROOM: deadline + evaluation past the round'}), payload"
          + (f" [{PRE_FIRST}, {r['pre_end']}) {r['n_pre']} +" if r['pre_end'] else "")
          + f" [{r['first']}, {r['cutoff']}] {r['post']} -> frags_per_round <= {f};"
          f" round R decided at R + {r['decide']} ns"
          + (f"; capacity {f * 1e9 / T:.0f} fragments/s per node = {N * f * cmds * 1e3 / T:.1f} Mops/s of the log" if f else ""))


if a.ctrl_offset == "scan":
    for x in range(a.settle, T, 100):
        r = derive(x)
        if r["ok"] and r["frags"]:
            show(r)
else:
    show(derive(int(a.ctrl_offset) if a.ctrl_offset is not None else a.settle))
