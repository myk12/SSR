#!/usr/bin/env python3
"""faults.py - the failure experiments (EVALUATION.md, C6: F1-F6).

synsus-bench runs on every node at a fixed load; at --at seconds one fault is
injected; nothing is done about it by hand (except where the scenario is a
planned leave or a repair - a link brought back, synsusd restarted): synsusd's
coordinator brings the cluster back (docs/recovery.md). What is measured
comes from the record stream, in rounds (round ids are PHC time, the same on
every node, so no host clock enters):

  GAP     rounds a node did not commit, between two commits (the bench's GAP
          lines): on a survivor, what the fault cost the service; on the
          victim, its outage = detection + bring-back + the activation's
          quiet round.
  EVENT   the HALT / LEAVE / JOIN records, with their rounds.
  synsusd    what the coordinators did (bring back, restart, decisions).

Scenarios (N, M: node ids):
  crash N        F1  the NIC stops at once (SYNSUS_IOC_REBOOT: the core stops
                     mid-round and sends nothing more), its synsusd lives on
  crash N,M      F4  two at once: the third loses its quorum and halts;
                     nothing runs, the coordinator restarts through the
                     recovery rule's decisions
  watchdog N     F1w synsusd on N dies (kill -9): nobody kicks the watchdog,
                     the core leaves at a round boundary by itself;
                     synsusd is started again after --out seconds
  link N         F2  N's Synsus port down for --out seconds, then up
  leave N        F3  synsusctl leave N, synsusctl rejoin N after --out seconds
  clock N        F5  N's PHC stepped by --step-ns (phc_ctl adj): the core
                     sees the step as a time fault and halts; ptp4l
                     slews it back, then the coordinator brings it back

  faults.py SCENARIO [--seconds 20] [--at 5] [--out 2] [--load 50] [--step-ns 1000] [--tag TAG]

Writes $SYNSUS_RESULTS/e5_failures/<stamp>_<tag>/ (runs.py): one bench log per host, the
synsusd log lines of the run per host, meta.txt, summary.txt (printed too).
Rule (CLAUDE.md): nothing else may propose on these cards while it runs.
"""
import argparse
import datetime
import os
import re
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent                   # the repository
sys.path.insert(0, str(HERE))
from runs import RESULTS  # noqa: E402
BENCH = ROOT / "bench" / "bin" / "synsus-bench"
SYNSUSD = ROOT / "build" / "control" / "synsusd"
SYNSUSCTL = ROOT / "build" / "control" / "synsusctl"
CFG = Path(os.environ.get("SYNSUS_CFG", ROOT / "bench" / "cfg" / "synsus.cfg"))   # SYNSUS_CFG: another round configuration, as sweep.sh
UAPI = ROOT / "kernel" / "synsus_uapi.h"
LOGDIR = "/var/tmp/$USER/synsus"
DEV = os.environ.get("SYNSUS_DEV", "/dev/synsus0")
ME = socket.gethostname()

ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
ap.add_argument("scenario", choices=["crash", "watchdog", "link", "leave", "clock"])
ap.add_argument("nodes", help="victim node id(s), comma separated")
ap.add_argument("--seconds", type=float, default=20)
ap.add_argument("--at", type=float, default=5, help="seconds into the bench run")
ap.add_argument("--out", type=float, default=2, help="link down / out of the cluster / synsusd dead, seconds")
ap.add_argument("--load", type=float, default=50, help="percent of a node's capacity, Poisson")
ap.add_argument("--step-ns", type=int, default=1000)
ap.add_argument("--tag", default="")
a = ap.parse_args()


def load_cfg(path):
    secs, cur = {}, None
    for line in open(path):
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        m = re.match(r"\[(\w+)\]", line)
        if m:
            cur = secs.setdefault(m.group(1), {})
        elif "=" in line and cur is not None:
            k, v = line.split("=", 1)
            cur[k.strip()] = v.strip()
    return secs


cfg = load_cfg(CFG)
nodes = [dict(id=int(s[4:]), **v) for s, v in sorted(cfg.items()) if s.startswith("node")]
victims = [int(x) for x in a.nodes.split(",")]
round_ns = int(cfg["cluster"]["round_ns"])
frags = int(cfg["cluster"]["frags_per_round"])
cap = frags * 1e9 / round_ns
interval_ns = int(1e9 / (cap * a.load / 100))


