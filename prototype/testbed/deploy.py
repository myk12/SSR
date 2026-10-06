#!/usr/bin/env python3
"""deploy.py - put a new mqnic_app_ssr on every node of ssr.cfg and bring the cluster back.

    prototype/testbed/deploy.py [--mqnic] [--ssrd | --run] [--skip-build] [--dry-run] [--cfg ssr.cfg]

The steps, on every [nodeN] host of control/ssr.cfg, the hosts in parallel
within a step:

  check    refuse if an ssr-bench runs anywhere (a run in progress; never
           pull a module from under it)
  build    make -C kernel on each host (the module is per kernel release:
           kernel/bin/<uname -r>, one build per release), and control/ and
           bench/ once here (one binary for all, from the NFS tree)
  stop     stop ssrd (its ptp4l / phc2sys die with it, PR_SET_PDEATHSIG): an
           open /dev/ssrN holds the module, and removing the device under an
           open file is what crashed -14 on 2026-10-04
  reload   rmmod mqnic_app_ssr, insmod the new one; with --mqnic also mqnic
           itself (its netdevs then come back in the root namespace, and the
           board MACs are checked: a reset Alveo CMS can hand out random ones,
           gpu-02 2026-10-05, and a second load fixes it)
  netns    ncs-fabric's netns step (host_setup), only for hosts whose
           ctl_iface is not in its namespace (after --mqnic, always)
  verify   the loaded srcversion is the built .ko's; /dev/ssrN sits on the
           cluster card (the one holding ctl_iface; the bench scripts assume
           /dev/ssr0 unless SSR_DEV says otherwise); ctl_iface is UP; every
           node's control address answers a ping from every node
  ssrd     (--ssrd, --run) ssrd started detached in ctl_netns, its log in
           /var/tmp/$USER/ssr/ssrd.log on each host (local disk: root cannot
           write the NFS home)
  run      (--run) ssrctl prepare, then start, retried every 5 s while the
           clocks are not yet synced (ptp4l has just started), up to 3 min;
           then one --monitor second per node must show the new run with
           every member in the sound set

--dry-run prints what each host would run. Whatever fails stops the script
before the next step, with that host's output.
"""
import argparse
import os
import re
import shlex
import socket
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

PROTO = Path(__file__).resolve().parents[1]           # prototype/
KERNEL = PROTO / "kernel"
SSRD = PROTO / "control" / "bin" / "ssrd"
SSRCTL = PROTO / "control" / "bin" / "ssrctl"
BENCH = PROTO / "bench" / "bin" / "ssr-bench"
NCS_FABRIC = Path.home() / "ncs-fabric"
ME = socket.gethostname().split(".")[0]
LOGDIR = "/var/tmp/$USER/ssr"

ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
ap.add_argument("--cfg", default=str(PROTO / "control" / "ssr.cfg"))
ap.add_argument("--mqnic", action="store_true", help="reload mqnic too (then the netns step always runs)")
ap.add_argument("--ssrd", action="store_true", help="start ssrd on every node afterwards")
ap.add_argument("--run", action="store_true", help="--ssrd, then ssrctl prepare + start, and check the run")
ap.add_argument("--skip-build", action="store_true", help="load what kernel/bin/<krel> already holds")
ap.add_argument("--dry-run", action="store_true")
a = ap.parse_args()
a.ssrd |= a.run


# ---- the nodes, from ssr.cfg ------------------------------------------------

def read_nodes(path):
    nodes, cur = [], None
    for line in open(path):
        line = line.split("#")[0].strip()
        m = re.match(r"\[node(\d+)\]", line)
        if m:
            cur = {"id": int(m.group(1))}
            nodes.append(cur)
        elif line.startswith("["):
            cur = None
        elif cur is not None and "=" in line:
            k, v = (s.strip() for s in line.split("=", 1))
            cur[k] = v
    for n in nodes:
        n["host"] = n["host"].split(".")[0]
        n["ctl_ip"] = n["ctl"].split(":")[0]
    return sorted(nodes, key=lambda n: n["id"])


