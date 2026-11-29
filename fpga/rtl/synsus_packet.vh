// Synsus wire format - the single source of truth.
//
// synsus_tx_engine, synsus_rx_engine, the cocotb harness and the host driver all describe the
// same bytes. They have disagreed three ways before (a 64-bit run_id in the old
// consensus_tx, a 32-bit one in the harness, different field orders in both), so
// the offsets live here and nowhere else. The Python mirror is
// tb/mqnic_core_pcie_us/synsus_packet.py; keep the two in step.
//
//   offset  size  field
//   ------  ----  ---------------------------------------------------------
//        0     6  destination MAC
//        6     6  source MAC
//       12     2  ethertype - 0x88B5, IEEE 802 local experimental. The frame is
//                 identified by this alone; there is no magic or version field.
//   ---------------- consensus header ----------------
//       14     1  node_id      sender's replica id
//       15     1  reserved     zero. Carried the sender's sound set on a
//                              control frame from rev 0x500 until rev111; the
//                              set is now in the ack itself (docs/count_ack.md
//                              section 13), and nothing reads this byte.
//       16     4  run_id       fences configurations; a mismatch is dropped (the
//                              low 32 bits of the control plane's run id: equality
//                              only, docs/run_timebase.md)
//       20     8  round_id     the round this frame belongs to
//       28     2  length       THIS frame's payload bytes: 0 on a control frame,
//                              1..960 on a fragment
//       30     1  kind         1 = CTRL, 2 = PAYLOAD
//       31     1  flags        reserved, no bits defined
//       32     2  frag_idx     which fragment of the round this is (0 on CTRL)
//       34     2  reserved, 0  (was frag_count, the announcement)
//       36     8  ack[0..7]    CONTROL FRAME ONLY, zero on a fragment. One byte
//                              per node, about round round_id - D (D =
//                              CFG_PIPE_DEPTH, 1 without a pipeline):
//                                ack[k] = 0 ("bottom") for every k outside the
//                                  sender's sound set in force (after its
//                                  evaluation of the round before), whatever
//                                  it holds of k;
//                                ack[k] = 1 + count for a member, never 0:
//                                  k != sender: how many of k's fragments the
//                                  sender holds, as a contiguous prefix;
//                                  k == sender: how many fragments it sent.
//                              So the set travels in the vector (docs/count_ack.md
//                              section 13). See docs/count_ack.md.
//   ---------------- reserved ----------------
//       44    20  zero. Padding that pushes the payload to a beat boundary.
//   ---------------- payload ----------------
//       64     N  proposal payload
//
// Multi-byte fields are network byte order (big-endian), matching the harness.
// ack is eight single bytes, ack[k] at 36+k, so on the 512-bit bus the whole
// vector is tdata[SYNSUS_OFF_ACK*8 +: 64] with node k at [8k +: 8] - no swapping.
//
// NOTHING ON THE WIRE SAYS HOW MANY FRAGMENTS A ROUND HAS
//   A node sends whatever its proposal buffer holds, whenever it holds it, until
//   the round's cutoff; the count is only known afterwards, and it travels in
//   round R+D's control frame as ack[sender]. A receiver counts fragments
//   as a prefix (frag_idx == what it already holds) and puts that count in its
//   own ack. Whether the two agree is the witness test - synsus_rx_engine's last
//   rung - so a fragment needs no field describing the round as a whole.

// WHY THE HEADER IS PADDED TO 64 BYTES
//   The header used to end at byte 30 and the payload started there, which was
//   right while a frame was a single beat: at a 32-byte payload the whole frame
//   was 62 bytes, fitted one 512-bit beat, and the datapath needed no barrel
//   shifter at all. Padding to 32 would only have shrunk the single-beat payload
//   budget from 34 bytes to 32, so it bought nothing.
//
//   Multi-beat changes the arithmetic completely. synsus_proposal_buffer hands out
//   64-byte rows on a 512-bit datapath, so a payload starting at byte 30 puts
//   every buffer row 30 bytes out of phase with every frame beat, and each beat
//   has to be assembled from two rows - a 64-byte barrel shifter plus a carry
//   register on the transmit side, and the same again in reverse on receive.
//   Padding the header to exactly one beat makes beat 0 the header and beat k
//   the buffer's row k-1, byte for byte, with no shifting anywhere.
//
//   It costs 34 bytes per frame. At the 1 KiB payload this path is built for
//   that is 3%, against two barrel shifters and the timing closure they would
//   need. At the old 32-byte payload it would have been 50%, which is why the
//   layout only makes sense once the frame spans beats.
//
// NO include guard, deliberately.
//
// These are localparams, so each module needs its own copy inside its own scope
// - the include belongs after the module header, not at file top. A guard would
// make every include after the first a silent no-op, and the second module would
// fail to elaborate with "unable to bind SYNSUS_OFF_...". Including this file twice
// in one module is a duplicate-declaration error, which is what you want.

