# Waverunner baseline on the Synsus Corundum shell

Waverunner (NSDI'23, `paper.pdf`): Raft's common case in the NIC, software for the
rest. Rebuilt on Synsus's shell (same AU200 Corundum build, same `if` interface tap, same
DMA engines) exactly as the paper describes it, the plain version wherever the paper
is silent, no optimisation of our own.

## Layout

```
fpga/rtl/          wvr_dataplane (top), wvr_csr, wvr_leader, wvr_rx_engine, wvr_rx_demux,
                   wvr_tx_engine, wvr_retx_ring, wvr_mcdma, wvr_proposal_dma_reader,
                   wvr_req_buffer, wvr_packet.vh, wvr_hdr.vh; plus Synsus's synsus_tx_mux
                   (../../../../fpga/rtl). APP_ID 0x57565201, RB version 0x300.
fpga/tb/cluster/   cocotb: three replicas, host DMA and the switch in Python
fpga/Makefile      the AU200 build, as Synsus's (make fpga -> bench/build/waverunner/fpga/build/fpga.bit)
kernel/            mqnic_app_wvr.ko: proposal ring, log, completion ring and the register
                   page by mmap (wvr_uapi.h, wvr_regs.h)
wvr_dev.{h,c}      the user-space handle
sweep.sh           the E1 load ladder on three nodes (the bench program is bench/wvr_bench.c)
```

## Build and verify

```sh
make -C fpga/tb/cluster                   # cocotb, ~1 min
make -C fpga fpga                         # Vivado 2021.2, ~2 h; check the timing summary
make -C ../../../kernel mqnic && make -C kernel # per host kernel, into bench/build/waverunner/kernel/<release>/
make -C ../..                             # bench/bin/wvr-bench (from bench/wvr_bench.c)
```

## Running (three nodes)

1. Flash the bitstream on the three cards (`ops.fpga_flash`, as Synsus's), load
   `mqnic.ko` then `bench/build/waverunner/kernel/<release>/mqnic_app_wvr.ko`: `/dev/wvr0`.
2. The data domain on the switch must forward unicast (every Waverunner frame is unicast).
3. On every node, `wvr-bench configure --node I --count 3 --leader 0 --op B
   --src-mac <its p1 MAC> --peer-macs <the three p1 MACs> [--batch K --batch-timeout-ns T]`;
   `enable` the followers, then the leader.
4. Followers: `wvr-bench follow --seconds S`; leader: `wvr-bench lead --seconds S
   --interval-ns I --cores P,C`.
