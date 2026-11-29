#!/usr/bin/env python3
"""
Cocotb driver model for the Synsus Corundum application dataplane.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from enum import IntFlag, IntEnum
from typing import Any

from cocotb.log import SimLog
from cocotb.triggers import Timer
from cocotb.utils import get_sim_time

import mqnic
import synsus_verdict
import synsus_packet


# ----------------------------------------------------------
# The register map: rtl/synsus_csr.v, one 4 KiB page. kernel/synsus_regs.h and this
# block are copies of its header; keep all three in step.
# ----------------------------------------------------------

SYNSUS_RB_TYPE     = 0x53535201
SYNSUS_RB_VERSION  = 0x00000A00   # docs/simplify.md batch 3; the sound set in the ack, docs/count_ack.md 13

# identity and build geometry
REG_TYPE        = 0x000
REG_VERSION     = 0x004
REG_NEXT_PTR    = 0x008
REG_SCRATCH     = 0x00C
REG_NODE        = 0x010   # [7:0] this node's id, [15:8] node count
REG_ROUND_NS    = 0x014
REG_GEOMETRY    = 0x018   # node_count | region_shift<<8 | pay_depth_log2<<16 (configured) | ver_depth_log2<<24
REG_PAGE_BYTES  = 0x01C
REG_FAULT       = 0x020   # sticky: an internal contract broke (synsus_csr.v, FAULT BITS)
REG_BUILD       = 0x024   # settle_ns | eval_settle_cycles<<8 | clk_mhz<<16 | line_rate_gbps<<24
REG_LIMITS      = 0x028   # staging slots [15:0] | proposal slots<<16 | max frags per round<<24
REG_LIMITS2     = 0x02C   # max region shift | max payload depth log2<<8 | max pipeline depth<<16 | max nodes<<24

# the cluster and the round: written by the control plane before the first
# activation, only while CORE_CONTROL.enable is 0 and CORE_STATUS.running has
# dropped; final numbers, nothing is derived on the FPGA. Reset to the AU200
# build (node 0 of 3, 4000 ns).
REG_CFG_NODE            = 0x040   # [7:0] node id, [15:8] node count
REG_CFG_QUORUM          = 0x044   # [3:0]
REG_CFG_SRC_MAC_LO      = 0x048   # bytes 2..5
REG_CFG_SRC_MAC_HI      = 0x04C   # [15:0] bytes 0..1
REG_CFG_ROUND_NS        = 0x050
REG_CFG_ROUNDS_PER_SEC  = 0x054   # 1e9 / round_ns
REG_CFG_TX_START_NS     = 0x058   # our control frame leaves here
REG_CFG_CTRL_DEADLINE_NS = 0x05C  # peers' control frames in by; R is decided here in R+D
REG_CFG_PAY_CUTOFF_NS   = 0x060   # no fragment starts at or after
REG_CFG_PACE_PERIOD     = 0x064   # [15:0] cycles from one fragment's start to the next one's
REG_CFG_PAY_GAP         = 0x068   # [15:0] cycles control frame -> first fragment
REG_CFG_FRAGS_PER_ROUND = 0x06C   # [7:0]
REG_CFG_PROBE           = 0x070   # bit 0: the latency probe into every fragment's payload
REG_CFG_PAY_GEOMETRY    = 0x074   # [4:0] region shift, [12:8] payload depth log2; core and delivery off
REG_CFG_PIPE_DEPTH      = 0x078   # [1:0] D, the pipeline depth (docs/pipeline.md); clamped to LIMITS2[23:16]
REG_CFG_PAY_PRE_END_NS  = 0x07C   # fragments may start in [16, this) before our control frame; 0 = off
REG_CFG_ROUND_OFFSET_LO = 0x080   # O: round_id = PHC ns / round_ns + O (docs/run_timebase.md 6)
REG_CFG_ROUND_OFFSET_HI = 0x084

# latency probes (synsus_probe.v), read-only ToDs {sec16 in HI, ns32 in LO}
REG_TX_CTRL_TOD_LO      = 0x540
REG_TX_MAC_TOD_LO       = 0x548
REG_RX_PROBE_BASE       = 0x550   # + 16k: RX_MAC_TOD_LO (+0), RX_LADDER_TOD_LO (+8); ns only since 0xA00

# consensus (synsus_core)
REG_CORE_CONTROL      = 0x100   # bit 0 enable; W bit 1 activate, bit 2 reboot (one-shot)
REG_CORE_STATUS       = 0x104   # bit 0 halted, 1 timing armed, 2 time valid, 3 activation pending, 4 excludes self, 5 running, 6 watchdog
REG_CFG_RUN_ID        = 0x108
REG_CFG_MEMBERSHIP    = 0x10C
REG_CFG_EFF_ROUND_LO  = 0x110
REG_CFG_EFF_ROUND_HI  = 0x114
REG_CUR_ROUND_LO      = 0x118
REG_CUR_ROUND_HI      = 0x11C
REG_CUR_RUN_ID        = 0x120
REG_CUR_SOUND_SET     = 0x124
REG_CUR_MEMBERSHIP    = 0x128
REG_HALT_REASON       = 0x140
REG_HALT_ROUND_LO     = 0x144
REG_HALT_ROUND_HI     = 0x148
REG_HALT_WITNESS      = 0x14C   # who agreed with us in the failed evaluation
REG_HALT_MEMBERSHIP   = 0x150
REG_HALT_SOUND_SET    = 0x154   # [7:0] the set it produced, [15:8] the one it compared under
REG_HALT_SELF_ACK_LO  = 0x158   # our ack vector at the halt in plain counts, 0 outside HALT_SOUND_SET[15:8] (the wire: count + 1) (about HALT_ROUND, HALT_ROUND - D for a time fault), nodes 0..3 (node k at [8k +: 8])
REG_HALT_SELF_ACK_HI  = 0x15C   # nodes 4..7
REG_CORE_WATCHDOG     = 0x12C   # [23:0] rounds without a kick before a running node leaves (0 off)
REG_CORE_KICK         = 0x130   # W: any write restarts the watchdog

# the proposal ring (synsus_proposal_dma_reader). The host owns a ring of
# 2**depth_log2 entries of one page each. To propose it writes entries at its
# producer index and then writes the new index to PRODUCER: one MMIO write, the
# doorbell. CONSUMER says how many entries are whole on the NIC. With local
# delivery an entry stays the host's until its round is decided: every commit
# record says which entries its round sent (own_first + frag_count[self]), and
# NEXT is the next entry to start on the wire (docs/local_delivery.md).
REG_PROP_CONTROL      = 0x200   # bit 0 enable; W bit 1 flush, bit 2 clear error (one-shot)
REG_PROP_STATUS       = 0x204   # bit 0 enabled, 1 idle, 2 error, 3 pending
REG_PROP_ERROR_CODE   = 0x208
REG_PROP_DEPTH_LOG2   = 0x20C
REG_PROP_BASE_LO      = 0x210
REG_PROP_BASE_HI      = 0x214
REG_PROP_PRODUCER     = 0x218
REG_PROP_CONSUMER     = 0x21C
REG_PROP_FETCH        = 0x220
REG_PROP_INFLIGHT     = 0x224
REG_PROP_NEXT         = 0x228   # the ring index of the next entry to start on the wire (local delivery)

# delivery: two host rings - pages as they arrive, verdict records when a round
# is decided
REG_DLV_CONTROL       = 0x300   # bit 0 payload DMA, bit 1 verdict DMA
REG_DLV_STATUS        = 0x304   # [7:0] unit_idle, [15:8] tag high water
REG_PAY_BASE_LO       = 0x308
REG_PAY_BASE_HI       = 0x30C
REG_VER_BASE_LO       = 0x310
REG_VER_BASE_HI       = 0x314
REG_SEQ_LO            = 0x318
REG_SEQ_HI            = 0x31C

# counters, all read-only and free-running
REG_ROUND_COUNT_LO    = 0x400
REG_ROUND_COUNT_HI    = 0x404
REG_COMMIT_COUNT_LO   = 0x408
REG_COMMIT_COUNT_HI   = 0x40C
REG_HALT_COUNT        = 0x410
REG_TIME_FAULT_COUNT  = 0x414

TX_COUNTERS = {
    "tx_ctrl_frames": 0x440, "tx_pay_frames": 0x444, "tx_empty": 0x448, "tx_overrun": 0x44C,
    "tx_missed": 0x450, "tx_host_frames": 0x454,   # (0x458..0x464 TX_CPL_*: gone in 0xA00)
}
RX_COUNTERS = {
    "rx_frames": 0x480, "rx_accept": 0x484, "rx_ctrl": 0x488, "rx_malformed": 0x48C,
    "rx_ctrl_late": 0x490, "rx_window_drop": 0x494, "rx_member_drop": 0x498,
    "rx_sound_drop": 0x49C, "rx_run_drop": 0x4A0, "rx_round_drop": 0x4A4,
    "rx_stall": 0x4A8, "rx_host_frames": 0x4AC, "rx_ack_disagree": 0x4B0,
}
REG_PROP_READS        = 0x4C0
REG_PROP_READ_ERRORS  = 0x4C4
DLV_COUNTERS = {
    "stage_push": 0x500, "stage_full": 0x504, "pay_desc": 0x508, "pay_cpl": 0x50C,
    "pay_err": 0x510, "pay_starve": 0x514, "pres_late": 0x51C,
    "pres_err": 0x520, "pres_err_miss": 0x524, "verdict_records": 0x528,
    "verdict_err": 0x52C, "verdict_overflow": 0x530, "verdict_stale": 0x534,
}

CORE_CTRL_ENABLE   = 0x1
CORE_CTRL_ACTIVATE = 0x2
CORE_CTRL_REBOOT   = 0x4

# ----------------------------------------------------------
#           Helper functions
# ----------------------------------------------------------

def _validate_u32(value: int, name: str) -> None:
    if not (0 <= value <= 0xFFFFFFFF):
        raise ValueError(f"{name} must be a 32-bit unsigned integer, got {value}")

def _validate_u64(value: int, name: str) -> None:
    if not (0 <= value <= 0xFFFFFFFFFFFFFFFF):
        raise ValueError(f"{name} must be a 64-bit unsigned integer, got {value}")

async def poll_register(read_func: Callable[[], Any], condition_func: Callable[[Any], bool], *, timeout_polls: int = 10000, what: str = "register") -> Any:
    for poll_count in range(timeout_polls):
        value = await read_func()
        if condition_func(value):
            return value
        await Timer(100, units="ns")  # wait before next poll
    raise SynsusTimeoutError(f"Timeout while polling {what} after {timeout_polls} polls")

# ----------------------------------------------------------
#                   Bit definitions
# ----------------------------------------------------------
class ProposalControl(IntFlag):
    ENABLE      = 1 << 0     # a level
    FLUSH       = 1 << 1     # one-shot
    CLEAR_ERROR = 1 << 2     # one-shot

class ProposalStatus(IntFlag):
    ENABLED     = 1 << 0
    IDLE        = 1 << 1     # no read in flight
    ERROR       = 1 << 2
    PENDING     = 1 << 3     # a flush or clear_error not yet carried out

class DeliveryControl(IntFlag):
    PAYLOAD     = 1 << 0
    VERDICT     = 1 << 1

class CoreStatus(IntFlag):
    HALTED           = 1 << 0
    TIMING_ARMED     = 1 << 1
    TIME_VALID       = 1 << 2
    ACTIVATE_PENDING = 1 << 3     # a configuration waits for its effective round
    EXCLUDES_SELF    = 1 << 4     # the last activation named a membership without this node
    RUNNING          = 1 << 5     # in a run, on the wire; drops at the boundary after enable clears
    WATCHDOG         = 1 << 6     # the watchdog ended the last run

# HALT_REASON (synsus_core)
HALT_NONE            = 0
HALT_NO_AGREED_ROW   = 1     # fewer than a quorum of witnesses
HALT_TIME_FAULT      = 6     # (2..5 retired: never reported)


@dataclass(frozen=True)
class HaltRecord:
    """The HALT_* registers: what the failed evaluation saw."""
    reason: int
    round_id: int
    witness: int        # who agreed with us, ourselves included
    membership: int
    sound_set: int      # the set the evaluation produced
    sound_set_before: int   # the set it compared under
    self_ack: tuple[int, ...] = ()   # our ack vector about the halted round (round_id - D after
                                     # a time fault): the row the control plane's recovery reads
                                     # (verify/README.md)

# ----------------------------------------------------------
#                   Data structures
# ----------------------------------------------------------
class SynsusDeviceState(IntEnum):
    UNINITIALIZED = 0
    PROBED  = 1
    OPENED  = 2
    RUNNING = 3

@dataclass(frozen=True)
class SynsusIdentity:
    """What the bitstream says about itself (NODE, ROUND_NS)."""
    node_id: int
    node_count: int
    round_ns: int

@dataclass(frozen=True)
class DeliveryGeometry:
    """What the driver reads out of GEOMETRY / PAGE_BYTES instead of being
    built against the bitstream's parameters."""
    node_count: int
    region_shift: int
    pay_depth_log2: int
    ver_depth_log2: int
    page_bytes: int

    @property
    def region_bytes(self) -> int:
        return 1 << self.region_shift

    @property
    def slot_bytes(self) -> int:
        """One round's worth of regions: N * REGION."""
        return self.node_count * self.region_bytes

    @property
    def payload_ring_bytes(self) -> int:
        return self.slot_bytes << self.pay_depth_log2

    @property
    def verdict_ring_bytes(self) -> int:
        return synsus_verdict.RECORD_BYTES << self.ver_depth_log2