nodes = read_nodes(a.cfg)
if not nodes:
    sys.exit(f"{a.cfg}: no [nodeN] sections")


# ---- running things on the hosts --------------------------------------------

def sh(host, cmd, check=True, timeout=600):
    """Run a bash command on host (locally if it is this one: -14 refuses ssh
    to itself). Returns (rc, output)."""
    argv = ["bash", "-c", cmd] if host == ME else ["ssh", "-o", "BatchMode=yes", host, cmd]
    if a.dry_run and not cmd.startswith("#ro "):
        print(f"[{host}] would run: {cmd}")
        return 0, ""
    cmd = cmd.removeprefix("#ro ")
    argv[-1] = cmd
    cp = subprocess.run(argv, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    if check and cp.returncode:
        raise RuntimeError(f"[{host}] failed ({cp.returncode}): {cmd}\n{cp.stdout}")
    return cp.returncode, cp.stdout


def ro(cmd):
    """A read-only command: runs even under --dry-run."""
    return "#ro " + cmd


def each(fn, items):
    """fn over items in parallel; the first failure ends the script."""
    with ThreadPoolExecutor(len(items)) as ex:
        futs = [(it, ex.submit(fn, it)) for it in items]
    out, bad = {}, []
    for it, f in futs:
        try:
            out[id(it)] = f.result()
        except Exception as e:      # noqa: BLE001 - report every host, then stop
            bad.append(str(e))
    if bad:
        sys.exit("\n".join(bad))
    return [out[id(it)] for it, _ in futs]


def step(name):
    print(f"== {name}", flush=True)


# ---- the steps --------------------------------------------------------------

step("check")
for n, (rc, out) in zip(nodes, each(lambda n: sh(n["host"], ro("uname -r; pgrep -a -x ssr-bench"), check=False), nodes)):
    lines = out.split()
    n["krel"] = lines[0] if lines else "?"
    if rc == 0:
        sys.exit(f"[{n['host']}] an ssr-bench is running ({out.strip()}); not touching the module under it")
    print(f"  node{n['id']} {n['host']} {n['krel']}")

if not a.skip_build:
    step("build")
    by_krel = {}
    for n in nodes:
        by_krel.setdefault(n["krel"], n)
    each(lambda n: sh(n["host"], f"make -C {KERNEL} 2>&1 | grep -E 'error|warning:|LD \\[M\\].*\\.ko' ; "
                                  f"test ${{PIPESTATUS[0]}} -eq 0"), list(by_krel.values()))
    for d in ("control", "bench"):
        sh(ME, f"make -C {PROTO / d} 2>&1 | grep -E 'error|warning:' ; test ${{PIPESTATUS[0]}} -eq 0")
    print(f"  kernel for {' '.join(by_krel)}; control, bench")


step("stop")
def stop_ssrd(n):
    return f"  node{n['id']} {n['host']}: " + (sh(n["host"], "if pgrep -x ssrd >/dev/null; then sudo -n pkill -TERM -x ssrd; "
                  "for i in $(seq 50); do pgrep -x ssrd >/dev/null || break; sleep 0.1; done; "
                  "if pgrep -x ssrd >/dev/null; then echo 'ssrd did not stop'; exit 1; fi; echo ssrd stopped; "
                  "else echo no ssrd; fi")[1].strip() or "(dry run)")
print("\n".join(each(stop_ssrd, nodes)))


step("reload" + (" (mqnic too)" if a.mqnic else ""))
def ko(n, name):
    return KERNEL / "bin" / n["krel"] / name / f"{name}.ko"


def reload(n):
    app = ko(n, "mqnic_app_ssr")
    if not a.mqnic:
        sh(n["host"], f"if lsmod | grep -q '^mqnic_app_ssr '; then sudo -n rmmod mqnic_app_ssr; fi; sudo -n insmod {app}")
        return
    # The card's p1 MAC from ssr_iface, wherever it lives now (its namespace, or
    # the root one), to recognise the board MACs after the load.
    _, mac = sh(n["host"], ro(f"sudo -n ip netns exec {n['ssr_netns']} cat /sys/class/net/{n['ssr_iface']}/address 2>/dev/null "
                              f"|| cat /sys/class/net/{n['ssr_iface']}/address"), check=False)
    mac = mac.strip()
    sh(n["host"], "lsmod | grep -q '^mqnic_app_ssr ' && sudo -n rmmod mqnic_app_ssr; "
                  "lsmod | grep -q '^mqnic ' && sudo -n rmmod mqnic; true")
    for attempt in range(3):
        sh(n["host"], f"sudo -n insmod {ko(n, 'mqnic')} && sleep 2")
        if a.dry_run or not mac:
            break
        _, have = sh(n["host"], ro("cat /sys/class/net/*/address"), check=False)
        if mac in have.split():
            break
        print(f"  [{n['host']}] board MAC {mac} not back (Alveo CMS not up?): mqnic again")
        sh(n["host"], "sudo -n rmmod mqnic")
    else:
        raise RuntimeError(f"[{n['host']}] the board MAC {mac} did not come back after three loads of mqnic")
    sh(n["host"], f"sudo -n insmod {app}")
each(reload, nodes)


step("netns")
def ctl_in_ns(n):
    rc, _ = sh(n["host"], ro(f"sudo -n ip netns exec {n['ctl_netns']} ip link show {n['ctl_iface']} >/dev/null 2>&1"),
               check=False)
    return rc == 0


need = [n for n in nodes if a.mqnic or not ctl_in_ns(n)]
if not need:
    print("  every ctl_iface is in its namespace")
else:
    # ncs-fabric names hosts by its topology ids (server14); resolve the
    # manifest once for the hostname -> id map.
    import yaml
    cp = subprocess.run([sys.executable, "-m", "ops.manifest", "resolve", str(PROTO / "testbed" / "manifest.yaml")],
                        cwd=NCS_FABRIC, text=True, capture_output=True, check=True)
    host_id = {m["hostname"].split(".")[0]: m["host"]
               for d in yaml.safe_load(cp.stdout)["domains"] for m in d["members"]}
    ids = sorted({host_id[n["host"]] for n in need})
    runs = [["local", "--host-id", host_id[ME], "--steps", "netns"]] if host_id.get(ME) in ids else []
    remote = [i for i in ids if i != host_id.get(ME)]
    if remote:
        runs.append(["orchestrate", "--hosts", *remote, "--steps", "netns"])
    for r in runs:
        cmd = [sys.executable, "-m", "ops.host_setup", *r]
        if a.dry_run:
            print("  would run (in ~/ncs-fabric):", shlex.join(cmd))
            continue
        cp = subprocess.run(cmd, cwd=NCS_FABRIC, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if cp.returncode:
            sys.exit(f"netns step failed: {shlex.join(cmd)}\n{cp.stdout[-3000:]}")
    print(f"  done for {' '.join(ids)}")


step("verify")
def verify(n):
    h, ns, ifc = n["host"], n["ctl_netns"], n["ctl_iface"]
    _, built = sh(h, ro(f"grep -a -o 'srcversion=[0-9A-F]*' {ko(n, 'mqnic_app_ssr')} | cut -d= -f2"), check=False)
    _, loaded = sh(h, ro("cat /sys/module/mqnic_app_ssr/srcversion"), check=False)
    if a.dry_run:
        return f"  node{n['id']} {h}: (dry run)"
    if built.strip() != loaded.strip() or not loaded.strip():
        raise RuntimeError(f"[{h}] loaded srcversion {loaded.strip() or '-'} is not the built {built.strip()}")
    # the card that holds ctl_iface, and the /dev/ssrN on it
    _, card = sh(h, ro(f"sudo -n ip netns exec {ns} readlink -f /sys/class/net/{ifc}/device"))
    _, devs = sh(h, ro("for d in /sys/class/ssr/*; do echo $(basename $d) $(readlink -f $d/device/..); done"), check=False)
    dev = [d.split()[0] for d in devs.splitlines() if d.split()[1:] == [card.strip()]]
    if not dev:
        raise RuntimeError(f"[{h}] no /dev/ssrN on {card.strip()} (dmesg | grep mqnic_app_ssr)")
    _, state = sh(h, ro(f"sudo -n ip netns exec {ns} cat /sys/class/net/{ifc}/operstate"))
    if state.strip() != "up":
        raise RuntimeError(f"[{h}] {ifc} in {ns} is {state.strip()}")
    for m in nodes:
        if m is not n:
            sh(h, ro(f"sudo -n ip netns exec {ns} ping -c 2 -i 0.2 -W 1 {m['ctl_ip']} >/dev/null"))
    n["dev"] = "/dev/" + dev[0]
    note = "" if dev[0] == "ssr0" else f"  (not ssr0: SSR_DEV=/dev/{dev[0]} for the bench scripts)"
    return f"  node{n['id']} {h}: srcversion {loaded.strip()}, /dev/{dev[0]} on {Path(card.strip()).name}, " \
           f"{ifc} up, peers answer{note}"
print("\n".join(each(verify, nodes)))

if not a.ssrd:
    sys.exit(0)


step("ssrd")
def start_ssrd(n):
    # mkdir and the daemon apart (';', not '&&'): with '&&' the '&' backgrounds
    # a subshell around both, which keeps this command's stdout open and the
    # call never returns.
    sh(n["host"], f"mkdir -p {LOGDIR}; sudo -n ip netns exec {n['ctl_netns']} setsid nohup {SSRD} --cfg {a.cfg} "
                  f"> {LOGDIR}/ssrd.log 2>&1 < /dev/null & sleep 2; pgrep -x ssrd >/dev/null || "
                  f"{{ cat {LOGDIR}/ssrd.log; exit 1; }}", timeout=30)
each(start_ssrd, nodes)
print(f"  running; logs in {LOGDIR}/ssrd.log on each host")

if not a.run:
    sys.exit(0)


step("run")
# ssrctl from a node's control namespace; this host's if it is a node.
here = next((n for n in nodes if n["host"] == ME), nodes[0])


def ssrctl(cmd):
    return sh(here["host"], f"printf '%s\\nquit\\n' {shlex.quote(cmd)} | "
                            f"sudo -n ip netns exec {here['ctl_netns']} {SSRCTL} --cfg {a.cfg}")[1]


if a.dry_run:
    print(f"  would run ssrctl prepare / start in {here['ctl_netns']} on {here['host']}")
    sys.exit(0)
# Prepare until every ssrd answers (they have just started). Its replies show
# the run in force (0 until start), so an answer from each node is the test.
t_end = time.time() + 30
while True:
    out = ssrctl("prepare")
    m = re.search(r"prepare: run (0x[0-9a-f]+) membership (0x[0-9a-f]+)", out)
    if m and "RPC failed" not in out and len(re.findall(r"^node \d+ @ \S+: status", out, re.M)) == len(nodes):
        break
    if time.time() > t_end:
        sys.exit("prepare failed:\n" + out)
    time.sleep(2)
run_id, membership = m.group(1), int(m.group(2), 16)
print(f"  prepared run {run_id}, membership 0x{membership:02x}")
# Start until the clock gate lets it (ptp4l has just started too).
t_end = time.time() + 180
while True:
    out = ssrctl("start")
    if "start: round" in out:
        print("  " + re.search(r"start: round.*", out).group(0))
        break
    if "clocks not synced" not in out or time.time() > t_end:
        sys.exit("start failed:\n" + out)
    time.sleep(5)


def check_run(n):
    _, out = sh(n["host"], ro(f"sudo -n {BENCH} --dev {n['dev']} --monitor 1 2>&1 | grep '^status' | tail -1"))
    m = re.search(r"run (0x[0-9a-f]+) sound (0x[0-9a-f]+)", out)
    if not m or int(m.group(1), 16) != int(run_id, 16) or int(m.group(2), 16) != membership:
        raise RuntimeError(f"[{n['host']}] not in run {run_id} with sound 0x{membership:02x}: {out.strip()}")
    return f"  node{n['id']} {n['host']}: {out.strip()}"


time.sleep(1)
print("\n".join(each(check_run, nodes)))
