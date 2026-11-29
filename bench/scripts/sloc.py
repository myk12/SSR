#!/usr/bin/env python3
"""Lines of code without comments and blank lines, for the paper's Section 6.

  sloc.py            the three numbers the paper quotes, from the tree this script is in
  sloc.py FILE ...   any files (C, C++, Verilog, proto: // and /* */ comments)

The paper's counts:
  dataplane  fpga/rtl/*.v *.vh without mqnic_app_block_synsus_dataplane.v (Corundum's application-block shell:
             its port list and the wiring to synsus_dataplane, no logic of ours)
  driver     kernel/*.c *.h
  daemon     control/synsusd.cpp
The library (control/synsus_dev.*), the clock helper (control/synsus_clock.*) and synsusctl are printed for reference.

A comment marker inside a string literal is not a comment; a line that holds code and a comment counts.
"""
import glob
import os
import sys


def sloc(path):
    s = open(path, errors="replace").read()
    out, i, n, in_str = [], 0, len(s), False
    while i < n:
        c = s[i]
        if in_str:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(s[i + 1])
                i += 2
                continue
            if c == '"':
                in_str = False
            i += 1
        elif s.startswith("//", i):
            while i < n and s[i] != "\n":
                i += 1
        elif s.startswith("/*", i):
            j = s.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("\n" * s.count("\n", i, j))   # keep the line structure
            i = j
        else:
            in_str = c == '"'
            out.append(c)
            i += 1
    return sum(1 for line in "".join(out).split("\n") if line.strip())


def report(name, files):
    total = sum(sloc(f) for f in files)
    print(f"{name:<34}{total:>6}  ({len(files)} files)")
    return total


if len(sys.argv) > 1:
    t = 0
    for f in sys.argv[1:]:
        c = sloc(f)
        t += c
        print(f"{c:>6}  {f}")
    print(f"{t:>6}  total")
else:
    top = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
    g = lambda *pats: sorted(f for p in pats for f in glob.glob(os.path.join(top, p)))
    shell = os.path.join(top, "fpga/rtl/mqnic_app_block_synsus_dataplane.v")
    rtl = g("fpga/rtl/*.v", "fpga/rtl/*.vh")
    report("dataplane (paper)", [f for f in rtl if f != shell])
    report("driver (paper)", g("kernel/*.c", "kernel/*.h"))
    report("daemon (paper)", g("control/synsusd.cpp"))
    print()
    report("dataplane with the app-block shell", rtl)
    report("library synsus_dev", g("control/synsus_dev.c", "control/synsus_dev.h"))
    report("clock helper synsus_clock", g("control/synsus_clock.c", "control/synsus_clock.h"))
    report("synsusctl", g("control/synsusctl.cpp"))
