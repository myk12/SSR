# nicmeas

A Corundum application that measures a frame's path through the NIC and the switch, at idle and with
the switch's egress queue held full. Every frame is UDP and carries a measurement header (hopvar's,
`DESIGN.md` section 4); the taps of the sending and receiving card write stamps into it, and the
receiver counts every flow's frames and loss. `DESIGN.md` has the reasons, the packet, the RTL and
the verification.

| Path | What |
|---|---|
| `DESIGN.md` | the design record |
| `fpga/rtl/` | the app block and its `nm_*` modules; `nm_packet.vh` the frame, `nm_csr.v` the register map |
| `fpga/tb/unit/` | Icarus: the app block elaborated + `tb_nm_path` (the path with modelled CDC, MAC and switch) |
| `fpga/tb/mqnic_core_pcie_us/` | cocotb in the whole Corundum core: `run_test_nic` (Corundum's) + `run_test_nicmeas` |
| `fpga/Makefile`, `fpga/config.tcl` | the AU200 build (Synsus's shell; APP_ID 0x4E4D4501) |
| `host/nicmeas.c`, `host/nm_regs.h` | the host tool (BAR 2 through sysfs, no kernel module) |
| `host/nm_parts.py` | the measured flow's segments from the tool's CSV |
| `run.sh` | one run on the testbed: the measuring card on S4, the load cards by ssh |
| `manifest.yaml` | the switch domains for the run (testbed-fabric `ops.tofino_setup --mode domains`) |

Every product lives in the repository's `build/nicmeas/`: `fpga/<BUILD>/` (Vivado, bitstreams in
`rev/`), `tb/` and `tb_mqnic_core_pcie_us/` (benches), `bin/nicmeas`.

```
make -C nicmeas/fpga/tb/unit                      # ~1 min
make -C nicmeas/fpga/tb/mqnic_core_pcie_us        # cocotb, slow
make -C nicmeas/fpga fpga BUILD=build             # Vivado, ~2 h; check the timing summary before flashing
make -C nicmeas/host                              # build/nicmeas/bin/nicmeas
nicmeas/run.sh idle 60                            # the measured flow alone
nicmeas/run.sh congested 60 100                   # with three load cards back to back
nicmeas/host/nm_parts.py $SYNSUS_RESULTS/nicmeas/<run>/meas.csv
```
