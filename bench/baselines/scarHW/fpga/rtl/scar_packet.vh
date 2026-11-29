/*
 * scar_packet.vh - the scarHW baseline's frame and decision record.
 *
 * Included inside a module body: everything here is a localparam.
 *
 * THE FRAME (paper, 3.1: "scarHW replicas communicate via UDP over Ethernet
 * through the UDP/IP4 and MAC modules")
 *   Ethernet, IPv4 (no options, DF, TTL 64, header checksum), UDP (port 6060
 *   both ways, checksum 0), then the message. The paper gives the message's
 *   content - (r, V, locked) of Algorithm 2 with POPUCmi's instance number
 *   (Appendix B.1) - but not its layout; here it fills the rest of the first
 *   64-byte beat, and V's values follow in whole beats:
 *
 *     0   dst MAC 6, src MAC 6, ethertype 0x0800 2       (network order)
 *     14  IPv4 header 20: 0x45, 0, total length, 0, 0x4000, TTL 64, proto 17,
 *         header checksum, src 10.0.0.(src+1), dst 10.0.0.(dst+1)
 *     34  UDP header 8: 6060, 6060, length, checksum 0
 *     42  magic 0x53 'S'                                  1
 *     43  type: 1 POPUC (r, V, locked), 2 START, 3 START_REQUEST (Alg. 3)
 *     44  src id 1, 45 dst id 1
 *     46  round r_j                                       1
 *     47  V: the proposers whose value is in V            1   bit k = process k
 *     48  of those, the heartbeats (the value "box")      1
 *     49  locked_j                                        1
 *     50  value beats (a value is 64 B x this)            1
 *     51  engine (replication group) id, 0 here           1
 *     52  instance c_j                                    8
 *     60  zero                                            4
 *     64  the values of V that are not heartbeats, ascending proposer id,
 *         value-beats x 64 bytes each
 *
 *   Integers after the UDP header are little endian (our choice). V is sent
 *   in full every round ("full value set relay", 4.2 / A): round 1 carries the
 *   sender's own value, round 2 every value it knows. A heartbeat is a value
 *   too (Alg. 4, line 16) but has no bytes, so it is only a bit.
 *   N <= 8 (one byte per set); the paper's formula N = (MTU - header - 17 B) /
 *   (8 B + 2 B) (6.2) describes a layout for N up to ~140 that is not given.
 *
 * THE DECISION RECORD (S2MM, 3.1), one per decided instance, plus one when
 * the engine stops: a 64-byte header, then N value slots of value-beats x 64
 * bytes at fixed positions (slot k = process k's value; meaningful only where
 * V has k and k is not a heartbeat). Written into a host ring of fixed-size
 * slots by scar_s2mm (data, then a 64-byte completion descriptor).
 *
 *     0   magic 'SCR1' 4
 *     4   kind 1                1 DECIDE, 2 HALT
 *     5   node 1, 6 N 1, 7 the round of the decision 1
 *     8   instance 8
 *     16  V 1, 17 heartbeats 1, 18 locked 1, 19 suspect 1
 *     20  halt reason 1 (1 suspected more than t, 2 behind, 3 decision ring
 *         full, 4 proposal read error), 21 value beats 1, 22 engine (replication
 *         group) 1, 23 zero 1
 *     24  decide ts: ns 4, sec[15:0] 2, 30 zero 2   (PHC)
 *     32  propose ts: ns 4, sec[15:0] 2, 38 zero 26 (the instance's start)
 *     64  slot 0, slot 1, ... slot N-1
 *
 *   The completion descriptor (64 bytes, ring of its own): as Waverunner's,
 *   magic 'SCRC'.
 *
 * THE HOST'S PROPOSAL ENTRY (the request; shared with Synsus and Waverunner)
 *   One 2 KiB slot of the proposal ring: 64 bytes ignored, the value from
 *   offset 64. One value size per run (CFG_VALUE_BYTES, 64 .. 1024 in 64-byte
 *   steps).
 */

localparam [15:0] SCAR_ETHERTYPE    = 16'h0800;
localparam [15:0] SCAR_UDP_PORT     = 16'd6060;
localparam [7:0]  SCAR_MAGIC        = 8'h53;

localparam [1:0]  SCAR_T_POPUC      = 2'd1;
localparam [1:0]  SCAR_T_START      = 2'd2;
localparam [1:0]  SCAR_T_START_REQ  = 2'd3;

localparam integer SCAR_OFF_MAGIC   = 42;
localparam integer SCAR_OFF_TYPE    = 43;
localparam integer SCAR_OFF_SRC     = 44;
localparam integer SCAR_OFF_DST     = 45;
localparam integer SCAR_OFF_ROUND   = 46;
localparam integer SCAR_OFF_VALUES  = 47;
localparam integer SCAR_OFF_HB      = 48;
localparam integer SCAR_OFF_LOCKED  = 49;
localparam integer SCAR_OFF_VBEATS  = 50;
localparam integer SCAR_OFF_GROUP   = 51;
localparam integer SCAR_OFF_INST    = 52;

localparam [7:0]  SCAR_R_DECIDE     = 8'd1;
localparam [7:0]  SCAR_R_HALT       = 8'd2;

localparam [7:0]  SCAR_H_SUSPECT    = 8'd1;
localparam [7:0]  SCAR_H_BEHIND     = 8'd2;
localparam [7:0]  SCAR_H_RING_FULL  = 8'd3;
localparam [7:0]  SCAR_H_PROP_ERROR = 8'd4;

localparam [31:0] SCAR_REC_MAGIC    = 32'h31524353;   // "SCR1"
localparam [31:0] SCAR_CPL_MAGIC    = 32'h43524353;   // "SCRC"

localparam integer SCAR_VB_MAX      = 16;             // value beats: 1 KiB
localparam integer SCAR_N_MAX       = 8;
