# The Host Side: Driver, Library, Benchmark

**Status:** written 2026-09-25 against the first AU200 bitstream; **not yet run on
hardware**. The kernel module builds clean (W=1) against 6.8 headers, the user-space
code compiles, and the ABI matches `ssr_regs.h` / the cocotb tests. Everything below
that says "measured" is still to be measured.

**In one paragraph.** The app block has no interrupt and the host never sees the wire.
Its whole interface is three DMA rings and one register page (`ring_buffer.md`). The
driver `mqnic_app_ssr.ko` (`kernel/ssr_*.c`) allocates the rings, programs the bases, and exposes
`/dev/ssrN` with two exits onto the same rings: a *kernel-mediated* path where `write()`
copies a piece into the proposal ring and `read()` copies a decided round out of the
payload ring, and a *zero-copy* path where the process `mmap()`s the rings and the
register page and does everything itself. The control plane's daemon (`ssrd
--device /dev/ssr0`) uses only the ioctls. `ssr-bench` exercises both data paths and
reports latency.

```
                 ssrd (gRPC)           application / ssr-bench
                 ioctl: ACTIVATE, DISABLE   copy: write() read() poll()
                        GET_STATUS ...      zc:   mmap() + MMIO doorbell
                        │                          │
   ─────────────────────┼──────────────────────────┼──────────  /dev/ssrN
                        │   mqnic_app_ssr.ko       │
                        │   rings (coherent DMA)   │  poller kthread (read() path only)
                        ▼                          ▼
             ┌────────────┐  ┌──────────────┐  ┌──────────────┐  ┌───────────┐
             │ regs 4 KiB │  │ proposal ring│  │ payload ring │  │verdict ring│
             │ (BAR, MMIO)│  │ 2^d × 4 KiB  │  │ 2^8 × N × 32K│  │ 2^8 × 64 B │
             └────────────┘  └──────────────┘  └──────────────┘  └───────────┘
                                host → NIC        NIC → host        NIC → host
