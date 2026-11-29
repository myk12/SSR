"""Synsus verdict record - Python mirror of rtl/synsus_verdict.vh.

Both files describe the same bytes, the same way synsus_packet.py and
synsus_packet.vh do. Change one, change the other.

Under speculative delivery the host does not receive a round's payload when
the round is decided. It receives it as it ARRIVES: every fragment is DMA'd
into the host's payload ring the moment it lands, a round and a control period
before anyone knows whether the round will commit. What arrives at decision time is this
record - 64 bytes that say which of those pages the host may now read.

    offset  size  field
    ------  ----  -----------------------------------------------------------
         0     8  round_id      the round this record decides. NOT the round in
                               which it was written - synsus_core decides
                               round R at round R+1's control deadline.
         8     8  seq           record number, from 0 at reset, never repeating.
                               The proof a ring entry is new, and its index.
        16     4  run_id        fences configurations, same value as the frames
        20     1  commit_set    bitmap: the SOUND SET this decision left in force,
                               who is still in. It does not gate reads.
        21     1  present_set   bitmap: this host's copy of node k's pages is
                               intact (no DMA error for this round)
        22     1  node_count    the cluster size this record was built for
        23     1  self_index    this node's index: which region is its own
        24    16  frag_count[0..7]  2 bytes each: the COMMITTED PREFIX - pages
                               0..frag_count[k]-1 of node k's region are decided
        40     4  own_first     local delivery: the proposal-ring index of this
                               node's first fragment of the round; its fragments
                               are own_first .. + frag_count[self_index] - 1
                               (on a JOIN the next entry to go; on a HALT /
                               LEAVE own_first(U) of the first unjudged round U,
                               and bytes 48..51 = sent(U) .. sent(U+3))
    ---------------- reserved ----------------
        44    20  zero.

Multi-byte fields are network byte order.

WHERE THE PAGES ARE
    Node k's region for round R is at

        payload_base + ((R mod D_HOST) * N + k) << REGION_SHIFT

    and page f of it is at + (f << 10). Every page carries the frame header it
    arrived with in its first 64 bytes and the payload from offset 64. D_HOST,
    N and REGION_SHIFT come from the GEOMETRY register (synsus_csr, 0x018).

READ PAGES 0 .. frag_count[k]-1 OF NODE k WHERE present_set[k].
    frag_count is the protocol's decision: the prefix of each node's
    fragments a quorum agreed it holds (docs/count_ack.md). present_set is a
    fact about bytes on this host: a page DMA of node k's failed. The ack
    reports the wire, so such a node is committed all the same - committed but
    not present, a loss the host should count rather than read as zero.
    commit_set says who is still in: a node with a non-zero count outside it
    left in this round, and those pages are its last.
    readable_nodes() is the intended accessor; lost_nodes() is the fault.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass

OFF_ROUND_ID = 0
OFF_SEQ = 8
OFF_RUN_ID = 16
OFF_COMMIT_SET = 20
OFF_PRESENT_SET = 21
OFF_NODE_COUNT = 22
OFF_SELF_INDEX = 23
OFF_FRAG_COUNTS = 24      # 2 bytes per node, node k at OFF_FRAG_COUNTS + 2*k
OFF_OWN_FIRST = 40        # u32: our first proposal-ring entry of the round (local delivery)
OFF_EVENT_SENT = 48       # HALT / LEAVE: sent(U) .. sent(U+3), a byte each
# the latency probe: 4-byte stamps as in synsus_packet.py (ts_ns decodes them)
OFF_DECIDE_TS = 44        # when the core committed
OFF_LANDED_TS = 48        # when the round's last payload page landed (its DMA completion)
OFF_LAST_FRAG_TS = 52     # when the round's latest peer fragment was counted
OFF_LAST_CTRL_TS = 56     # when the latest witness for the round was taken
OFF_KIND = 60             # 0 commit, or KIND_HALT / KIND_LEAVE / KIND_JOIN (synsus_verdict.vh)
OFF_REASON = 61           # halt reason, or LEAVE_*
OFF_USED_SET = 62         # the sound set the decision was taken under = the one our sent ack was zeroed by (count_ack.md 13)
OFF_RESERVED = 63

RESERVED_BYTES = 1
KIND_COMMIT, KIND_HALT, KIND_LEAVE, KIND_JOIN = 0, 1, 2, 3
LEAVE_STOP, LEAVE_WATCHDOG, LEAVE_EXCLUDED = 1, 2, 3
RECORD_BYTES = 64

PAGE_BYTES = 1024
PAGE_SHIFT = 10
PAGE_PAYLOAD_OFFSET = 64  # the frame header sits on top of every page

# The count table is fixed at eight entries so the record stays one beat
# whatever the cluster size.
MAX_NODES = 8

# round_id Q, seq Q, run_id I, commit_set B, present_set B, node_count B,
# self_index B, then 8 counts H, then own_first I
RECORD_FIELDS = struct.Struct("!QQIBBBB" + "H" * MAX_NODES + "I")
RECORD_USED_BYTES = RECORD_FIELDS.size          # 44

assert RECORD_USED_BYTES == OFF_DECIDE_TS            # the probe stamps follow the fields
assert OFF_RESERVED + RESERVED_BYTES == RECORD_BYTES


@dataclass
class VerdictRecord:
    round_id: int
    seq: int
    run_id: int
    commit_set: int
    present_set: int
    node_count: int
    self_index: int
    frag_counts: tuple[int, ...]    # MAX_NODES entries
    own_first: int = 0              # our first proposal-ring entry of the round
    event_sent: tuple[int, ...] = ()  # HALT / LEAVE: sent(U) .. sent(U+3)
    # the probe stamps, ns within the PHC's second (None: not written)
    decide_ts: int | None = None
    landed_ts: int | None = None
    last_frag_ts: int | None = None
    last_ctrl_ts: int | None = None
    kind: int = KIND_COMMIT
    reason: int = 0
    used_set: int = 0

    @property
    def is_commit(self) -> bool:
        return self.kind == KIND_COMMIT

    def readable_nodes(self) -> list[int]:
        """Nodes with committed pages that reached this host."""
        return [n for n in range(self.node_count)
                if self.frag_counts[n] > 0 and (self.present_set >> n) & 1]

    def lost_nodes(self) -> list[int]:
        """Nodes with committed pages this host's copy of is broken. A
        non-empty list is a fault to count, not a set of empty proposals."""
        return [n for n in range(self.node_count)
                if self.frag_counts[n] > 0 and not (self.present_set >> n) & 1]

    def departed_nodes(self) -> list[int]:
        """Nodes whose committed pages here are their last: they left the
        sound set in this round."""
        return [n for n in range(self.node_count)
                if self.frag_counts[n] > 0 and not (self.commit_set >> n) & 1]


def region_offset(round_id: int, node: int, *, node_count: int,
                  region_shift: int, host_depth_log2: int) -> int:
    """Byte offset of node's region for round_id inside the payload ring."""
    region_index = (round_id % (1 << host_depth_log2)) * node_count + node
    return region_index << region_shift


