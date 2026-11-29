// Synsus verdict record - the single source of truth for what the host reads
// when a round is decided.
//
// WHAT A VERDICT RECORD IS
//   Under speculative delivery the host does not receive a round's payload
//   when the round is decided. It receives it as it ARRIVES: every fragment is
//   DMA'd into the host's payload ring the moment it lands (synsus_fragment_dma_writer),
//   up to D rounds and a control period before anyone knows whether the round will
//   commit. What
//   arrives at decision time is this record - 64 bytes that say which of those
//   pages the host may now read.
//
//   The record is written by synsus_verdict_dma_writer into a ring of D_VER records
//   (GEOMETRY[31:24], 4096) at ring_base + (seq mod D_VER) * 64, after every
//   payload descriptor of the round
//   has completed (the fence). The host polls the next ring entry for a seq it
//   has not seen; a 64-byte record is one PCIe write, so it lands whole.
//
//   offset  size  field
//   ------  ----  ---------------------------------------------------------
//        0     8  round_id      the round this record decides. NOT the round
//                               in which it was written - synsus_core
//                               decides round R at round R+D's control
//                               deadline, once every row about R is in.
//        8     8  seq           record number, counting from 0 at reset and
//                               never repeating. The host's proof that the
//                               ring entry is new, and its index into the ring.
//       16     4  run_id        fences configurations, same value as the frames
//                               (the low 32 bits of the control plane's run id)
//       20     1  commit_set    bitmap: the SOUND SET this decision left in
//                               force - who is still in the group. It does NOT
//                               gate reads; frag_count does. A node with
//                               frag_count[k] > 0 and commit_set[k] = 0 left
//                               in this round and those pages are its last.
//       21     1  present_set   bitmap: this host's copy of node k's pages is
//                               intact - no DMA error for (round, k). READ NODE
//                               k ONLY WHERE present_set[k].
//       22     1  node_count    the cluster size this record was built for
//       23     1  self_index    this node's index, so the host knows which
//                               region holds its own proposal
//       24    16  frag_count[0..7]  2 bytes each, big endian: the COMMITTED
//                               PREFIX of node k - pages 0..frag_count[k]-1 of
//                               k's region are decided. Zero means nothing of
//                               k's is in this round: it was idle, or gone -
//                               commit_set says which. A node dropped before
//                               this round reads 0 even if some of its pages
//                               landed: they were outside every comparison.
//                               (docs/count_ack.md sections 3 and 11)
//       40     4  own_first     LOCAL DELIVERY (docs/local_delivery.md): the
//                               proposal-ring index (a free-running 32-bit count
//                               of entries, compare modulo 2^32) of this node's
//                               first fragment of round_id. Its fragments of the
//                               round are entries own_first .. own_first +
//                               frag_count[self_index] - 1, in log order: the
//                               host delivers them from its proposal ring (the
//                               NIC never writes them back), and may reuse an
//                               entry only once its round is decided, so its
//                               flow control is own_first + frag_count[self]
//                               (synsus_own_log). On a JOIN: the next entry the
//                               run will send. On a HALT / LEAVE: see the kind.
//   ---------------- the latency probe (CFG_PROBE; 4-byte stamps as in
//                    synsus_packet.vh: bit 31 written, bits 29..0 ns) ---------
//       44     4  decide_ts     synsus_core committed this round
//       48     4  landed_ts     the LAST payload page of this round landed in
//                               this host's memory (its DMA completion); not
//                               written when no peer page came
//       52     4  last_frag_ts  the latest peer fragment of this round counted
//                               (synsus_presence_tracker): its margin to the
//                               boundary into R+D (x - settle into it with the
//                               control frame mid-round) is prop's
//       56     4  last_ctrl_ts  the latest control frame of R+D taken as a
//                               witness for this round (synsus_core): its margin
//                               to the control deadline is ctrl_prop's
//   ---------------- the kind ----------------
//       60     1  kind          0 COMMIT (everything above), or one of the
//                               core's other state changes, in the same ordered
//                               stream (docs/count_ack.md section 12):
//                                 1 HALT   round_id = the round whose evaluation
//                                          failed (a time fault: the open
//                                          round); commit_set = the sound set
//                                          it produced; present_set = the
//                                          witnesses; frag_count[k] = our ack
//                                          byte for node k as sent (our row,
//                                          0 outside used_set; about
//                                          round_id - D for a time fault);
//                                          reason = HALT_REASON; used_set =
//                                          the set it was decided under
//                                 2 LEAVE  the run ended at a boundary;
//                                          round_id = the first round we are
//                                          silent in; commit_set = the set in
//                                          force; reason = 1 the enable was
//                                          cleared, 2 the watchdog, 3 an
//                                          activation that excludes us
//                                 3 JOIN   an activation took effect; round_id
//                                          = its first round E, run_id the new
//                                          run, commit_set the membership
//                               An event has no pages and waits for no fence.
//                               HALT and LEAVE leave rounds this node sent in
//                               but never judged: U .. U+3 (an evaluation's
//                               halt U = round_id; a time fault round_id - D;
//                               a leave round_id - D), own_first = own_first(U),
//                               and bytes 48..51 (the stamps' place) = how many
//                               fragments each of U, U+1, U+2, U+3 sent, 0 past
//                               the last round that sent. The control plane
//                               settles them (synsus_own_log, docs/local_delivery.md).
//       61     1  reason        see kind; 0 on a commit
//       62     1  used_set      the sound set the decision was taken under
//                               (commit and halt): the set our ack vector
//                               about round_id was zeroed by when it was sent
//                               (count_ack.md section 13), so frag_count[k] is
//                               0 for k outside it and node k's pages count
//                               only for k in it
//       63     1  zero.
//
// WHERE THE PAGES ARE
//   Node k's region for round R is at
//
//     payload_base + ((R mod D_HOST) * N + k) << REGION_SHIFT
//
//   and page f of it is at + (f << 10). Every page carries the frame header it
//   arrived with in its first 64 bytes and the payload from offset 64, so a
//   page says which node, round and fragment it is. How many of them count is
//   only in this record: pages past frag_count[k] may hold bytes that arrived
//   but were not agreed on. D_HOST and REGION_SHIFT are set at run time
//   (CFG_PAY_GEOMETRY, docs/rev104.md section 2), N with the cluster.
//
// THREE FIELDS, THREE QUESTIONS
//   frag_count  what the protocol decided: the prefix of each node's
//               fragments a quorum agreed it holds. The agreement is over
//               count vectors, so every node that commits this round commits
//               exactly these counts.
//   present_set a fact about bytes on THIS host: a page DMA for (round, k)
//               failed. The protocol never sees it - the ack reports what
//               arrived on the wire - so commit & ~present is a local loss the
//               host must count, not a round it may skip.
//   commit_set  who is still in, so the host can tell "idle" from "gone" for a
//               zero count, and "last pages" for a non-zero one.
//
// The host reads node k's pages 0 .. frag_count[k]-1 where present_set[k].