```

---

## 1. Files

| file | what |
|---|---|
| `kernel/ssr_main.c` | the module and the auxiliary driver bound to `mqnic.app_53535201`: probe (self test, identity, bring-up order), remove |
| `kernel/ssr_rings.c` | the three rings: allocation, priming, the base/enable registers |
| `kernel/ssr_datapath.c` | `/dev/ssrN`: `write()` / `read()` / `poll()` / `mmap()`, the poller thread, the cdev |
| `kernel/ssr_control.c` | the ioctls and the sysfs attributes: the core's registers on behalf of user space |
| `kernel/ssr_drv.h` | what those four share: the device struct, register accessors, ring addressing |
| `kernel/ssr_uapi.h` | the user-space ABI: mmap offsets, `struct ssr_info/activate/status/counters/delivery`, ioctls |
| `kernel/ssr_regs.h` | the register map and the ring formats (shared with the RTL and cocotb) |
| `kernel/Makefile` | builds the patched `mqnic.ko` from `fpga/corundum/modules/mqnic`, then `mqnic_app_ssr.ko` |
| `control/ssr_dev.{h,c}` | a small C library over `/dev/ssrN`: control, the copy path, the zero-copy path |
| `control/ssrd.cpp` | the per-node daemon: Prepare / Start / Stop / GetStatus over the ioctls |
| `control/ssrctl.cpp` | the shell that drives every ssrd; `control/ssr_control.proto` is the wire |
| `bench/ssr_bench.c` | proposes at a rate, consumes records, reports commit / peer latency |

## 2. What the driver does at probe

1. Checks the scratch register, reads `NODE`, `ROUND_NS`, `GEOMETRY`, `PAGE_BYTES`,
   `BUILD`, `LIMITS` (`ssr_read_identity`, `ssr_main.c`) and refuses anything
   implausible. At probe `NODE` and `ROUND_NS` are the bitstream's reset defaults
   (node 0 of 3, 4000 ns); they read back the 0x040 block, which ssrd fills in
   with `SSR_IOC_CONFIGURE` (`struct ssr_config`: identity, quorum, source MAC,
   round length and the derived instants). The driver writes the block with the
   core disabled, re-reads the identity, and rebuilds the payload ring if the
   node count changed its size.
2. Allocates the three rings (`ssr_rings.c`): proposal ring `2^prop_depth_log2`
   entries of 4 KiB (module parameter, default 2^6), payload ring `2^pay_depth_log2 × N
   × 2^region_shift` (2^6 × 3 × 256 KiB = 48 MiB on the 2026-10 bitstream; 2^8 × 3 × 32 KiB =
   24 MiB on rev 101), verdict ring
   `2^ver_depth_log2 × 64 B` (16 KiB). The small two come from `dma_alloc_coherent`.
   The payload ring is far past the buddy allocator's 4 MiB limit, and the testbed
   kernel has no CMA and the IOMMU off, so `dma_alloc_coherent` cannot provide it;
   the driver scans `ZONE_NORMAL` (the NIC's NUMA node first) and takes the first
   2 MiB-aligned range that `alloc_contig_range()` can clear — the kernel's own huge-page
   mechanism — then `dma_map_page`s it. x86 DMA is cache-coherent, so nothing else changes;
   `mmap()` of that ring goes through `remap_pfn_range` instead of `dma_mmap_coherent`.
3. Fills every verdict record's `seq` with `~0`. The hardware writes seq 0, 1, 2 … so a
   slot whose seq equals the one we wait for is fresh; nothing else marks a record.
4. Programs the bases, depth and enables; sets `PROP_PRODUCER = PROP_CONSUMER`; reads
   `SEQ` as the first record to wait for; turns delivery on; leaves the core **disabled**.
5. Creates `/dev/ssrN` and sysfs `identity`, `core_status`, `fault`, `counters`, `scratch`.
6. Starts one kernel thread that polls the verdict ring every `poll_us` (default 5 µs,
   0 = spin) and wakes `read()`/`poll()` waiters. This is the price of having no
   interrupt; the zero-copy path does not use it.

The core is not touched again until an application or ssrd issues `SSR_IOC_ACTIVATE`.

## 3. The two paths

### 3.1 The kernel-mediated path: `write()` / `read()`

`write(fd, piece, n)`, `1 ≤ n ≤ 4032`: the kernel checks room in the proposal ring, zeroes
the 64-byte entry header, copies the piece in, and writes `PROP_PRODUCER` (a posted
write). It blocks while the ring is full (1 s timeout, `EAGAIN` with `O_NONBLOCK`). One
`write()` is one piece is one entry; a proposal never spans entries. How it checks room is
a setting of the device, `SSR_IOC_SET_TX_MODE`, so the two can be measured side by side
(`ssr-bench --mode copy` / `copyfast`):

- `SSR_TX_MODE_LAZY` (the default after probe): the `PROP_CONSUMER` value it last read
  and its own producer count. It reads `PROP_CONSUMER` and `PROP_STATUS` only when the
  remembered consumer says the ring is full (an error stops the NIC consuming, so it
  surfaces within one ring of writes), and `PROP_PRODUCER` once after the proposal ring
  was `mmap()`ed (a zero-copy process may have rung the doorbell) or the mode changed.
- `SSR_TX_MODE_REG_READS`: `PROP_PRODUCER`, `PROP_CONSUMER` and `PROP_STATUS` on every
  call, as `write()` was first built. Each is a non-posted PCIe round trip; together ~2.5
  of the call's 3.2 us, so a single writer tops out at ~290k pieces/s, a third of 8000/7's
  capacity (`bench/results/e10_sweep_copy`, EVALUATION.md E10).

`read(fd, buf, cap)`: waits for the next verdict record (the poller wakes it), validates
the pages the record commits (kind 2, right node, round, fragment index; length
`≤ 4032`), and copies out a `struct ssr_delivery` followed by every committed node's
payload, node by node. `node_off[k]`/`node_len[k]` slice it. Our own node's length is 0:
the host proposed those bytes and does not need them back. `cap` too small is `EMSGSIZE`
with nothing consumed; 64 KiB is enough for this bitstream (3 nodes × 5 pages).

This path costs two copies and two syscalls per round plus the poller's period. It is
the one to use first on hardware, because every mistake is visible in `dmesg`.

### 3.2 The zero-copy path: `mmap()`

`SSR_IOC_GET_INFO` reports the ring geometry; the process maps four regions at fixed
offsets of the device's address space:

| offset | region | protection |
|---|---|---|
| `0x00000000` | proposal ring | RW |
| `0x10000000` | payload ring | R |
| `0x20000000` | verdict ring | R |
| `0x30000000` | the SSR register page (4 KiB of the BAR) | RW, uncached |

Then, with no syscall on the fast path (`control/ssr_dev.c`):

- **propose** — `ssr_zc_propose()`: write the entry, `sfence`, then one 32-bit store of
  the new producer index to the mapped `PROP_PRODUCER`. Room comes from the last
  `prop_consumer` a verdict record carried; only when that says "full" does it read
  the `PROP_CONSUMER` register.
- **receive** — `ssr_zc_poll()`: spin on the `seq` field of the slot the cursor points
  at; when it matches, acquire-fence, decode the record, advance. `ssr_zc_page()`
  addresses a page in the payload ring by (round, node, fragment); the payload is read
  in place.

The register page is mapped with `pgprot_noncached` through `io_remap_pfn_range`, so
the doorbell store reaches the NIC in order after the `sfence`. The rings are coherent
DMA memory, so on x86 no cache maintenance is needed on either side.

`SSR_IOC_RESET_CURSOR` (or `ssr_zc_reset_cursor()`) repositions after a long pause:
records age out after `2^ver_depth_log2` rounds and a stale cursor would wait forever.

### 3.3 Coexistence

Both paths see the same rings and the hardware "consumes" nothing; the kernel keeps its
own cursor for `read()`, a zero-copy process keeps its own. Two writers on the proposal
ring would race on the producer index, so one process should own proposing. ssrd
never touches the data path.

## 4. Control: the ioctls and ssrd

| ioctl | does |
|---|---|
| `SSR_IOC_GET_INFO` | node id / count, round length, ring geometry (for `mmap`) |
| `SSR_IOC_ACTIVATE` | `run_id`, `membership`, `effective_round` (0 = now + `rounds_ahead`); the core arms and joins at that boundary |
| `SSR_IOC_DISABLE` | `CORE_CONTROL = 0`, then wait until `CORE_STATUS.running` drops: a running core leaves at the next round boundary (a clean leave, count_ack.md 11); `-ETIMEDOUT` after 10 ms |
| `SSR_IOC_REBOOT` | clears a halt; then ACTIVATE with a fresh run id |
| `SSR_IOC_GET_STATUS` | `core_status`, run id, sound set, round / commit counts, the halt record, `fault`, ring status, next `seq` |
| `SSR_IOC_GET_COUNTERS` | the 78 counter words from `0x400` |
| `SSR_IOC_PROP_FLUSH` / `PROP_CLEAR_ERR` | proposal ring recovery |
| `SSR_IOC_SET_DELIVERY` | `DLV_CTRL` bits |
| `SSR_IOC_RESET_CURSOR` | `read()` continues from the hardware's next seq |
| `SSR_IOC_ENABLE` | timing on without a run; `CUR_ROUND` follows the PHC (it reads 0 while the core is disabled) |

`ssrd` (`control/ssrd.cpp`) is a gRPC service over exactly these. It keeps
no state: it remembers the run id and membership from `Prepare`, and every reply is
`GET_STATUS` read back at that moment, so ssrctl sees the hardware.

- `Prepare(run_id, membership)`: `DISABLE`, `REBOOT` if halted, `ENABLE` so that
  `CUR_ROUND` is live; keep the config.
- `Start(effective_round)`: `ACTIVATE` with the kept config, then wait until
  `cur_run_id == run_id` and `ACT_PENDING` clears, or the core halts (the status says so).
- `Stop()`: `DISABLE` - the node finishes its round and is silent from the next
  boundary; the peers drop it at that evaluation without halting. This is how
  the control plane fences a node.

`ssrctl` chooses the effective round by reading `CUR_ROUND` from one node
and adding a margin (`start [rounds_ahead]`, default 2500 = 10 ms). Round ids are
ToD / round length on every node, so that one number is the same instant everywhere;
no host clock is involved. Before choosing it, `start` checks the clocks: ssrd asks
ptp4l (`pmc GET TIME_STATUS_NP`) on every `GetStatus`, and the cluster starts only
if every node answers, all name the same grandmaster, and every `master_offset` is
within `ptp_max_offset_ns` (50 ns, the core's `GUARD_TIME_NS`; 0 disables the gate for
a single-node test). The FPGA cannot check this itself: its `TIME_VALID` bit is tied
high.

Both read `ssr.cfg`, one file for the whole cluster, the same copy on every host
(`control/ssr.cfg` documents it; its `[nodeN]` sections are rendered from the testbed's
topology through `testbed/manifest.yaml`, never written by hand). Every card has two ports: `ssr_iface` (port 0)
carries the protocol and nothing else; `ctl_iface` (port 1) carries everything else,
PTP, gRPC, ssh. ssrd finds its own `[nodeN]` section by hostname (`host =`), derives
the round from `[cluster]` (`round_ns`, `prop_ns`, `guard_ns`, `frags_per_round`) and
the bitstream's `BUILD` constants - `derive_round()` in `ssrd.cpp` is the arithmetic
that used to be localparams in `ssr_dataplane.v`, and it refuses a round whose paced
payload does not fit - writes it all with `SSR_IOC_CONFIGURE`, brings `ssr_iface` up,
starts ptp4l and phc2sys on `ctl_iface`, and listens on that section's `ctl` address.

```
ssrd [--cfg ssr.cfg] [--dev /dev/ssr0]
ssrctl [--cfg ssr.cfg]
ssr> prepare            # fresh run id, everyone
ssr> start              # [cluster] rounds_ahead ahead
ssr> status
ssr> stop
```

## 5. Bring-up

```
# 0. once per BAR layout: a bitstream that adds or resizes a BAR needs a host reboot
#    after flashing, so the BIOS re-sizes the bridge windows; a hot reload
#    (mqnic-fw -b) leaves the new BAR "<unassigned>" and mqnic never maps it.
#    (The payload ring, 48 MiB physically contiguous, is past the buddy allocator's
#    4 MiB; the driver gets it with alloc_contig_range(), see §2, so no CMA or
#    IOMMU boot parameter is needed. dmesg says where it landed.)

