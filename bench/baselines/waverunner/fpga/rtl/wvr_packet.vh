/*
 * wvr_packet.vh - the Waverunner baseline's frame and host log, as the paper has them.
 *
 * Included inside a module body: everything here is a localparam.
 *
 * THE FRAME (paper, 4.4: "Our implementation uses UDP")
 *   Ethernet, IPv4 (no options, DF, TTL 64, header checksum), UDP (port 5555
 *   both ways, checksum 0), then the Raft message. The message's fields are
 *   Figure 4's; their layout is not given, so they sit in the order Figure 4
 *   lists them and the header is padded to 128 bytes, two 64-byte bus beats:
 *   an APPEND of a 64-byte operation is then a 192-byte frame, the size the
 *   paper replicates at 26 Mpps (4.4). The operation follows at byte 128.
 *
 *     0   dst MAC 6, src MAC 6, ethertype 0x0800 2       (big endian, network order)
 *     14  IPv4 header 20: 0x45, 0, total length, 0, 0x4000, TTL 64, proto 17,
 *         header checksum, src 10.0.0.(src+1), dst 10.0.0.(dst+1)
 *     34  UDP header 8: 5555, 5555, length, checksum 0
 *     42  magic 0x57 'W'                                  1
 *     43  type                                            1
 *         1 APPEND        <op, prevLogIndex, prevLogTerm, term, commitIndex>
 *         2 APPEND_OK     <term, id, lastLogIndex>
 *         3 APPEND_REJECT <id>
 *         4 RETX_REQ      <id, lastLogIndex> (the retransmission request, 4.4)
 *         7 REQUEST       <op> a client request, follower -> leader (below)
 *     44  src id                                          1
 *     45  dst id                                          1
 *     46  op length                                       2    APPEND, REQUEST
 *     48  term                                            4
 *     52  prevLogIndex (APPEND) / lastLogIndex (OK, RETX) 6
 *     58  prevLogTerm                                     4    APPEND
 *     62  commitIndex                                     6    APPEND
 *     68  zero                                            60   (log HALT: the fault at 68)
 *     128 the operation                                   op length, APPEND and REQUEST
 *
 *   The Raft fields are little endian (our choice; the host reads them).
 *
 * THE HOST LOG (paper, 4.1 and 4.3)
 *   "For each data replication Raft message, Waverunner will write two
 *   operation messages into the user-space log buffer": the request when it
 *   is appended (leader and follower alike), and a commit operation when the
 *   leader commits. Here the log is one ring of fixed-size message slots
 *   (the run's APPEND frame size), written by an emulation of the paper's
 *   MCDMA: message data first, then a 64-byte completion descriptor once the
 *   data has landed ("Once the MCDMA completes a transaction, it updates the
 *   metadata"); several consecutive messages per transfer when batching is
 *   configured (4.3). A message is a frame-shaped header and, for an ENTRY,
 *   the operation:
 *
 *     ENTRY   type 1: the APPEND (a follower: the frame as received; the
 *             leader: the APPEND it sends, dst id = its own); commitIndex at
 *             62 is "fs.host.commitIndex" (Figure 4, line 26)
 *     COMMIT  type 5: commitIndex at 62 (Figure 4, line 41; leader)
 *     REJECT  type 3: an APPEND_REJECT received, src id at 44 (leader; for the
 *             software, 4.2)
 *     HALT    type 6: the hardware stopped, fault at 68 (Figure 4, line 43)
 *
 *   The completion descriptor (64 bytes, ring of its own):
 *     0   magic 'WVR3' 4, 4 count 2 (messages in the transfer), 6 node 1, 7 0
 *     8   seq 8: messages written so far, this transfer's last included
 *     16  ts_ns 4, 20 ts_sec 2 (PHC when the data completed), 22 zero
 *
 * THE HOST'S PROPOSAL ENTRY (the request; ours, shared with Synsus)
 *   Every replica's host proposes through Synsus's proposal ring, as Synsus's do
 *   (the load is spread over the replicas): one 2 KiB slot, 64 bytes ignored,
 *   the operation from offset 64. Every operation of a run has the same
 *   length (CFG_OP_BYTES).
 *
 * THE REQUEST (rev 4, ours; the paper's leader takes its requests from the
 *   network, and so does this one for requests made at a follower)
 *   A follower's FPGA sends each of its host's requests to the leader as one
 *   REQUEST frame (unicast, the leader id from NODE[23:16]), the APPEND's
 *   shape with type 7 and no Raft fields; the leader's receive side files it
 *   in a request buffer of its own next to the host's, and the generator
 *   takes the two in turn. A REQUEST that finds the leader's buffer full is
 *   dropped (counted), as a client's datagram would be. The follower learns
 *   that its request committed the way Raft's followers do: from the
 *   commitIndex of a later APPEND (the ENTRY messages in its log).
 */

localparam [15:0] WVR_ETHERTYPE     = 16'h0800;
localparam [15:0] WVR_UDP_PORT      = 16'd5555;
localparam [7:0]  WVR_MAGIC         = 8'h57;

localparam [7:0]  WVR_T_APPEND      = 8'd1;
localparam [7:0]  WVR_T_OK          = 8'd2;
localparam [7:0]  WVR_T_REJECT      = 8'd3;
localparam [7:0]  WVR_T_RETX        = 8'd4;
localparam [7:0]  WVR_T_COMMIT      = 8'd5;     // log only
localparam [7:0]  WVR_T_HALT        = 8'd6;     // log only
localparam [7:0]  WVR_T_REQUEST     = 8'd7;     // follower -> leader

localparam integer WVR_OFF_MAGIC    = 42;
localparam integer WVR_OFF_TYPE     = 43;
localparam integer WVR_OFF_SRC      = 44;
localparam integer WVR_OFF_DST      = 45;
localparam integer WVR_OFF_OPLEN    = 46;
localparam integer WVR_OFF_FAULT    = 68;       // HALT messages
localparam integer WVR_OFF_TERM     = 48;
localparam integer WVR_OFF_INDEX    = 52;       // prevLogIndex / lastLogIndex
localparam integer WVR_OFF_PTERM    = 58;
localparam integer WVR_OFF_COMMIT   = 62;

localparam integer WVR_HDR_BYTES    = 128;      // two beats
localparam integer WVR_HDR_BEATS    = 2;
localparam integer WVR_MAX_OP       = 1984;     // a proposal slot's payload
localparam integer WVR_MAX_BEATS    = 2 + 31;   // header + 1984 bytes

localparam [31:0] WVR_CPL_MAGIC     = 32'h33525657;   // "WVR3"