localparam [15:0] SYNSUS_ETHERTYPE = 16'h88B5;

// byte offsets
localparam integer SYNSUS_OFF_DST_MAC   = 0;
localparam integer SYNSUS_OFF_SRC_MAC   = 6;
localparam integer SYNSUS_OFF_ETHERTYPE = 12;
localparam integer SYNSUS_OFF_NODE_ID   = 14;
localparam integer SYNSUS_OFF_SOUND_SET = 15;   // reserved, zero (the sender's sound set until rev111)
localparam integer SYNSUS_OFF_RUN_ID    = 16;
localparam integer SYNSUS_OFF_ROUND_ID  = 20;
localparam integer SYNSUS_OFF_LENGTH     = 28;   // THIS frame's payload bytes, <= SYNSUS_FRAG_BYTES
localparam integer SYNSUS_OFF_KIND       = 30;   // control frame or payload frame
localparam integer SYNSUS_OFF_FLAGS      = 31;   // reserved, no bits defined
localparam integer SYNSUS_OFF_FRAG_IDX   = 32;   // which fragment of the round this is
localparam integer SYNSUS_OFF_ACK        = 36;   // control frame: 8 x u8, node k at +k
localparam integer SYNSUS_ACK_BYTES      = 8;
localparam integer SYNSUS_OFF_RESERVED   = 44;
localparam integer SYNSUS_OFF_PAYLOAD    = 64;

// THE LATENCY PROBE. A research prototype measures itself: when CFG_PROBE
// (synsus_csr 0x070) is set, the dataplane writes PHC times into the FIRST BEAT
// OF THE PAYLOAD of every fragment, at these offsets from the payload's start
// (docs/rev104.md section 4):
//   ts_db      the doorbell that made the entry pending reached the NIC
//   ts_issue   synsus_proposal_dma_reader issued the entry's read
//   ts_arrive  the fragment's proposal slot committed (its DMA read finished)
//   ts_tx      synsus_tx_engine admitted the fragment (composed its header)
//   ts_mac_rx  the RECEIVER's MAC timestamp of the frame (tuser, made a ToD)
//   ts_rx      the RECEIVER's synsus_rx_engine took the header
// The last two are written on the way to the page, so the page carries them
// and the wire carries zero there. Each stamp is 4 bytes big-endian: bit 31
// set (written), bits 29..0 the PHC's ns within its second (synsus_ts32). The
// second is the reader's to recover from its own clock (within half a second
// of the stamp); the bit tells a stamp at ns 0 from one never written. The
// application (bench/synsus_bench.c) owns bytes 0..31 of that beat - an id and
// its own timestamps - and reads all of them back from the page. With
// CFG_PROBE clear the payload passes untouched, which is what an application
// that is not measuring wants.
localparam integer SYNSUS_PROBE_OFF_TS_DB     = 32;
localparam integer SYNSUS_PROBE_OFF_TS_ISSUE  = 36;
localparam integer SYNSUS_PROBE_OFF_TS_ARRIVE = 40;
localparam integer SYNSUS_PROBE_OFF_TS_TX     = 44;
localparam integer SYNSUS_PROBE_OFF_TS_MAC_RX = 48;
localparam integer SYNSUS_PROBE_OFF_TS_RX     = 52;
localparam integer SYNSUS_W_TS                = 32;