# 1. build both modules (patched mqnic first, then the app driver)
make -C prototype/kernel                         # KDIR=/lib/modules/$(uname -r)/build; on every host
                                                 # (the tree is on NFS, a module is per kernel)
# 2. load
B=prototype/kernel/bin/$(uname -r)
sudo insmod $B/mqnic/mqnic.ko
sudo insmod $B/mqnic_app_ssr/mqnic_app_ssr.ko poll_us=5
dmesg | tail                                # "SSR node 0 of 3, round 4000 ns, ..."
cat /sys/bus/auxiliary/devices/mqnic.app_53535201.0/identity

# 3. PTP: the round id is ToD / round_ns on every node, so the NICs' clocks must
#    agree before ACTIVATE. Both ports of a card share one PHC, so PTP runs on
#    the control port (ctl_iface in ssr.cfg) and disciplines the clock the core
#    reads. ssrd owns it: ptp4l (-H -2; -s unless this node is [cluster]
#    grandmaster) and phc2sys (host clock := PHC). GetStatus reports ptp4l's
#    master_offset / gmIdentity and `ssrctl start` refuses until every node is
#    within ptp_max_offset_ns (50 ns) of one grandmaster.
#    The hosts and the switch are the testbed's (ncs-fabric): ops.host_setup puts
#    every port in its own namespace (fpgaN_p1, fpgaN_p2); ops.tofino_setup
#    --mode domains --manifest prototype/testbed/manifest.yaml programs the two
#    isolated L2 domains; ops.manifest resolve | testbed/render-cfg.py writes
#    the [nodeN] sections of ssr.cfg. ssrd runs in the control port's namespace.
sudo ip netns exec fpga6_p2 $B/control/ssrd --cfg prototype/control/ssr.cfg   # every host, same file

