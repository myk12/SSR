# path_delay

A frame's one-way delay from an application on one server to an application on another, split
into Host, PCIe/DMA, NIC and Switch (the paper's Fig. 4). A Corundum application stamps the frame
inside both NICs; a host tool sends and receives it through the kernel and takes the host's
stamps. `METHOD.md` has the stamps, the parts, the clocks and the conditions. The tool and its
products keep the name `nicmeas`.

| Path | What |
|---|---|
| `METHOD.md` | the method |
| `fpga/rtl/` | the application block and its `nm_*` modules; `nm_packet.vh` the frame, `nm_csr.v` the register map |
| `fpga/tb/unit/` | Icarus: the block elaborated, `tb_nm_path`, `tb_nm_clean_now` |
| `fpga/tb/mqnic_core_pcie_us/` | cocotb in the whole Corundum core |
| `fpga/Makefile`, `fpga/config.tcl` | the Alveo U200 build (the same Corundum shell as Synsus's; APP_ID 0x4E4D4501) |
| `host/nmhost.c` | sender and receiver of the measured frames, through the kernel's UDP stack |
| `host/nicmeas.c`, `host/nm_regs.h` | the NIC's generator and counters (BAR 2 through sysfs, no kernel module) |
| `host/nm_join.py`, `host/nm_host_parts.py` | join the two ends' records; split every frame into the four parts |
| `run_x.sh` | one measurement across two servers; `run_host.sh` on one server's two ports; `run.sh` with the NIC's generator |
| `manifest.yaml` | the switch domains of a run |

Every product lives in the repository's `build/nicmeas/`.

```
make -C measurement/path_delay/fpga/tb/unit                 # Icarus, ~1 min
make -C measurement/path_delay/fpga/tb/mqnic_core_pcie_us   # cocotb, slow
make -C measurement/path_delay/fpga fpga BUILD=build        # Vivado
make -C measurement/path_delay/host                         # build/nicmeas/bin/{nicmeas,nmhost,memhog}
measurement/path_delay/run_x.sh unloaded 200
measurement/path_delay/host/nm_host_parts.py $SYNSUS_RESULTS/nicmeas/<run>/host.csv
```
