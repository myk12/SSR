#!/usr/bin/env python3
"""fault_helper.py - the victim's side of faults.py (run as root on its host).

  fault_helper.py round  DEV ROUND_NS        print the round now, from the card's PHC
  fault_helper.py kill   DEV ROUND_NS NAME   SIGKILL every process named NAME and print the
                                             round it happened in (one process: the stamp is
                                             microseconds from the kill, not a tool's start-up)
  fault_helper.py reboot DEV ROUND_NS NR     open the device, print "armed", wait for a
                                             line on stdin, then SYNSUS_IOC_REBOOT (ioctl
                                             number NR) and print the round it fired in

Round ids are the PHC's time / the round length on every node (what the core
counts and what the records carry), so the injection lands on the same axis as
the records without any host clock. A PHC read is a PCIe round trip, ~2 us.
"""
import fcntl
import glob
import os
import signal
import sys
import time


def phc_fd(dev):
    """The PHC on the same card as dev (synsus_clock.c's rule)."""
    pci = os.path.realpath(f"/sys/class/synsus/{os.path.basename(dev)}/device/..")
    for p in glob.glob("/sys/class/ptp/ptp*"):
        if os.path.realpath(p + "/device") == pci:
            return os.open("/dev/" + os.path.basename(p), os.O_RDONLY)
    sys.exit(f"no PHC for {dev}")


def round_now(fd, round_ns):
    return time.clock_gettime_ns(((~fd) << 3) | 3) // round_ns


mode, dev, round_ns = sys.argv[1], sys.argv[2], int(sys.argv[3])
pfd = phc_fd(dev)
if mode == "round":
    print("ROUND", round_now(pfd, round_ns))
elif mode == "kill":
    pids = []
    for p in glob.glob("/proc/[0-9]*/comm"):
        try:
            if open(p).read().strip() == sys.argv[4]:
                pids.append(int(p.split("/")[2]))
        except OSError:
            pass                # it exited while we looked
    r = round_now(pfd, round_ns)
    for pid in pids:
        os.kill(pid, signal.SIGKILL)
    print("ROUND", r, "killed", len(pids))
elif mode == "reboot":
    fd = os.open(dev, os.O_RDWR)
    print("armed", flush=True)
    sys.stdin.readline()
    r = round_now(pfd, round_ns)
    fcntl.ioctl(fd, int(sys.argv[4]))
    print("ROUND", r, flush=True)