@dataclass(frozen=True)
class DeliveredRound:
    """A decided round as the host sees it: the record, and the pages the
    record says may be read - already checked against their own headers."""
    record: synsus_verdict.VerdictRecord
    pages: dict[int, list[bytes]]      # node -> [payload of frag 0, frag 1, ...]
    lost_nodes: list[int]
    sim_time_ns: float = 0.0

# ----------------------------------------------------------
#           Error
# ----------------------------------------------------------
class SynsusError(Exception):
    """Synsus auxiliary driver error"""

class SynsusStateError(SynsusError):
    """Synsus auxiliary driver state error"""

class SynsusProbeError(SynsusError):
    """Synsus auxiliary driver probe error"""

class SynsusTimeoutError(SynsusError):
    """Synsus auxiliary driver timeout error"""

class SynsusHardwareError(SynsusError):
    """Synsus auxiliary driver hardware error"""

# ----------------------------------------------------------
#       Utility functions
# ----------------------------------------------------------

# -----------------------------------------------------------------------------
#                   Proposal queue
# -----------------------------------------------------------------------------
@dataclass(frozen=True)
class ProposalResult:
    first: int          # absolute index of the first entry posted
    count: int
    consumer: int       # CONSUMER when propose() returned


class ProposalRing:
    """
    Host -> NIC. A ring of one-page entries in host memory, read by the NIC.

    Proposing is: wait for room (producer - consumer < depth), write the
    entries at the producer index, ring the doorbell. The NIC reads up to
    P_PROP_MAX_INFLIGHT (16) entries at a time and sends them in ring order.
    """
    def __init__(self, device: "SynsusDevice") -> None:
        self.device = device
        self.log = SimLog("cocotb.synsus_dataplane.proposal_ring")

        self.rb = device._rb
        self._opened = False

        self._slot_len = 0
        self._depth_log2 = 0
        self._region: Any = None
        self._producer = 0          # free-running, like the NIC's own indices

    def _require_open(self) -> None:
        if not self._opened:
            raise SynsusStateError("ProposalRing is not opened")

    @property
    def slot_len(self) -> int:
        self._require_open()
        return self._slot_len

    @property
    def depth(self) -> int:
        self._require_open()
        return 1 << self._depth_log2

    @property
    def producer(self) -> int:
        return self._producer

    # ---- registers ------------------------------------------------------------
    async def read_status(self) -> ProposalStatus:
        return ProposalStatus(int(await self.rb.read_dword(REG_PROP_STATUS)) & 0xF)

    async def read_consumer(self) -> int:
        return int(await self.rb.read_dword(REG_PROP_CONSUMER))

    async def read_next(self) -> int:
        return int(await self.rb.read_dword(REG_PROP_NEXT))

    async def read_fetch(self) -> int:
        return int(await self.rb.read_dword(REG_PROP_FETCH))

    async def read_error_code(self) -> int:
        return int(await self.rb.read_dword(REG_PROP_ERROR_CODE))

    async def _control(self, bits: ProposalControl) -> None:
        await self.rb.write_dword(REG_PROP_CONTROL, int(bits))

    async def _wait_not_pending(self, timeout_polls: int = 10000) -> None:
        await poll_register(lambda: self.rb.read_dword(REG_PROP_STATUS),
                            lambda x: not (x & ProposalStatus.PENDING),
                            timeout_polls=timeout_polls, what="proposal flush / clear_error")

    # ---- lifecycle --------------------------------------------------------------
    async def open(self, *, depth_log2: int = 4) -> None:
        self.log.info("Opening ProposalRing")
        if self._opened:
            raise RuntimeError("ProposalRing is already opened")
        if not 1 <= depth_log2 <= 16:
            raise ValueError("depth_log2 must be 1..16")

        # An entry is a page: PAGE_BYTES.
        self._slot_len = int(await self.rb.read_dword(REG_PAGE_BYTES))
        if self._slot_len != synsus_packet.FRAME_BYTES:
            raise RuntimeError(f"ProposalRing entry is {self._slot_len} bytes, expected {synsus_packet.FRAME_BYTES}")

        self._depth_log2 = depth_log2
        self._region = self.device.alloc_dma_region(self._slot_len << depth_log2, fill=0x00)
        base = self._region.get_absolute_address(0)
        if base & (self._slot_len - 1):
            raise RuntimeError("the proposal ring must be page aligned")

        await self.rb.write_dword(REG_PROP_BASE_LO, base & 0xFFFFFFFF)
        await self.rb.write_dword(REG_PROP_BASE_HI, (base >> 32) & 0xFFFFFFFF)
        await self.rb.write_dword(REG_PROP_DEPTH_LOG2, depth_log2)
        # Start from wherever the NIC is: after a reset both are 0, but a
        # re-open must not re-send or skip.
        self._producer = await self.read_consumer()
        await self.rb.write_dword(REG_PROP_PRODUCER, self._producer)
        await self._control(ProposalControl.ENABLE)

        self._opened = True
        self.log.info("ProposalRing opened: %d entries of %d bytes at 0x%x", 1 << depth_log2, self._slot_len, base)

    async def close(self) -> None:
        self._require_open()
        await self._control(ProposalControl(0))
        self._opened = False
        self._region = None

    def _on_parent_reset(self) -> None:
        self._opened = False
        self._region = None

    # ---- the entry layout ---------------------------------------------------
    # An entry has the same shape as the frame it becomes (synsus_packet.vh, "A
    # PROPOSAL ENTRY HAS THE SAME SHAPE AS A FRAME"): slot_len bytes, of which
    # the first OFF_PAYLOAD (64) are left empty for synsus_tx_engine's header and the
    # rest carry one piece of at most FRAG_BYTES (960). The host therefore
    # cuts its byte stream at 960, not at 1024; the 64 bytes are padding on
    # purpose, so that a proposal entry, a wire frame and a delivered page are
    # one layout.
    @staticmethod
    def pieces_of(stream: bytes) -> list[bytes]:
        """Cut a byte stream into the <= FRAG_BYTES pieces that go into entries."""
        return synsus_packet.fragment(bytes(stream))

    def build_entry(self, piece: bytes) -> bytes:
        """One slot-sized entry: an empty header beat, the piece at OFF_PAYLOAD,
        zero-padded to the slot. A piece longer than FRAG_BYTES does not fit."""
        self._require_open()
        if not 1 <= len(piece) <= synsus_packet.FRAG_BYTES:
            raise ValueError(f"a proposal piece carries 1..{synsus_packet.FRAG_BYTES} bytes, not {len(piece)}")
        entry = bytearray(self._slot_len)
        entry[synsus_packet.OFF_PAYLOAD:synsus_packet.OFF_PAYLOAD + len(piece)] = piece
        return bytes(entry)

    # ---- high-level API -----------------------------------------------------
    async def propose(self, pieces: list[bytes], *,
                      wait: bool = True,
                      timeout_polls: int = 10000) -> ProposalResult:
        """Post one entry per piece and ring the doorbell. Each piece is
        1..FRAG_BYTES bytes and goes out as one fragment (a short piece is
        zero-padded on the wire; the application frames its own proposals
        inside the stream). With wait, return once every entry is on the NIC
        (CONSUMER has passed them) - not once they are on the wire."""
        self._require_open()
        if not pieces:
            raise ValueError("No pieces provided for proposal")
        depth = 1 << self._depth_log2
        if len(pieces) > depth:
            raise ValueError(f"{len(pieces)} pieces do not fit a ring of {depth}")

        # Room: producer - consumer < depth, counted mod 2**32.
        consumer = await poll_register(
            self.read_consumer,
            lambda c: ((self._producer - c) & 0xFFFFFFFF) + len(pieces) <= depth,
            timeout_polls=timeout_polls, what="room in the proposal ring")

        first = self._producer
        for i, piece in enumerate(pieces):
            off = ((first + i) & (depth - 1)) * self._slot_len
            self._region[off:off + self._slot_len] = self.build_entry(piece)
        self._producer = (first + len(pieces)) & 0xFFFFFFFF
        await self.rb.write_dword(REG_PROP_PRODUCER, self._producer)

        if wait:
            consumer = await poll_register(
                self.read_consumer,
                lambda c: ((self._producer - c) & 0xFFFFFFFF) == 0,
                timeout_polls=timeout_polls, what="proposal reads")
            status = await self.read_status()
            if status & ProposalStatus.ERROR:
                raise SynsusHardwareError(f"proposal read failed: status={status}, "
                                       f"code={await self.read_error_code()}, consumer={consumer}")
        return ProposalResult(first=first, count=len(pieces), consumer=consumer)

    async def propose_stream(self, stream: bytes, **kw) -> ProposalResult:
        """The application's byte stream for a round, cut at FRAG_BYTES."""
        return await self.propose(self.pieces_of(stream), **kw)

    async def clear_error(self) -> None:
        """After a failed read: the NIC re-reads the failed entry and every
        entry after it, in order. Nothing to re-post."""
        self._require_open()
        await self._control(ProposalControl.ENABLE | ProposalControl.CLEAR_ERROR)
        await self._wait_not_pending()

    async def flush(self) -> None:
        """Drop every posted entry that is not yet on the wire. Costs the round
        in progress if it had announced fragments; do it with the core stopped.
        Entries posted before this returns are flushed too."""
        self._require_open()
        await self._control(ProposalControl.ENABLE | ProposalControl.FLUSH)
        await self._wait_not_pending()


