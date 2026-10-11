# SSR

SSR is synchronous state-machine replication on a Corundum NIC. The FPGA is a
timing tag plus the correctness checks (the *dataplane*); everything that decides
anything runs on the host (the *control plane*).

```text
SSR/
├── fpga/                 the dataplane and everything needed to build and test it
│   ├── rtl/              the SSR application block (ssr_dataplane.v and its modules)
│   ├── tb/ssr_dataplane/     Icarus benches, one per module + the whole dataplane
│   ├── tb/mqnic_core_pcie_us/  cocotb end-to-end tests inside the full Corundum core
│   ├── syn/vivado/       constraints
│   ├── Makefile, config.tcl  the AU200 bitstream build (into build/fpga/<BUILD>, bitstreams in its rev/)
│   ├── corundum/         the Corundum submodule (RTL, the mqnic driver, the utils)
│   └── utils -> corundum/utils   mqnic-fw and friends, for flashing and inspection
├── kernel/               mqnic_app_ssr.ko: rings, /dev/ssrN, ioctls
├── control/              the control plane: ssr_dev (library), ssrd, ssrctl, ssr.cfg
├── bench/                the measurements: ssr_bench.c (and scar_bench.c, wvr_bench.c), scripts/
│   │                     (runs, sweeps, figures); every product in bench/bin and bench/build
│   └── baselines/        the systems SSR is compared with: code and documents only
│       ├── scarHW/       scarHW/POPUC's engine on the same shell (and the pipelined scarHW-P)
│       ├── waverunner/   Waverunner (NSDI'23) on the same shell
│       ├── swssr/        SSR's protocol with the dataplane in software (ConnectX raw QPs)
│       ├── mu/           Mu (OSDI'20), RDMA; upstream + mu.patch (fetch.sh)
│       └── nopaxos/      NOPaxos (OSDI'16), Tofino sequencer; upstream + nopaxos.patch (fetch.sh)
├── verify/               the agreement and recovery rules, checked (recovery_check.py, TLA+)
├── testbed/              what SSR asks of the testbed (manifest.yaml) and ssrtb, the one
│                         command that flashes, deploys and runs it
└── build/                every product of fpga/, kernel/ and control/ (not in git):
                          fpga/<BUILD>/rev/ (bitstreams), fpga/tb_*/ (simulations),
                          kernel/<release>/{mqnic,mqnic_app_ssr}/, control/ (ssrd, ssrctl)
```

Not in the repository: every build (`build/` here, `bench/bin` and `bench/build`), the
measurements (`$SSR_RESULTS`, default `~/ssr-results`: one directory per experiment, one
per run inside it; `bench/scripts/runs.py`), the baselines' papers and third-party
sources (Mu and NOPaxos keep only our patches; `fetch.sh` clones upstream and applies them).

The tree is shared over NFS; the kernel module is per host kernel and lands in
`build/kernel/<kernel release>/`, so `make -C kernel` again on every host, while
`build/control` and `bench/bin` (static binaries) are built once and shared.

## The pieces

**`fpga/rtl/`** — `ssr_dataplane.v` is the top; `ssr_csr.v` is the register page
(its header comment is the register map; `kernel/ssr_regs.h` copies it and
`tb/mqnic_core_pcie_us/ssr_dataplane.py` mirrors it). One bitstream serves the
whole cluster: node id, node count, quorum, source MAC, round length and the
instants of a round are registers (the 0x040 block) that ssrd writes from
`ssr.cfg` before the first activation. The FPGA derives nothing; it publishes its
own constants (BUILD, LIMITS) and ssrd does the arithmetic.

**`fpga/tb/`** — `make -C fpga/tb/ssr_dataplane regress` runs every Icarus bench
(~3 min). `make -C fpga/tb/mqnic_core_pcie_us` runs the cocotb tests through the
Corundum core, PCIe and DMA included (slow: a 4 µs round is ~4 s wall).

**`kernel/`** — one module, four files: `ssr_main.c` (probe, identity),
`ssr_rings.c` (the three DMA rings), `ssr_datapath.c` (`write()`/`read()`/`mmap()`
and the poller), `ssr_control.c` (ioctls, sysfs). `ssr_uapi.h` is the ABI.
`make -C kernel modules` builds the patched `mqnic.ko` from the submodule first.

**`control/`** — flat, one file each: `ssr_dev.c` is the C library both paths
(kernel-mediated and zero-copy) go through; `ssrd.cpp` is the per-node daemon:
a gRPC service over `/dev/ssrN`, the observer of its core's record stream and,
on the coordinator, the recovery after a failure; `ssrctl.cpp` fans commands
out to every ssrd, refuses to start until the clocks agree, and picks the cluster's
start round from one node's `CUR_ROUND`; `ssr_control.proto` is the wire. Both read
`ssr.cfg`, one file for the whole cluster: port 0 (`ssr_iface`) is the protocol's
and nothing else's, port 1 (`ctl_iface`) carries PTP, gRPC and everything else.

**`bench/`** — `ssr_bench.c` measures commit latency on every host path;
`scripts/` runs the experiments and draws the figures (`bench/README.md`);
`baselines/` holds the compared systems;
`make -C bench` builds it.

## Bring-up, in order

Each step fails on its own if the previous one is wrong.

1. `make -C fpga` (Vivado), flash with `fpga/utils/mqnic-fw`, reboot or rescan PCIe.
2. `insmod mqnic.ko`: `dmesg` shows `Application ID: 0x53535201` and the
   auxiliary device `mqnic.app_53535201.0`.
3. `insmod mqnic_app_ssr.ko`: the scratch test, then
   `SSR node 0 of 3, round 4000 ns, ...`, then `/dev/ssr0 ready`.
4. PTP: `ptp4l` on the mqnic interface on every node (round ids are ToD /
   round length; the clocks have to agree before anyone activates).
5. `ssr-bench --enable --monitor 5` shows `status 0x06` and the round advancing.
   Then `ssrctl prepare` / `ssrctl start` on the cluster.

On the testbed all of this is `testbed/ssrtb` (`testbed/README.md`): `ssrtb status` to look,
`ssrtb bringup BIT` for a new bitstream (flash, build and load the driver, netns, verify,
ssrd, a run), `ssrtb deploy` / `ssrtb up` for a new driver or a fresh run, `ssrtb flush`
for a flood. It refuses to touch a card while an ssr-bench runs on it.