// Multi-byte fields are network byte order (big-endian), matching synsus_packet.vh
// so a capture of a frame and a capture of a record are read the same way.
// Keep the Python mirror (tb/mqnic_core_pcie_us/synsus_verdict.py) in step.

// NO include guard, deliberately - see the note in synsus_packet.vh. These are
// localparams and each module needs its own copy inside its own scope.

localparam integer SYNSUSV_OFF_ROUND_ID    = 0;
localparam integer SYNSUSV_OFF_SEQ         = 8;
localparam integer SYNSUSV_OFF_RUN_ID      = 16;
localparam integer SYNSUSV_OFF_COMMIT_SET  = 20;
localparam integer SYNSUSV_OFF_PRESENT_SET = 21;
localparam integer SYNSUSV_OFF_NODE_COUNT  = 22;
localparam integer SYNSUSV_OFF_SELF_INDEX  = 23;
localparam integer SYNSUSV_OFF_FRAG_COUNTS = 24;   // 2 bytes per node, node k at +2k
localparam integer SYNSUSV_OFF_OWN_FIRST    = 40;
localparam integer SYNSUSV_OFF_EVENT_SENT   = 48;   // HALT / LEAVE: sent(U) .. sent(U+3), a byte each
localparam integer SYNSUSV_OFF_DECIDE_TS    = 44;   // the probe stamps, 4 bytes each
localparam integer SYNSUSV_OFF_LANDED_TS    = 48;
localparam integer SYNSUSV_OFF_LAST_FRAG_TS = 52;
localparam integer SYNSUSV_OFF_LAST_CTRL_TS = 56;
localparam integer SYNSUSV_OFF_KIND         = 60;
localparam integer SYNSUSV_OFF_REASON       = 61;
localparam integer SYNSUSV_OFF_USED_SET     = 62;
localparam integer SYNSUSV_OFF_RESERVED     = 63;
localparam integer SYNSUSV_RESERVED_BYTES   = 1;

localparam [7:0] SYNSUSV_KIND_COMMIT = 8'd0;
localparam [7:0] SYNSUSV_KIND_HALT   = 8'd1;
localparam [7:0] SYNSUSV_KIND_LEAVE  = 8'd2;
localparam [7:0] SYNSUSV_KIND_JOIN   = 8'd3;
localparam [7:0] SYNSUSV_LEAVE_STOP     = 8'd1;
localparam [7:0] SYNSUSV_LEAVE_WATCHDOG = 8'd2;
localparam [7:0] SYNSUSV_LEAVE_EXCLUDED = 8'd3;

localparam integer SYNSUSV_RECORD_BYTES    = 64;   // one beat, one PCIe write

// The count table is fixed at eight entries so the record stays one beat
// whatever the cluster size, and so a three-node capture and an eight-node
// capture are parsed the same way.
localparam integer SYNSUSV_MAX_NODES       = 8;

// field widths in bits
localparam integer SYNSUSV_W_ROUND_ID    = 64;
localparam integer SYNSUSV_W_SEQ         = 64;
localparam integer SYNSUSV_W_RUN_ID      = 32;
localparam integer SYNSUSV_W_COMMIT_SET  = 8;
localparam integer SYNSUSV_W_PRESENT_SET = 8;
localparam integer SYNSUSV_W_NODE_COUNT  = 8;
localparam integer SYNSUSV_W_SELF_INDEX  = 8;
localparam integer SYNSUSV_W_FRAG_COUNT  = 16;
localparam integer SYNSUSV_W_OWN_FIRST     = 32;