# -----------------------------------------------------------------------------
#                   Delivery
# -----------------------------------------------------------------------------
class Delivery:
    """
    NIC -> host, speculatively. Two rings in host memory, both allocated here
    and handed to the hardware by base address:

      - the PAYLOAD ring: one region per (round mod 2**pay_depth_log2, node),
        one page per fragment, written as fragments ARRIVE, D rounds and a
        control period before anyone knows whether the round commits;
      - the VERDICT ring: one 64-byte record per decided round, written after
        every page of that round has landed (the hardware's fence), saying
        which regions may be read.

    The host polls the verdict ring for the next seq. A record is the ONLY
    permission to read a region; a page carries its frame header on top so it
    can be checked against the record rather than trusted.
    """
    def __init__(self, device: "SynsusDevice") -> None:
        self.device = device
        self.log = SimLog("cocotb.synsus_dataplane.delivery")
        self.rb = device._rb

        self._opened = False
        self._geometry: DeliveryGeometry | None = None
        self._pay_region: Any = None
        self._ver_region: Any = None
        self._next_seq = 0

    def _require_open(self) -> None:
        if not self._opened:
            raise SynsusStateError("Delivery is not opened")

    @property
    def geometry(self) -> DeliveryGeometry:
        self._require_open()
        assert self._geometry is not None
        return self._geometry

    async def read_geometry(self) -> DeliveryGeometry:
        g = int(await self.rb.read_dword(REG_GEOMETRY))
        page = int(await self.rb.read_dword(REG_PAGE_BYTES))
        return DeliveryGeometry(node_count=g & 0xFF, region_shift=(g >> 8) & 0xFF,
                                pay_depth_log2=(g >> 16) & 0xFF, ver_depth_log2=(g >> 24) & 0xFF,
                                page_bytes=page)

    async def read_seq(self) -> int:
        lo = int(await self.rb.read_dword(REG_SEQ_LO))
        hi = int(await self.rb.read_dword(REG_SEQ_HI))
        return (hi << 32) | lo

    async def read_counters(self) -> dict[str, int]:
        return {name: int(await self.rb.read_dword(reg)) for name, reg in DLV_COUNTERS.items()}

    async def read_fault(self) -> int:
        """FAULT: non-zero means an internal contract broke somewhere."""
        return int(await self.rb.read_dword(REG_FAULT))

    async def open(self) -> None:
        """Read the geometry, allocate both rings, program their bases. The
        enables stay off until start()."""
        if self._opened:
            raise RuntimeError("Delivery is already opened")

        self._geometry = await self.read_geometry()
        g = self._geometry
        if g.page_bytes != synsus_packet.FRAME_BYTES:
            raise RuntimeError(f"PAGE_BYTES {g.page_bytes} does not match synsus_packet.FRAME_BYTES {synsus_packet.FRAME_BYTES}")
        if g.node_count == 0 or g.region_shift < synsus_packet.PAGE_SHIFT:
            raise RuntimeError(f"implausible delivery geometry: {g}")

        self._pay_region = self.device.alloc_dma_region(g.payload_ring_bytes, fill=0x00)
        self._ver_region = self.device.alloc_dma_region(g.verdict_ring_bytes, fill=0x00)
        pay_base = self._pay_region.get_absolute_address(0)
        ver_base = self._ver_region.get_absolute_address(0)
        if pay_base & (g.page_bytes - 1) or ver_base & (synsus_verdict.RECORD_BYTES - 1):
            raise RuntimeError("ring bases must be page / record aligned")

        await self.rb.write_dword(REG_PAY_BASE_LO, pay_base & 0xFFFFFFFF)
        await self.rb.write_dword(REG_PAY_BASE_HI, (pay_base >> 32) & 0xFFFFFFFF)
        await self.rb.write_dword(REG_VER_BASE_LO, ver_base & 0xFFFFFFFF)
        await self.rb.write_dword(REG_VER_BASE_HI, (ver_base >> 32) & 0xFFFFFFFF)

        self._next_seq = await self.read_seq()
        self._opened = True
        self.log.info("Delivery opened: %s, payload ring %d bytes at 0x%x, verdict ring %d bytes at 0x%x, next seq %d",
                      g, g.payload_ring_bytes, pay_base, g.verdict_ring_bytes, ver_base, self._next_seq)

    async def start(self) -> None:
        self._require_open()
        await self.rb.write_dword(REG_DLV_CONTROL, int(DeliveryControl.PAYLOAD | DeliveryControl.VERDICT))

    async def stop(self) -> None:
        self._require_open()
        await self.rb.write_dword(REG_DLV_CONTROL, 0)

    async def close(self) -> None:
        if self._opened:
            await self.stop()
        self._opened = False
        self._pay_region = None
        self._ver_region = None

    def _on_parent_reset(self) -> None:
        self._opened = False
        self._pay_region = None
        self._ver_region = None

    # ---- reading what the hardware wrote ----
    def read_record(self, seq: int) -> synsus_verdict.VerdictRecord:
        self._require_open()
        off = synsus_verdict.record_offset(seq, verdict_depth_log2=self.geometry.ver_depth_log2)
        return synsus_verdict.decode(bytes(self._ver_region[off:off + synsus_verdict.RECORD_BYTES]))

    def read_page(self, round_id: int, node: int, frag_idx: int) -> bytes:
        """The whole page: 64 bytes of frame header, then the payload."""
        self._require_open()
        g = self.geometry
        off = synsus_verdict.page_offset(round_id, node, frag_idx, node_count=g.node_count,
                                     region_shift=g.region_shift, host_depth_log2=g.pay_depth_log2)
        return bytes(self._pay_region[off:off + g.page_bytes])

    def read_payload(self, round_id: int, node: int, frag_idx: int, *, verify: bool = True) -> bytes:
        """The payload of one fragment, checked against the header on its page."""
        page = self.read_page(round_id, node, frag_idx)
        hdr = synsus_packet.decode(page)
        if verify:
            if hdr.kind != synsus_packet.KIND_PAYLOAD or hdr.round_id != round_id \
                    or hdr.node_id != node or hdr.frag_idx != frag_idx:
                raise SynsusHardwareError(
                    f"page (round {round_id}, node {node}, frag {frag_idx}) carries a header for "
                    f"kind {hdr.kind} round {hdr.round_id} node {hdr.node_id} frag {hdr.frag_idx}")
        return page[synsus_packet.OFF_PAYLOAD:synsus_packet.OFF_PAYLOAD + hdr.length]

    async def recv(self, *, timeout_polls: int = 10000, interval_ns: int = 200) -> DeliveredRound:
        """Wait for the next verdict record and assemble the round it decides:
        pages 0..frag_count[k]-1 of every node whose copy here is intact.
        Committed pages whose DMA failed are reported as lost."""
        self._require_open()
        seq = self._next_seq
        for _ in range(timeout_polls):
            rec = self.read_record(seq)
            # The ring entry is stale until the hardware's seq catches up; the
            # record's own seq field is the freshness proof.
            if rec.seq == seq and (await self.read_seq()) > seq:
                break
            await Timer(interval_ns, units="ns")
        else:
            raise SynsusTimeoutError(f"no verdict record with seq {seq} after {timeout_polls} polls")

        pages: dict[int, list[bytes]] = {}
        # A halt / leave / join is a record of its own kind with no pages
        # (its frag_counts are a halt's row, not pages to read).
        for node in (rec.readable_nodes() if rec.is_commit else []):
            if node == rec.self_index:
                continue    # our own region is never written: the host proposed those bytes
            pages[node] = [self.read_payload(rec.round_id, node, f) for f in range(rec.frag_counts[node])]
        self._next_seq = seq + 1
        return DeliveredRound(record=rec, pages=pages, lost_nodes=rec.lost_nodes(),
                              sim_time_ns=get_sim_time("ns"))