# 4. user space
make -C prototype/control            # ssrd, ssrctl; DEPS=~/opt/ssr-deps (static gRPC) or DEPS= for the distro packages
make -C prototype/bench              # ssr-bench: ssr_dev.c + the driver headers, no gRPC
sudo $B/bench/ssr-bench --monitor 5                       # status once a second, no activation

# 5. one run, all three nodes, the copy path
sudo ssr-bench --mode copy --activate 0x77 --membership 7 --rounds-ahead 2500 \
               --count 10000 --size 256 --interval-us 100
# then the same with --mode zc
```

Order of first checks on hardware, each of which fails on its own if the previous is
wrong: scratch register readback (probe fails otherwise) → identity → `--monitor`
shows `status 0x06` and the round advancing → ACTIVATE on one node alone with
`--membership 1`: it halts with reason 1 at its first evaluation (QUORUM is 2 of the
physical 3, whatever the membership), which proves activation, the proposal DMA
reads, the frames leaving and the halt record → three nodes.

## 6. What `ssr-bench` measures

**A request is one fragment.** `ssr-bench` proposes whole 4032-byte pieces, each
standing for a batch of application requests, and every piece begins with a 64-byte
probe header: `{magic, node, seq, t0, t1}` in the first 32 bytes, then three 6-byte
slots the dataplane fills, then padding. `(node, seq)` names the request on every
node.

**The latency probe** (`ssr_packet.vh`, `CFG_PROBE` at 0x070, `ssr.cfg [cluster]
probe = 1`, the RTL default is off): with the bit set, the sender's dataplane writes
`ts_arrive` (the proposal slot's DMA read finished) and `ts_tx` (the tx engine composed
the frame) into payload bytes 32..43 of every fragment's first beat, and the receiver's
writes `ts_rx` (its rx engine took the header beat) into bytes 44..49 on the way to the
page; every verdict record carries `decide_ts` (the core committed, `ssr_verdict.vh`).
All are `{sec[15:0], ns[31:0]}` of the PHC; offsets in `ssr_regs.h`. The frame header
carries nothing of this: the padding there stays zero, and an application that is not
measuring runs with the bit clear and owns every payload byte.

Seven times per request, all on the PHC (`CLOCK_REALTIME` is phc2sys's mirror of it;
`ssr-bench` reads the PHC's remaining offset once at start from `/dev/ptpN` of the same
PCI device):

| | who writes it | where |
|---|---|---|
| t0 created | the proposing application | the payload |
| t1 handed to `propose()` | the proposing application | the payload |
| t2 NIC read the piece | the proposer's NIC (`ts_arrive`) | the payload |
| t3 frame composed | the proposer's NIC (`ts_tx`) | the payload |
| t4 header beat arrived | the receiver's NIC (`ts_rx`) | the page |
| t5 round committed | the receiver's NIC (`decide_ts`) | the record |
| t6 record seen | the receiving application | its own memory |

A node sees its own requests at t0, t1 and t6 (its own pages are never written back)
and every peer's at all seven, so one node records the other nodes' requests end to
end, on either path (`--mode copy` delivers the payload, and the probe header is the
payload's first 64 bytes). By default the bench runs until ^C and prints one line a
second with that second's rates and percentiles, so it is started on every node and
watched on any; `--count N` runs N requests and prints the whole run's distributions.
`--out FILE` writes one CSV line per request seen either way. The summary prints **commit latency** (t6 - t0 of our own: proposal in, verdict out, through
the NIC and two peers - the paper's number), `propose()`'s own cost, and for the peers'
requests app->nic, nic->wire, hop, rx->decide, decide->app and total, each as
min / p50 / p90 / p99 / p99.9 / max. The control frames' hop is split further by
`ssrctl status`, from `ssr_probe.v`'s registers (0x540): Corundum tx / fabric /
Corundum rx per ordered pair of nodes, differences taken modulo the round because the
readings come from different rounds.

## 6b. Removal under an open file

`mqnic-fw -b` (a hot reload of the bitstream) and `rmmod mqnic` remove the auxiliary
device while ssrd and a bench may still hold `/dev/ssrN` open and the rings mapped.
Until 2026-10-04 the driver freed the device struct, the cdev and the rings in
`remove()` regardless, and the first `close()` afterwards was a general protection
fault in `cdev_put` that left a dead task holding the module (a host reboot was the
only way out). Now (`ssr_drv.h`, LIFETIME): the struct and the ring pages are
reference-counted (the driver plus one per open file); `remove()` marks the device
dead, wakes every sleeper, waits for the file operations in flight (`ssr->life`),
stops the poller, tears the hardware down, drops the DMA mappings while the device
is still there, and leaves the pages to the last `close()`; every later call on an
open file returns `ENODEV`, `poll()` reports `EPOLLHUP`, and a mapping of the rings
keeps pointing at memory that is still the process's own. The cdev is `cdev_alloc()`'d
so the file's final `cdev_put` touches nothing of ours. Still, the clean order is:
stop the benches and ssrd, then reload or reflash.

## 7. Open

- **Interrupt.** The app block has no interrupt line yet; the kernel path polls. When
  the `read()` path's latency matters (it does not for the benchmark, which uses zc),
  wire `DLV` completion into an mqnic event queue.
- **Halt in the data path.** A halt is visible only through `GET_STATUS`; `read()` keeps
  waiting for a record that will not come. A halted core should wake readers with
  `EIO`. Not done; the benchmark's `--monitor` shows it.
- **Membership is a prefix.** `start()` builds `membership` as the first `replica_num`
  nodes. The control plane's `RunConfig` has no node list; when it grows one, pass it
  through.
- **Not yet measured on hardware.** Every number here is from the simulator.
