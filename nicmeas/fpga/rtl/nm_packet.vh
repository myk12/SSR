// nicmeas - the measurement frame (DESIGN.md section 4)
//
// A UDP/IPv4 frame to port NM_UDP_PORT whose payload starts with the
// measurement header: hopvar's hopvar_hdr_v1 (testbed-fabric vartest) with
// ts_count turned into flow_id, two bytes of padding so the stamp slots fill
// the second 64-byte beat, and the reserved word dropped. Every frame carries
// it, measured and load alike, so the receiver can count every flow.
//
//   beat 0 (bytes 0..63, written by the generator; big-endian fields)
//     0  Ethernet, 14 IPv4, 34 UDP (checksum 0): the host tool's template
//     42 magic "NME1"   46 ver   48 hdr_len (86)
//     50 seq (64; the generator counts 32 bits, the upper half is 0)
//     58 flags: bit 0 the measured flow (its frames become records),
//        bits 3:1 the transmitting port, bit 4 a host frame (sent by an
//        application through Corundum's host path, handed back to the host
//        at the receiving interface instead of being taken off there)
//     60 flow_id (16; the counters use bits 3:0)   62 pad
//   beat 1 (bytes 64..127): ten 48-bit stamp slots at 64 + 6k and the
//   valid bitmap at 124 (bit k = slot k written). A NIC stamp is the relative
//   PTP clock's 32-bit ns, zero-extended to 48 bits (a Tofino stamp, if a
//   switch program ever writes slots 3 and 4, is 48-bit ns already).
//
// The taps write beat 1, not beat 0, for nicprobe's reason: a tap learns that
// a frame is ours at its first beat's handshake and writes one beat later
// from a register, so the match and the stamp mux never share a
// combinational path through Corundum's streams (322 MHz on the direct taps).
// Everything a tap needs for the match (ethertype, IP protocol, UDP port,
// magic) lies in beat 0.

localparam [15:0] NM_ETHERTYPE = 16'h0800;
localparam [7:0]  NM_IP_PROTO  = 8'd17;
localparam [15:0] NM_UDP_PORT  = 16'd6070;
localparam [31:0] NM_MAGIC     = 32'h4E4D4531;   // "NME1"
localparam [15:0] NM_VER       = 16'd1;
localparam [15:0] NM_HDR_LEN   = 16'd86;         // bytes 42..127

localparam integer NM_TEMPLATE_LEN  = 42;        // Ethernet + IPv4 + UDP
localparam integer NM_OFF_ETHERTYPE = 12;
localparam integer NM_OFF_IP_LEN    = 16;        // IPv4 total length: frame length - 14
localparam integer NM_OFF_IP_PROTO  = 23;
localparam integer NM_OFF_UDP_DPORT = 36;
localparam integer NM_OFF_MAGIC     = 42;
localparam integer NM_OFF_VER       = 46;
localparam integer NM_OFF_HDR_LEN   = 48;
localparam integer NM_OFF_SEQ       = 50;        // 64 bits; the low 32 at 54
localparam integer NM_OFF_SEQ_LO    = 54;
localparam integer NM_OFF_FLAGS     = 58;
localparam integer NM_OFF_FLOW      = 60;

localparam integer NM_OFF_SLOT0     = 64;        // slot k at 64 + 6k
localparam integer NM_OFF_VALID     = 124;

// the slots (DESIGN.md section 4)
localparam integer NM_SLOT_GEN       = 0;
localparam integer NM_SLOT_SYNC_TX   = 1;
localparam integer NM_SLOT_DIRECT_TX = 2;
localparam integer NM_SLOT_IF_TX_OLD = 3;        // version 3: if_tx on mqnic's own core-clock copy (was reserved for
localparam integer NM_SLOT_IF_RX_OLD = 4;        //   the switch, which never wrote it); and if_rx, likewise: the A/B check
localparam integer NM_SLOT_MAC_RX    = 5;        // record only
localparam integer NM_SLOT_DIRECT_RX = 6;
localparam integer NM_SLOT_SYNC_RX   = 7;
localparam integer NM_SLOT_IF_RX     = 8;        // in the frame for host frames (the record has its own)
localparam integer NM_SLOT_IF_TX     = 9;        // host frames: left the interface's transmit path (after the DMA read)

localparam integer NM_FLAG_HOST      = 4;        // flags bit: a host frame

localparam integer NM_MIN_LEN = 128;
localparam integer NM_FLOWS   = 16;              // counters a port, by flow_id[3:0]

// The transmit tag of a generated frame, as nicprobe's: top bit clear
// (Corundum's tx_engine acts only on completions whose top bit is set, and
// every host frame has it), bit 14 set, seq[13:0] below. A completion with
// tag[15:14] == 2'b01 is ours.
localparam [1:0] NM_TAG_MARK = 2'b01;
