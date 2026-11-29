# path_delay: method

The measurement behind the paper's Fig. 4: one message's one-way delay from an application on one
server to an application on another, split into four parts - **Host**, **PCIe/DMA**, **NIC** and
**Switch** - with an unloaded host, a busy host and a congested network.

## The message and its stamps

The message is a 1 KiB UDP frame sent through the kernel's network stack (`host/nmhost.c`, UDP
checksum 0 with `SO_NO_CHECK`, because the NICs write stamps into the payload). It carries a
measurement header (`fpga/rtl/nm_packet.vh`): magic, sequence number, flow id, flags and ten
48-bit stamp slots starting at byte 64, the frame's second 512-bit beat, so that a tap that
recognises the frame at its first beat can write one beat later.

Both servers run the path_delay application (`fpga/`) on their Corundum NIC. Its taps stamp every
measurement frame in the NIC's own clock domains: no stamp crosses a clock domain.

| stamp | where | clock |
|---|---|---|
| t_app | before `send()` | host |
| t_sw_tx | the driver, before the doorbell (`SO_TIMESTAMPING` software transmit) | host |
| if_tx | the frame left the interface's transmit path (its DMA read done) | sender NIC |
| t_hw_tx | the MAC's transmit timestamp (`SO_TIMESTAMPING` hardware transmit) | sender PHC |
| t_hw_rx | the MAC's receive timestamp | receiver PHC |
| if_rx | the frame reached the receive DMA engine | receiver NIC |
| t_sw_rx | the kernel's receive, after NAPI (`SO_TIMESTAMPING` software receive) | host |
| t_app_rx | after `recvmsg()` | host |

The taps in between (`sync_tx`, `direct_tx`, `direct_rx`, `sync_rx`) are in the frame too and
check that the stamps are in path order.

The parts (`host/nm_host_parts.py`):

- Host = (t_sw_tx - t_app) + (t_app_rx - t_sw_rx)
- PCIe/DMA = (if_tx - t_sw_tx) + (t_sw_rx - if_rx)
- NIC = (t_hw_tx - if_tx) + (if_rx - t_hw_rx)
- Switch = t_hw_rx - t_hw_tx

Host, PCIe/DMA and NIC each add up two halves that stay on one server and one card. The NIC's
relative clock is mapped onto its PHC by one offset a run (the fixed MAC pipelines between the
direct taps and the MAC stamps); each host's clock is mapped onto its NIC's PHC by samples taken
every 10 ms (`PTP_SYS_OFFSET_EXTENDED`). Only Switch spans two clocks: the two NICs' PHCs, which
PTP keeps synchronised (a slave-only ptp4l on each NIC's second port, through the switch's
transparent clock), so Switch carries the PTP error.

## Setup and conditions

The sender's NIC port and the receiver's are in one switch domain that forwards by destination MAC
(`manifest.yaml` is the domain of the one-server runs). `run_x.sh TAG SECONDS` runs one measurement: it starts
the receiver on the other server, the load of the condition and the sender, then joins the two
ends' records by sequence number (`host/nm_join.py`) and splits every frame into the parts.

- **Unloaded host**: the measured flow alone.
- **Busy host**: the sender's host sends other traffic through the same NIC port (`IPERF_HOSTS` with
  the sending host, `LOAD_THREADS`), and the receiver copies memory on the same cores
  (`MEMHOG_RX`, `build/nicmeas/bin/memhog`).
- **Congested network**: other servers send line-rate traffic into the receiver's port
  (`IPERF_HOSTS`), so its egress queue in the switch stays full.

`run_host.sh` is the same measurement with both ends on one server (the NIC's two ports), and
`run.sh` measures with the NIC's own frame generator, without the host.

## The FPGA application

`fpga/rtl/mqnic_app_block_nicmeas.v` and its `nm_*` modules (APP_ID `0x4E4D4501`): the taps
(`nm_stamp`), a frame generator (`nm_gen`), a receive sink that counts every flow's frames and
loss and records the generated flow (`nm_rx_sink`), the completion split for the MAC's transmit
stamps (`nm_cpl_split`), a stamp clock without the core clock's spread spectrum (`nm_clean_now`)
and the registers (`nm_csr.v`; `host/nm_regs.h` mirrors them). The host tool `host/nicmeas.c`
drives the generator through BAR 2 in sysfs, without a kernel module.

## Verification

- `make -C fpga/tb/unit`: Icarus, the application block elaborated, `tb_nm_path` (the path with
  modelled clock crossings, MACs and switch: stamps in order, every flow counted, host frames passed
  through) and `tb_nm_clean_now`.
- `make -C fpga/tb/mqnic_core_pcie_us`: cocotb inside the whole Corundum core, `run_test_nic`
  (Corundum's), `run_test_nicmeas` and `run_test_nicmeas_host`.