def sh(host, cmd, check=True, timeout=120):
    argv = ["bash", "-c", cmd] if host == ME else ["ssh", "-o", "BatchMode=yes", host, cmd]
    cp = subprocess.run(argv, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    if check and cp.returncode:
        raise RuntimeError(f"[{host}] failed ({cp.returncode}): {cmd}\n{cp.stdout}")
    return cp.stdout


def synsusctl(cmd):
    here = next((n for n in nodes if n["host"] == ME), nodes[0])
    return sh(here["host"], f"printf '%s\\nquit\\n' '{cmd}' | sudo -n ip netns exec {here['ctl_netns']} {SYNSUSCTL} --cfg {CFG}",
              check=False)


def ioctl_nr(name):
    t = UAPI.read_text()
    magic = re.search(r"#define SYNSUS_IOC_MAGIC\s+'(.)'", t).group(1)
    nr = re.search(rf"#define {name}\s+_IO\(SYNSUS_IOC_MAGIC,\s*(0x[0-9a-fA-F]+)\)", t).group(1)
    return (ord(magic) << 8) | int(nr, 16)


def counter_names():
    """offset -> name for the counter block (synsus_regs.h, 0x400 + 4 x SYNSUS_COUNTERS_WORDS)."""
    words = int(re.search(r"#define SYNSUS_COUNTERS_WORDS\s+(\d+)", UAPI.read_text()).group(1))
    names = {}
    for m in re.finditer(r"#define SYNSUS_REG_(\w+)\s+(0x[0-9a-fA-F]+)", (ROOT / "kernel" / "synsus_regs.h").read_text()):
        off = int(m.group(2), 16)
        if 0x400 <= off < 0x400 + 4 * words and not re.search(r"_(TS|TOD)", m.group(1)):
            names[off] = m.group(1).lower()
    return words, names


CNT_WORDS, CNT_NAMES = counter_names()


def counters(n):
    """The node's counter block (SYNSUS_IOC_GET_COUNTERS) by name; a _HI word folds into its _LO."""
    nr = (2 << 30) | ((4 * CNT_WORDS) << 16) | (ord("S") << 8) | 0x06
    out = sh(n["host"], "sudo -n python3 -c 'import os,fcntl,struct; b=bytearray(%d); fcntl.ioctl(os.open(\"%s\", os.O_RDWR), %d, b); "
                        "print(*struct.unpack(\"<%dI\", b))'" % (4 * CNT_WORDS, DEV, nr, CNT_WORDS))
    w = [int(x) for x in out.split()]
    c = {}
    for off, name in CNT_NAMES.items():
        v = w[(off - 0x400) // 4]
        if name.endswith("_hi"):
            c[name[:-3]] = c.get(name[:-3], 0) + (v << 32)
        else:
            c[name.removesuffix("_lo")] = c.get(name.removesuffix("_lo"), 0) + v
    return c


def cluster_line():
    """node id -> (status, run, sound) from synsusctl status."""
    out = {}
    for m in re.finditer(r"^(?:synsus> )*node (\d+) @ \S+: status (0x[0-9a-f]+) run (0x[0-9a-f]+) sound (0x[0-9a-f]+)", synsusctl("status"), re.M):
        out[int(m.group(1))] = (int(m.group(2), 16), m.group(3), int(m.group(4), 16))
    return out


def node(i):
    return next(n for n in nodes if n["id"] == i)


# ---- the faults: (inject, repair or None); each returns the round it acted in ----
HELPER = HERE / "fault_helper.py"


def act(n, cmd):
    """cmd on n's host, then the round from its PHC: the round by which the
    action has happened (reading it before put sudo's and the tool's start-up,
    25-45 ms, between the stamp and the fault: a time fault seemed to take
    28 ms to detect)."""
    out = sh(n["host"], f"{cmd} && sudo -n python3 {HELPER} round {DEV} {round_ns}")
    return int(re.search(r"ROUND (\d+)", out).group(1))


def crash(vs):
    """Every victim at once: a helper per victim opens the device and waits on
    stdin; one newline to all of them fires the ioctls within well under a
    millisecond of each other (ssh one after the other was 0.3 s apart, and
    the coordinator had brought the first victim back before the second fell)."""
    nr = ioctl_nr("SYNSUS_IOC_REBOOT")
    ps = []
    for v in vs:
        n = node(v)
        cmd = f"sudo -n python3 {HELPER} reboot {DEV} {round_ns} {nr}"
        argv = ["bash", "-c", cmd] if n["host"] == ME else ["ssh", "-o", "BatchMode=yes", n["host"], cmd]
        ps.append(subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True))
    for p in ps:
        assert p.stdout.readline().strip() == "armed"
    for p in ps:
        p.stdin.write("\n")
        p.stdin.flush()
    rounds = [int(p.stdout.readline().split()[1]) for p in ps]
    for p in ps:
        p.wait()
    return min(rounds)


def leave(vs, back):
    """synsusctl leave / rejoin from this host; the round from this host's PHC."""
    here = next((n for n in nodes if n["host"] == ME), nodes[0])
    for v in vs:
        synsusctl(f"{'rejoin' if back else 'leave'} {v}")
    return act(here, "true")


def kill_synsusd(n):
    out = sh(n["host"], f"sudo -n python3 {HELPER} kill {DEV} {round_ns} synsusd")
    return int(re.search(r"ROUND (\d+)", out).group(1))


def start_synsusd(n):
    return act(n, f"mkdir -p {LOGDIR}; sudo -n ip netns exec {n['ctl_netns']} setsid nohup {SYNSUSD} --cfg {CFG} "
                  f">> {LOGDIR}/synsusd.log 2>&1 < /dev/null & sleep 1; pgrep -x synsusd >/dev/null")


def link(n, up):
    return act(n, f"sudo -n ip -n {n['synsus_netns']} link set {n['synsus_iface']} {'up' if up else 'down'}")


def phc_step(n):
    ptp = sh(n["host"], f"sudo -n ip netns exec {n['ctl_netns']} ls /sys/class/net/{n['ctl_iface']}/device/ptp/").split()[0]
    return act(n, f"sudo -n /usr/sbin/phc_ctl /dev/{ptp} adj {a.step_ns / 1e9:.9f}")


SCEN = {
    "crash": (crash, None),
    "watchdog": (lambda vs: min(kill_synsusd(node(v)) for v in vs), lambda vs: min(start_synsusd(node(v)) for v in vs)),
    "link": (lambda vs: min(link(node(v), False) for v in vs), lambda vs: min(link(node(v), True) for v in vs)),
    "leave": (lambda vs: leave(vs, False), lambda vs: leave(vs, True)),
    "clock": (lambda vs: min(phc_step(node(v)) for v in vs), None),
}

# ---- the run ----

state = cluster_line()
if len(state) != len(nodes) or len({s[1] for s in state.values()}) != 1 or any(s[2] != (1 << len(nodes)) - 1 for s in state.values()):
    sys.exit(f"the cluster is not whole and in one run: {state} (synsustb up first)")
busy = [n["host"] for n in nodes if sh(n["host"], "pgrep -x synsus-bench >/dev/null && echo busy", check=False).strip()]
if busy:
    sys.exit(f"a synsus-bench already runs on {busy}: nothing else may propose on those cards")

tag = a.tag or f"{a.scenario}{a.nodes.replace(',', '_')}"
out = Path(RESULTS) / "e5_failures" / f"{datetime.datetime.now():%Y%m%d_%H%M%S}_{tag}"
out.mkdir(parents=True)
(out / "synsus.cfg").write_text(CFG.read_text())
(out / "meta.txt").write_text(
    f"started  {datetime.datetime.now().isoformat(timespec='seconds')}\ncommand  faults.py {' '.join(sys.argv[1:])}\n"
    f"nodes    {' '.join(n['host'] for n in nodes)}\nscenario {a.scenario} on node(s) {victims}, at {a.at} s, out {a.out} s\n"
    f"load     {a.load} % of {cap:.0f} req/s per node, Poisson (interval {interval_ns} ns), {a.seconds} s\n"
    f"round    {round_ns} ns, {frags} frags\ncluster  {state}\n")
synsusd_lines = {n["host"]: int(sh(n["host"], f"wc -l < {LOGDIR}/synsusd.log", check=False).strip() or 0) for n in nodes}

cnt0 = {n["host"]: counters(n) for n in nodes}
procs = {}
series = f"{LOGDIR}/series_{out.name}.bin"
for n in nodes:
    cmd = (f"mkdir -p {LOGDIR}; sudo -n {BENCH} --dev {DEV} --mode zc --poisson --seconds {a.seconds} "
           f"--interval-ns {interval_ns} --series {series}")
    argv = ["bash", "-c", cmd] if n["host"] == ME else ["ssh", "-o", "BatchMode=yes", n["host"], cmd]
    procs[n["host"]] = subprocess.Popen(argv, stdout=open(out / f"{n['host']}.log", "w"), stderr=subprocess.STDOUT)
t_start = time.time()
inject, repair = SCEN[a.scenario]
time.sleep(max(0, t_start + 0.2 + a.at - time.time()))          # the bench's schedule starts 200 ms in
t_inject = time.time() - t_start - 0.2
inject_round = inject(victims)
print(f"injected {a.scenario} on {victims} at {t_inject:.3f} s, round {inject_round}")
repair_round = 0
if repair:
    time.sleep(a.out)
    repair_round = repair(victims)
    print(f"repaired at {time.time() - t_start - 0.2:.3f} s, round {repair_round}")
for p in procs.values():
    p.wait()
time.sleep(1)
after = cluster_line()
cnt1 = {n["host"]: counters(n) for n in nodes}

for n in nodes:
    lines = sh(n["host"], f"tail -n +{synsusd_lines[n['host']] + 1} {LOGDIR}/synsusd.log | grep -av '^ptp4l\\|^phc2sys'", check=False)
    (out / f"{n['host']}_synsusd.log").write_text(lines)
    # the per-round series, from the host's local disk (root cannot write the NFS tree)
    argv = ["bash", "-c", f"cat {series}"] if n["host"] == ME else ["ssh", "-o", "BatchMode=yes", n["host"], f"cat {series}"]
    with open(out / f"{n['host']}_series.bin", "wb") as f:
        subprocess.run(argv, stdout=f, check=False)
    sh(n["host"], f"sudo -n rm -f {series}", check=False)
(out / "timeline.txt").write_text(f"scenario {a.scenario}\nvictims {' '.join(map(str, victims))}\n"
                                  f"inject_round {inject_round}\nrepair_round {repair_round}\nround_ns {round_ns}\n")

# ---- summary ----
rep = [f"{a.scenario} on node(s) {victims} at {t_inject:.3f} s (load {a.load} %, round {round_ns} ns)", ""]
for n in nodes:
    log = (out / f"{n['host']}.log").read_text()
    m = re.search(r"^SUMMARY (.*)$", log, re.M)
    summ = dict(kv.split("=", 1) for kv in m.group(1).split()) if m else {}
    role = "victim" if n["id"] in victims else "survivor"
    rep.append(f"node{n['id']} {n['host']} ({role}): committed {summ.get('committed', '?')} of {summ.get('proposed', '?')}, "
               f"rejected {summ.get('rejected', '?')}, lost {summ.get('lost', '?')}, "
               f"gaps {summ.get('gaps', '?')} ({summ.get('gap_rounds', '?')} rounds, longest {summ.get('gap_max', '?')} = "
               f"{int(summ.get('gap_max', 0)) * round_ns / 1e3:.0f} us), p99 {summ.get('lat_p99', '?')} us, max {summ.get('lat_max', '?')} us")
    d = {k: cnt1[n["host"]][k] - v for k, v in cnt0[n["host"]].items()}
    skip = ("round_count", "commit_count", "tx_ctrl_frames", "tx_pay_frames", "tx_cpl_count", "rx_frames", "rx_accept", "rx_ctrl")
    rep.append("    counters: " + " ".join(f"{k}={v}" for k, v in d.items() if v and k not in skip))
    for line in re.findall(r"^(?:EVENT|GAP) .*$", log, re.M):
        rep.append("    " + line)
    for line in (out / f"{n['host']}_synsusd.log").read_text().splitlines():
        if re.match(r"(coordinator|prepare|start|event|decisions|ready)", line):
            rep.append("    synsusd: " + line)
rep += ["", f"after: {after}"]
(out / "summary.txt").write_text("\n".join(rep) + "\n")
print("\n".join(rep))
print(f"\nrun: {out}")