# -----------------------------------------------------------------------------
#            Consensus core
# -----------------------------------------------------------------------------
class ConsensusCore:
    """synsus_core, through its registers in synsus_csr (0x100, 0x140)."""
    def __init__(self, device: "SynsusDevice") -> None:
        self.device = device
        self.log = SimLog("cocotb.synsus_dataplane.synsus_core")
        self.rb = device._rb
        self._last_run_id = 0

    async def read_status(self) -> CoreStatus:
        return CoreStatus(int(await self.rb.read_dword(REG_CORE_STATUS)) & 0x7F)

    async def read_halt(self) -> bool:
        return bool(await self.read_status() & CoreStatus.HALTED)

    async def read_run_id(self) -> int:
        return int(await self.rb.read_dword(REG_CUR_RUN_ID))

    async def read_sound_set(self) -> int:
        return int(await self.rb.read_dword(REG_CUR_SOUND_SET)) & 0xFF

    async def read_round_id(self) -> int:
        lo = int(await self.rb.read_dword(REG_CUR_ROUND_LO))
        hi = int(await self.rb.read_dword(REG_CUR_ROUND_HI))
        return (hi << 32) | lo

    async def read_commit_count(self) -> int:
        lo = int(await self.rb.read_dword(REG_COMMIT_COUNT_LO))
        hi = int(await self.rb.read_dword(REG_COMMIT_COUNT_HI))
        return (hi << 32) | lo

    async def read_halt_reason(self) -> int:
        return int(await self.rb.read_dword(REG_HALT_REASON))

    async def read_halt_record(self) -> HaltRecord:
        lo = int(await self.rb.read_dword(REG_HALT_ROUND_LO))
        hi = int(await self.rb.read_dword(REG_HALT_ROUND_HI))
        sound = int(await self.rb.read_dword(REG_HALT_SOUND_SET))
        ack = (int(await self.rb.read_dword(REG_HALT_SELF_ACK_HI)) << 32) | int(await self.rb.read_dword(REG_HALT_SELF_ACK_LO))
        return HaltRecord(reason=await self.read_halt_reason(), round_id=(hi << 32) | lo,
                          witness=int(await self.rb.read_dword(REG_HALT_WITNESS)) & 0xFF,
                          membership=int(await self.rb.read_dword(REG_HALT_MEMBERSHIP)) & 0xFF,
                          sound_set=sound & 0xFF, sound_set_before=(sound >> 8) & 0xFF,
                          self_ack=tuple((ack >> (8 * k)) & 0xFF for k in range(8)))

    async def read_halt_count(self) -> int:
        return int(await self.rb.read_dword(REG_HALT_COUNT))

    async def read_round_count(self) -> int:
        lo = int(await self.rb.read_dword(REG_ROUND_COUNT_LO))
        hi = int(await self.rb.read_dword(REG_ROUND_COUNT_HI))
        return (hi << 32) | lo

    async def read_tx_counters(self) -> dict[str, int]:
        return {name: int(await self.rb.read_dword(reg)) for name, reg in TX_COUNTERS.items()}

    async def read_rx_counters(self) -> dict[str, int]:
        return {name: int(await self.rb.read_dword(reg)) for name, reg in RX_COUNTERS.items()}

    async def activate(self, *, run_id: int, membership: int, effective_round: int = 0x100) -> None:
        """Install a configuration and activate at the next boundary at or
        after effective_round. CONTROL = enable | activate; activate is a
        pulse, enable is a level."""
        _validate_u32(run_id, "run_id")
        _validate_u32(membership, "membership")
        await self.rb.write_dword(REG_CFG_RUN_ID, run_id)
        await self.rb.write_dword(REG_CFG_MEMBERSHIP, membership)
        await self.rb.write_dword(REG_CFG_EFF_ROUND_LO, effective_round & 0xFFFFFFFF)
        await self.rb.write_dword(REG_CFG_EFF_ROUND_HI, (effective_round >> 32) & 0xFFFFFFFF)
        await self.rb.write_dword(REG_CORE_CONTROL, CORE_CTRL_ENABLE | CORE_CTRL_ACTIVATE)
        self._last_run_id = run_id
        self.log.info("ConsensusCore activation requested: run_id=0x%x membership=0x%02x effective round %d",
                      run_id, membership, effective_round)

    async def reboot(self) -> None:
        await self.rb.write_dword(REG_CORE_CONTROL, CORE_CTRL_ENABLE | CORE_CTRL_REBOOT)

    async def disable(self, *, timeout_polls: int = 10000) -> None:
        """Clear the enable. A running node leaves at the next round boundary
        (a clean leave: its round finishes, then it is silent); wait for
        RUNNING to drop, as the driver does before it touches the 0x040 block,
        which synsus_csr refuses until then."""
        await self.rb.write_dword(REG_CORE_CONTROL, 0)
        await poll_register(lambda: self.rb.read_dword(REG_CORE_STATUS),
                            lambda x: not (int(x) & CoreStatus.RUNNING),
                            timeout_polls=timeout_polls, what="the run ending at a round boundary")

    async def wait_running(self, *, run_id: int | None = None, timeout_polls: int = 10000) -> None:
        """Running: the run id the config named is installed (the one given, or
        the last activate()'s), the activation is no longer pending and the
        node is not halted."""
        want = self._last_run_id if run_id is None else run_id
        try:
            await poll_register(lambda: self.rb.read_dword(REG_CUR_RUN_ID),
                                lambda x: int(x) == want,
                                timeout_polls=timeout_polls, what=f"activation of run 0x{want:x}")
            await poll_register(lambda: self.rb.read_dword(REG_CORE_STATUS),
                                lambda x: not (int(x) & CoreStatus.ACTIVATE_PENDING),
                                timeout_polls=timeout_polls, what="activation no longer pending")
        except SynsusTimeoutError as exc:
            raise SynsusTimeoutError(f"ConsensusCore never activated run 0x{want:x}") from exc
        await self.assert_not_halted()

    async def recover(self, *, run_id: int, membership: int, effective_round: int) -> HaltRecord:
        """What a driver does after a halt: read the halt record, reboot the
        core (clears the halt, drops the pipeline), install a FRESH run id and
        activate. The caller decides run_id and membership from the record."""
        rec = await self.read_halt_record()
        await self.reboot()
        await self.activate(run_id=run_id, membership=membership, effective_round=effective_round)
        return rec

    async def wait_halt(self, *, timeout_polls: int = 10000) -> bool:
        try:
            await poll_register(lambda: self.rb.read_dword(REG_CORE_STATUS),
                                lambda x: int(x) & CoreStatus.HALTED,
                                timeout_polls=timeout_polls, what="consensus halt")
            return True
        except SynsusTimeoutError:
            return False

    async def assert_not_halted(self) -> None:
        if await self.read_halt():
            raise SynsusHardwareError(f"ConsensusCore is halted, reason {await self.read_halt_reason()}")

    async def _diagnose(self) -> str:
        return (f"ConsensusCore: status={await self.read_status()!r} run_id={await self.read_run_id()} "
                f"sound_set=0x{await self.read_sound_set():02x} round={await self.read_round_id()} "
                f"commits={await self.read_commit_count()} halt_reason={await self.read_halt_reason()}")

