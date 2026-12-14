# Synsus

Synsus is synchronous state-machine replication on FPGA NICs. The NIC runs a small
**dataplane**: it times the rounds from the NIC's PTP clock, sends and receives each round's
proposals, and runs the checks that commit a round or detect a timing failure. Everything
that decides anything else - membership, activation, recovery, clock synchronization - is
the **host control plane**: a kernel driver, a library linked into the application, and a
daemon. The dataplane is an application block of the Corundum FPGA NIC.

This repository holds the code for the paper's review: the dataplane, the driver, the
control plane, the TLA+ models of the protocol, and the code of the timing measurements of
Section 2. The benchmark clients, the baselines and the experiment scripts of Section 7 are
not part of this release.

## Where the paper's parts are

| paper | directory |
|---|---|
| §2.2 Quantifying timing: one-way delay through host, PCIe, NIC and switch (Fig. 4) | `measurement/path_delay/` |
| §2.2 Quantifying timing: delay across switch hops (Fig. 5) | `measurement/hop_delay/`, `measurement/switch/` |
| §4 Network dataplane; §6 the dataplane's blocks (core, TX and RX datapaths, port and host interfaces) | `fpga/rtl/` |
| §5 Host control plane; §6 the driver, the library and the daemon | `kernel/`, `control/` |
| Appendix: protocol specification and safety; abstract: "verified in TLA+" | `verify/tla/` |
| Appendix: the switch's PTP transparent clock | `measurement/switch/fabric_qos_tc.p4` |

```text
Synsus/
├── fpga/                        the dataplane
│   ├── rtl/                     synsus_dataplane.v (top) and its blocks; synsus_csr.v's header is the register map
│   ├── syn/vivado/              timing constraints
│   ├── Makefile, config.tcl     the Alveo U200 bitstream (Corundum's shell with the Synsus application block)
│   ├── tb/synsus_dataplane/     Icarus benches: one per block, and the whole dataplane
│   ├── tb/mqnic_core_pcie_us/   cocotb tests inside the full Corundum core, PCIe and DMA included
│   ├── corundum/                the Corundum submodule (unchanged upstream)
│   └── utils -> corundum/utils  mqnic-fw and friends, for flashing and inspection
├── kernel/                      the Synsus driver: mqnic_app_synsus.ko (rings, /dev/synsusN, ioctls, sysfs)
├── control/                     the library (synsus_dev, synsus_clock), the daemon synsusd, synsusctl, the gRPC wire
│                                (synsus_control.proto), an example cluster file (synsus.cfg)
├── verify/tla/                  TLA+ specs of the round, the recovery rule and the control plane; TLC and Apalache
├── measurement/
│   ├── path_delay/              a Corundum application and host tools: a frame's path, application to application
│   ├── hop_delay/               sender and receiver of the per-hop switch delay measurement
│   └── switch/                  the Tofino 2 P4 programs used in the measurements
└── build/                       every product (not in git): fpga/<BUILD>/rev/ (bitstreams), fpga/tb_*/, kernel/<release>/,
                                 control/, nicmeas/, hop_delay/
```

## Building and testing

The dataplane, without hardware:

```
make -C fpga/tb/synsus_dataplane regress     # every Icarus bench, ~3 min
make -C fpga/tb/mqnic_core_pcie_us           # cocotb through the full Corundum core, ~30 min
make -C fpga BUILD=build                     # Vivado 2021.2, ~90 min; bitstream in build/fpga/build/rev/
```

The host side:

```
make -C kernel modules                       # the patched mqnic.ko from the submodule, then mqnic_app_synsus.ko
make -C control                              # synsusd, synsusctl (gRPC: DEPS=<prefix> or the distribution's packages)
```

`kernel/`: `synsus_main.c` (probe, identity), `synsus_rings.c` (the proposal, fragment and
verdict rings), `synsus_datapath.c` (`write()` / `read()` / `mmap()` and the poller),
`synsus_control.c` (ioctls, sysfs); `synsus_uapi.h` is the ABI and `synsus_regs.h` mirrors the
register map. `control/`: `synsus_dev.c` is the library both data paths (system calls and
zero copy) go through - the paper's proposal writer and commit reader; `synsusd.cpp` is the
per-node daemon (failure recovery, the round schedule, PTP); `synsusctl.cpp` fans commands out
to every synsusd and starts the cluster at a common round.

Bring-up on a cluster, in order; each step fails on its own if the previous one is wrong:

1. Flash the bitstream with `fpga/utils/mqnic-fw`, reboot or rescan PCIe.
2. `insmod mqnic.ko`: `dmesg` shows `Application ID: 0x53535201` and the auxiliary device
   `mqnic.app_53535201.0`.
3. `insmod mqnic_app_synsus.ko`: the scratch test, then `/dev/synsus0 ready`.
4. `synsusd --cfg synsus.cfg` on every node (it runs ptp4l on the control port; the clocks must
   agree before a run starts), then `synsusctl --cfg synsus.cfg prepare`, `start`, `status`.

`measurement/` and `verify/tla/` have their own READMEs.

## Names

The Corundum application ID and the register block type keep the value `0x53535201` of the
bitstream that was measured (`fpga/config.tcl`, `fpga/rtl/synsus_csr.v`, `kernel/synsus_regs.h`),
and with it the auxiliary device `mqnic.app_53535201`. The register block's version is `0xA00`
(the simplified dataplane), and the driver accepts only that version. The hosts are `replica-s1` ... `replica-s6`, the servers S1-S6 of the paper's
appendix; `fpga1`-`fpga8` and `rdma1`-`rdma4` name their NIC ports in the testbed's switch
configuration.