// A stamp from the PHC's {sec[15:0], ns[31:0]}, as it goes into a frame or a
// record: written bit, then the ns (< 10^9 < 2^30). Big-endian on the wire is
// the caller's be32().
function [31:0] synsus_ts32(input [47:0] tod);
    synsus_ts32 = {2'b10, tod[29:0]};
endfunction

// ---------------------------------------------------------------- frame kind
// A frame has to say what it is from its own contents, not from when it
// arrived: a payload frame sent at the end of a round is still in flight T_prop
// into the next one.
localparam [7:0] SYNSUS_KIND_CTRL    = 8'd1;
localparam [7:0] SYNSUS_KIND_PAYLOAD = 8'd2;

// ---------------------------------------------------------------- frame = page
// A FRAME IS EXACTLY ONE PAGE: 64 bytes of header and 960 of payload.
//
//   That one equality does most of the work in the receive path. A frame lands
//   in host memory as one page with its own header at the top, so every page
//   is self-describing on its own; there is no separate header page, no second
//   descriptor for fragment 0, and a staging slot is a frame with no waste.
//   The MTU is 1024, not 1088.
//
//   A node's payload for one round is a run of proposal entries, one per
//   fragment, and the frames say WHICH one by index, not by byte offset:
//
//     frag_idx     0..127     "this is fragment k"
//     length       <= 960     "...carrying this many bytes"
//
//   Index rather than offset because 960 is not a power of two: an offset
//   would need a divide to check and a divide to turn into a page address,
//   while an index is a compare and a shift. The byte offset, if anyone wants
//   it, is frag_idx * SYNSUS_FRAG_BYTES on the host.
//
//   A PROPOSAL NEVER SPANS TWO ENTRIES. An entry (one fragment) holds one or
//   more whole proposals, so a proposal is at most 960 bytes. The cluster may
//   commit a PREFIX of a node's fragments for a round (docs/count_ack.md 3.1),
//   and this is what keeps a committed prefix from ending in half a proposal.
//   The fabric does not check it - it does not know where a proposal starts or
//   ends - so it is the application's rule.
//
// A PROPOSAL ENTRY HAS THE SAME SHAPE AS A FRAME
//   The host's proposal queue is an array of SYNSUS_FRAME_BYTES entries, and an
//   entry is laid out exactly like the frame it becomes: bytes 0..63 are left
//   EMPTY by the host (synsus_tx_engine writes the header there), the payload piece
//   starts at SYNSUS_OFF_PAYLOAD and is at most SYNSUS_FRAG_BYTES long. So an entry
//   carries at most 960 bytes of proposals, not 1024, at offset 64; synsus_proposal_dma_reader copies whole entries and
//   synsus_proposal_buffer streams beats 1..15 of each. The 64 bytes are padding on
//   purpose: it makes the proposal entry, the wire frame and the delivered
//   host page one layout, so the host reads its own proposal (its region of
//   the payload ring is never written) with the same parser and the same
//   offset as a peer's page. The alternative - dense 960-byte entries and a
//   DMA read to slot + 64 - saves 3% of host memory and costs that symmetry.
//
// WHY 1024 (2048 in rev104-105, 4096 before; docs/rev104.md, docs/pipeline.md)
//   Two costs pull against each other: 88 bytes of wire overhead per frame
//   (header + FCS + preamble + IFG) favours big frames, and the tail every
//   round must leave after its last fragment starts - the frame on the wire
//   plus the loaded hop, which store-and-forward makes grow with the frame -
//   favours small ones. At 4096 the tail was 3.5 us of every round (frame
//   330 ns, prop 3100); at 2048 it was ~2.75 us (166 ns, prop ~2500): a 4 us
//   round carried four fragments instead of one, an 8 us round 16 x 1984
//   bytes instead of 7 x 4032 (+12 %), and the latency floor dropped by ~0.75
//   us, for 2.1 % more of the wire spent on overhead. At 1024 (rev106) the frame
//   is 84 ns on the wire and the loaded hop ~0.25 us shorter again: what the
//   2 us round needs (docs/pipeline.md). A fragment carries 960 bytes, 15
//   64-byte commands; the header is 6.25 % of the wire instead of 3.1 %.
//
// A receiver holds a PREFIX of each node's fragments: one lost fragment stops
// the count there, and the cluster commits the prefix a quorum agrees on
// (docs/count_ack.md section 3).
localparam integer SYNSUS_FRAME_BYTES = 1024;                              // one page
localparam integer SYNSUS_FRAG_BYTES  = SYNSUS_FRAME_BYTES - SYNSUS_OFF_PAYLOAD;  // 960 of payload
localparam integer SYNSUS_PAGE_SHIFT  = 10;                                // log2(SYNSUS_FRAME_BYTES)
// The most fragments a node sends in a round: what a region of the host ring
// can be sized to (128 pages, 128 KiB), and well inside the one-byte ack count.
localparam integer SYNSUS_MAX_FRAGS   = 128;

localparam integer SYNSUS_ETH_HDR_BYTES = 14;
localparam integer SYNSUS_CON_HDR_BYTES = 16;
localparam integer SYNSUS_HDR_USED_BYTES = SYNSUS_OFF_RESERVED;   // 44 bytes carry fields
localparam integer SYNSUS_HDR_BYTES      = SYNSUS_OFF_PAYLOAD;    // 64 bytes on the wire

// The header occupies exactly one beat of a 512-bit datapath. Everything about
// the multi-beat layout follows from this equality; assert it where used.
localparam integer SYNSUS_HDR_BEAT_BYTES = 64;

// field widths in bits
localparam integer SYNSUS_W_NODE_ID  = 8;
localparam integer SYNSUS_W_ACK      = SYNSUS_ACK_BYTES*8;
localparam integer SYNSUS_W_RUN_ID   = 32;
localparam integer SYNSUS_W_ROUND_ID = 64;
localparam integer SYNSUS_W_LENGTH   = 16;
localparam integer SYNSUS_W_KIND      = 8;
localparam integer SYNSUS_W_FLAGS     = 8;
localparam integer SYNSUS_W_FRAG_IDX  = 16;

// Ethernet pads to 60 bytes before FCS; below that the MAC must pad anyway.
// The header beat is 64, so no Synsus frame is ever short enough to need it.
localparam integer SYNSUS_MIN_FRAME_BYTES = 60;