# -----------------------------------------------------------------------------
#               Top-level Synsus auxiliary-driver model
# -----------------------------------------------------------------------------

class SynsusDevice:
    """
    Cocotb model of the Synsus auxiliary application driver.
    """

    def __init__(self) -> None:
        self.log = SimLog("cocotb.synsus_dataplane")

        self._state = SynsusDeviceState.UNINITIALIZED

        # Resources borrowed from the already initialized parent MQNIC driver.
        self.mdev: Any = None
        self.mem_pool: Any = None
        self.app_hw_regs: Any = None
        self._reg_blks: Any = None

        # Synsus child objects created by probe().
        self._proposal: ProposalRing | None = None
        self._delivery: Delivery | None = None

        self._bound = False
        self._consensus: ConsensusCore | None = None

    @property
    def state(self) -> SynsusDeviceState:
        return self._state

    @property
    def proposal(self) -> ProposalRing:
        if self._proposal is None:
            raise RuntimeError("ProposalRing is not initialized")
        return self._proposal

    @property
    def delivery(self) -> Delivery:
        if self._delivery is None:
            raise RuntimeError("Delivery is not initialized")
        return self._delivery
    
    @property
    def consensus(self) -> ConsensusCore:
        if self._consensus is None:
            raise RuntimeError("ConsensusCore is not initialized")
        return self._consensus

    def _require_state(self, *allowed_states: SynsusDeviceState) -> None:
        if self._state not in allowed_states:
            raise RuntimeError(
                f"Synsus auxiliary driver is in state {self._state.name}, "
                f"but one of {[s.name for s in allowed_states]} is required"
            )

    async def probe(self, mqnic_driver: Any) -> None:
        """
        Probe the Synsus auxiliary device and bind it to the parent MQNIC driver.
            1. Bind to the parent MQNIC device
            2. Enumerate the register blocks in the application BAR
            3. Validate the Synsus identity and features
            4. Create the ProposalRing, Delivery and ConsensusCore objects
        """
        self.log.info("Probing Synsus auxiliary device")
        self._require_state(SynsusDeviceState.UNINITIALIZED)

        assert mqnic_driver is not None, "parent mqnic driver is required"
        assert mqnic_driver.initialized, "parent mqnic driver must be initialized"
        assert mqnic_driver.app_hw_regs is not None, "parent mqnic driver must expose an application BAR"

        self.mdev = mqnic_driver
        self._mem_pool = mqnic_driver.pool      # the parent driver's DMA memory pool
        self._app_hw_regs = mqnic_driver.app_hw_regs
        self.log.info("Synsus auxiliary driver bound successfully")

        # enumerate the register blocks in the application BAR
        self.log.info("Enumerating Synsus application register blocks")
        self._reg_blks = mqnic.RegBlockList()
        await self._reg_blks.enumerate_reg_blocks(self._app_hw_regs)

        # find the Synsus register block and validate its identity
        self._rb = self._reg_blks.find(SYNSUS_RB_TYPE, SYNSUS_RB_VERSION)
        if self._rb is None:
            raise RuntimeError(
                f"Synsus register block not found in application BAR; "
                f"expected type=0x{SYNSUS_RB_TYPE:08x}, version=0x{SYNSUS_RB_VERSION:08x}"
            )

        self._proposal = ProposalRing(self)
        self._delivery = Delivery(self)
        self._consensus = ConsensusCore(self)

        self._state = SynsusDeviceState.PROBED

    async def open(self) -> None:
        """
        Open the Synsus auxiliary device:
            1. Acquire control of the proposal and commit DMA engines
            2. Allocate DMA buffers
            3. Configure the proposal and commit DMA engines
            4. Initialize the producer/consumer index
            5. Make sure the hardware is ready to accept proposals and generate commits
        """
        self.log.info("Opening Synsus auxiliary device")
        self._require_state(SynsusDeviceState.PROBED)

        await self._proposal.open()
        await self._delivery.open()

        self._state = SynsusDeviceState.OPENED

    async def reset(self) -> None:
        """
        Reset the Synsus auxiliary device:
            1. Stop the proposal and commit DMA engines
            2. Release DMA buffers
            3. Release control of the proposal and commit DMA engines
            4. Re-acquire control of the proposal and commit DMA engines
            5. Re-allocate DMA buffers
            6. Re-configure the proposal and commit DMA engines
            7. Re-initialize the producer/consumer index
            8. Make sure the hardware is ready to accept proposals and generate commits
        """
        self._require_state(SynsusDeviceState.OPENED,
                            SynsusDeviceState.PROBED,
                            SynsusDeviceState.RUNNING,
                            SynsusDeviceState.UNINITIALIZED)


        self._state = SynsusDeviceState.UNINITIALIZED

    async def start(self) -> None:
        """Turn delivery on. Done BEFORE the core is activated, the way a
        driver would post its rings before joining the cluster: a node whose
        host is not taking delivery stops calling its peers present and halts."""
        self._require_state(SynsusDeviceState.OPENED)
        await self._delivery.start()
        self._state = SynsusDeviceState.RUNNING

    async def stop(self) -> None:
        self._require_state(SynsusDeviceState.RUNNING)
        await self._delivery.stop()
        self._state = SynsusDeviceState.OPENED

    async def close(self) -> None:
        """Stop the core, stop delivery, disable the proposal ring, drop the
        rings. The device is back to PROBED: open() may be called again."""
        self._require_state(SynsusDeviceState.OPENED, SynsusDeviceState.RUNNING)
        await self._consensus.disable()
        if self._state == SynsusDeviceState.RUNNING:
            await self._delivery.stop()
        await self._proposal.close()
        await self._delivery.close()
        self._state = SynsusDeviceState.PROBED

    async def remove(self) -> None:
        """
        Remove the Synsus auxiliary device:
            1. Stop the proposal and commit DMA engines
            2. Release DMA buffers
            3. Release control of the proposal and commit DMA engines
            4. Unbind from the parent MQNIC driver
        """
        self._require_state(SynsusDeviceState.PROBED)


        self._state = SynsusDeviceState.UNINITIALIZED

    async def read_identity(self) -> SynsusIdentity:
        """Who this node is and how long a round is: the 0x040 block as it
        stands (the build's defaults until write_config() runs)."""
        node = int(await self._rb.read_dword(REG_NODE))
        return SynsusIdentity(node_id=node & 0xFF, node_count=(node >> 8) & 0xFF,
                           round_ns=int(await self._rb.read_dword(REG_ROUND_NS)))

    async def write_config(self, *, node_id, node_count, round_ns, tx_start_ns,
                           ctrl_deadline_ns, pay_cutoff_ns, pace_period, pay_gap,
                           frags_per_round, region_shift, pay_depth_log2,
                           quorum=None, src_mac=None, probe=False, pipe_depth=1, pay_pre_end_ns=0,
                           round_offset=0):
        """The control plane's job (synsusd): the cluster and the round, as final
        numbers, into the 0x040 block. Only while CORE_CONTROL.enable is 0 and
        the core has left its run (CORE_STATUS.running: synsus_csr refuses otherwise).
        The FPGA derives nothing; the caller (like synsusd) did the arithmetic."""
        if quorum is None:
            quorum = node_count // 2 + 1
        if src_mac is None:
            src_mac = 0x025353520000 | node_id          # "Synsus" then the id
        assert 1_000_000_000 % round_ns == 0
        wr = self._rb.write_dword
        await wr(REG_CFG_NODE, node_id | (node_count << 8))
        await wr(REG_CFG_QUORUM, quorum)
        await wr(REG_CFG_SRC_MAC_LO, src_mac & 0xFFFFFFFF)
        await wr(REG_CFG_SRC_MAC_HI, src_mac >> 32)
        await wr(REG_CFG_ROUND_NS, round_ns)
        await wr(REG_CFG_ROUNDS_PER_SEC, 1_000_000_000 // round_ns)
        await wr(REG_CFG_TX_START_NS, tx_start_ns)
        await wr(REG_CFG_CTRL_DEADLINE_NS, ctrl_deadline_ns)
        await wr(REG_CFG_PAY_CUTOFF_NS, pay_cutoff_ns)
        await wr(REG_CFG_PACE_PERIOD, pace_period)
        await wr(REG_CFG_PAY_GAP, pay_gap)
        await wr(REG_CFG_FRAGS_PER_ROUND, frags_per_round)
        await wr(REG_CFG_PROBE, 1 if probe else 0)
        await wr(REG_CFG_PIPE_DEPTH, pipe_depth)
        await wr(REG_CFG_PAY_PRE_END_NS, pay_pre_end_ns)
        assert int(await self._rb.read_dword(REG_CFG_PAY_PRE_END_NS)) == pay_pre_end_ns
        await wr(REG_CFG_ROUND_OFFSET_LO, round_offset & 0xFFFFFFFF)
        await wr(REG_CFG_ROUND_OFFSET_HI, round_offset >> 32)
        assert (int(await self._rb.read_dword(REG_CFG_ROUND_OFFSET_HI)) << 32
                | int(await self._rb.read_dword(REG_CFG_ROUND_OFFSET_LO))) == round_offset
        assert int(await self._rb.read_dword(REG_CFG_PIPE_DEPTH)) == pipe_depth, \
            "CFG_PIPE_DEPTH did not take: past LIMITS2[23:16]?"
        # the payload ring's geometry (docs/rev104.md 2): delivery is still off
        assert (1 << (region_shift - synsus_packet.PAGE_SHIFT)) >= frags_per_round
        await wr(REG_CFG_PAY_GEOMETRY, region_shift | (pay_depth_log2 << 8))
        assert int(await self._rb.read_dword(REG_CFG_PAY_GEOMETRY)) == region_shift | (pay_depth_log2 << 8)
        assert int(await self._rb.read_dword(REG_CFG_NODE)) == (node_id | (node_count << 8))
        assert int(await self._rb.read_dword(REG_CFG_ROUND_NS)) == round_ns

    def alloc_dma_region(self, size: int, fill: int = 0x00) -> Any:
        """
        Allocate a DMA region of the given size and fill it with the specified byte value.
        """
        if self._mem_pool is None:
            raise RuntimeError("DMA pool is not initialized")

        region = self._mem_pool.alloc_region(size)
        if region is None:
            raise RuntimeError("Failed to allocate DMA region")

        region[:] = bytes([fill] * size)
        return region
