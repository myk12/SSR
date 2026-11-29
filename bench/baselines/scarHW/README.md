# scarHW baseline on the Synsus Corundum shell

scarHW (arXiv 2608.24622, `paper.pdf`): POPUC, a leaderless synchronous
consensus, on the NIC; every replica proposes, instances run back to back
(POPTOB). Rebuilt on Synsus's shell (same AU200 Corundum build, same `if`
interface tap, same DMA engines) as the paper describes "scarHW vanilla" (one
consensus engine), the plain version wherever the paper is silent, no
optimisation of our own.

## Layout

```
fpga/rtl/          scar_dataplane (top), scar_csr, scar_engine (POPUC, POPTOB, round timer,
                   sync-start), scar_tx (packet broadcaster), scar_rx_demux (parser front),
                   scar_s2mm (decision records), scar_proposal_dma_reader + scar_req_buffer
                   (Synsus's request intake), scar_packet.vh, scar_hdr.vh; plus Synsus's synsus_tx_mux
                   (../../../../fpga/rtl). APP_ID 0x53434801, RB version 0x200.
fpga/tb/cluster/   cocotb: three (make N=5: five) replicas, host DMA, PHCs and the switch in Python
fpga/Makefile      the AU200 build, as Synsus's (make fpga [BUILD=dir] -> bench/build/scarHW/fpga/<dir>/fpga.bit)
kernel/            mqnic_app_scar.ko: proposal ring, record ring, completion ring and the
                   register page by mmap (scar_uapi.h, scar_regs.h)
scar_dev.{h,c}     the user-space handle
sweep.sh           the E1 load ladder on three nodes (the bench program is bench/scar_bench.c)
```

## Build and verify

```sh
make -C fpga/tb/cluster                   # cocotb, three nodes, ~4 min
make -C fpga/tb/cluster N=5               # five nodes, ~15 min
make -C fpga fpga BUILD=build_paper       # Vivado 2021.2, ~2 h, into bench/build/scarHW/fpga/build_paper
make -C ../../../kernel mqnic && make -C kernel # per host kernel, into bench/build/scarHW/kernel/<release>/
make -C ../..                             # bench/bin/scar-bench (from bench/scar_bench.c)
```

## Running (three nodes)

1. Flash the bitstream on the three cards (`ops.fpga_flash`, as Synsus's), load
   `mqnic.ko` then `bench/build/scarHW/kernel/<release>/mqnic_app_scar.ko`: `/dev/scar0`.
2. The data domain on the switch must forward unicast (every scarHW frame is unicast).
3. On every node, `scar-bench configure --node I --count 3 --value 64 --round-ns R
   --adj-ns A --boot-ns B --src-mac <its p1 MAC> --peer-macs <the three p1 MACs>`,
   then `enable` on every node.
4. On every node at once: `scar-bench run --seconds S --interval-ns I --cores P,C`.
   The first request anywhere starts the cluster (sync-start). Afterwards
   `disable` every node (the engines keep deciding heartbeats; a record ring
   nobody reads stops them, reason 3).

R must cover a one-way trip plus the start skew (the paper's Delta_I + Delta_W +
Delta_D); A and B are about the one-way latency.