def page_offset(round_id: int, node: int, frag_idx: int, **geometry) -> int:
    """Byte offset of one page inside the payload ring."""
    return region_offset(round_id, node, **geometry) + (frag_idx << PAGE_SHIFT)


def record_offset(seq: int, *, verdict_depth_log2: int) -> int:
    """Byte offset of record seq inside the verdict ring."""
    return (seq % (1 << verdict_depth_log2)) * RECORD_BYTES


def encode(*, round_id: int, seq: int, run_id: int, commit_set: int,
           present_set: int, node_count: int, self_index: int,
           frag_counts, own_first: int = 0) -> bytes:
    """One complete 64-byte record, reserved bytes zeroed."""
    counts = list(frag_counts) + [0] * (MAX_NODES - len(frag_counts))
    if len(counts) != MAX_NODES:
        raise ValueError(f"at most {MAX_NODES} counts, got {len(frag_counts)}")
    rec = RECORD_FIELDS.pack(round_id, seq, run_id, commit_set, present_set,
                             node_count, self_index, *counts, own_first)
    assert len(rec) == RECORD_USED_BYTES
    return rec + b"\x00" * (RECORD_BYTES - RECORD_USED_BYTES)   # stamps unwritten, reserved zero


def decode(raw: bytes) -> VerdictRecord:
    """Parse a record straight out of the host ring."""
    if len(raw) < RECORD_BYTES:
        raise ValueError(f"record is {len(raw)} bytes, shorter than {RECORD_BYTES}")

    fields = RECORD_FIELDS.unpack(raw[:RECORD_USED_BYTES])
    round_id, seq, run_id, commit_set, present_set, node_count, self_index = fields[:7]
    frag_counts = fields[7:7 + MAX_NODES]
    own_first = fields[7 + MAX_NODES]

    if node_count > MAX_NODES:
        raise ValueError(f"record claims {node_count} nodes, the format holds {MAX_NODES}")

    def ts(off):
        v = int.from_bytes(raw[off:off + 4], "big")
        return (v & 0x3FFF_FFFF) if v >> 31 else None
    return VerdictRecord(round_id=round_id, seq=seq, run_id=run_id,
                         commit_set=commit_set, present_set=present_set,
                         node_count=node_count, self_index=self_index,
                         frag_counts=frag_counts, own_first=own_first,
                         event_sent=tuple(raw[OFF_EVENT_SENT:OFF_EVENT_SENT + 4]) if raw[OFF_KIND] in (KIND_HALT, KIND_LEAVE) else (),
                         decide_ts=ts(OFF_DECIDE_TS), landed_ts=ts(OFF_LANDED_TS),
                         last_frag_ts=ts(OFF_LAST_FRAG_TS), last_ctrl_ts=ts(OFF_LAST_CTRL_TS),
                         kind=raw[OFF_KIND], reason=raw[OFF_REASON], used_set=raw[OFF_USED_SET])
