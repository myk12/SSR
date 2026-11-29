/* ===============================================================
 *   fabric_qos_tc: fabric_qos + an IEEE 1588 transparent clock (Synsus, 2026-10-30)
 * ===============================================================
 *
 * fabric_qos (below, unchanged) plus a one-step end-to-end transparent clock
 * for PTP over Ethernet (ethertype 0x88F7, ptp4l -2): for an event message
 * (Sync, Delay_Req) the switch adds the time the frame spent inside it - its
 * queueing included - to the message's correctionField, and ptp4l subtracts
 * the correction (Sync + Follow_Up for the master-to-slave delay, the
 * Delay_Req's, copied into the Delay_Resp, for the other way). A Sync that
 * waited 100 us behind a burst then measures as if it had not waited.
 * Why (the PTP runs under incast of 2026-10-29): with PTP in a shared queue, a Sync
 * delayed by a burst reads up to 160 us off, and ptp4l's servo re-estimates
 * the frequency from such readings (clock errors of tens of us for ~0.4 s).
 *
 * How, with Tofino 2's egress-MAC support (t2na: update_delay_on_tx and the
 * ptp_metadata_t header prepended to the frame), following GEANT's
 * ptp-tofino ptp_dp_tc_1s.p4: the ingress pipeline subtracts the frame's
 * ingress MAC timestamp (ns, shifted into correctionField's ns x 2^16 units)
 * from correctionField IN THE FRAME; the egress pipeline removes the 8-byte
 * field from the frame and hands its top 48 bits (whole ns) to the egress
 * MAC as updated_cf, and the MAC re-inserts the field at cf_byte_offset as
 * updated_cf + its transmit timestamp: correction + (tx - rx) leaves the
 * switch. No bridged header: the frame carries the intermediate value from
 * ingress to egress (every copy of a multicast Sync gets its own tx time).
 * t_tc (ingress) and t_tc_eg (egress) select the messages, by messageType;
 * both are filled or both empty (apply_qos.py, QOS_MODE word `tc`). Empty,
 * the program is fabric_qos (not in this release; t_tc and t_tc_eg
 * are what this file adds to it).
 *
 * ---- fabric_qos's header ----
 *
 * fabric_basic (below, unchanged) plus one table, t_qos, that picks the
 * packet's egress queue (ig_intr_tm_md.qid) from its ethertype and UDP
 * destination port. Empty, it changes nothing: every packet uses queue 0, as
 * in fabric_basic ("shared queue"). With an entry for a protocol's traffic
 * (e.g. ethertype 0x88B5, Synsus) to a queue the traffic manager serves at strict
 * priority (bfrt tm.queue.sched_cfg, set by apply_qos.py), that traffic never
 * waits behind other traffic in the same egress port. Built for Synsus's
 * cross-traffic experiment.
 *
 * A second table, t_xdrop in the egress pipeline, drops frames after the
 * traffic manager has scheduled them (empty: drops nothing). It was meant to let
 * cross traffic share a NIC port's egress queue without reaching the NIC, and
 * it does NOT do that (measured 2026-10-16): a frame dropped in egress takes no
 * wire time, so the traffic manager dequeues such frames as fast as they arrive
 * and the queue never builds (300 Gb/s into a 100 Gb/s port: watermark 0-2
 * cells; delivered, 40272). The experiment now delivers the cross traffic to
 * the NIC (whose Synsus app drops host frames it cannot pass on, rev108) and leaves
 * t_xdrop empty; the table stays for that record.
 *
 * ---- fabric_basic's header ----
 *
 * This program intentionally does not encode a logical topology such
 * as spine/leaf, folded Clos, or OCS. The control plane owns topology
 * interpretation and installs forwarding rules.
 *
 * Core abstraction:
 *
 *   (ingress_port, dst_mac) -> unicast egress port | multicast group | drop
 *
 * Protocol multicast such as ARP broadcast and PTP multicast should be
 * represented by per-ingress multicast entries in the same forwarding table.
 * =============================================================== */

#include <core.p4>
#if __TARGET_TOFINO__ == 2
#include <t2na.p4>
#else
#include <tna.p4>
#endif

#include "include/headers.p4"
#include "include/util.p4"

const bit<16> ETHERTYPE_PTP = 16w0x88F7;

/* the PTP common header's first 8 bytes (IEEE 1588-2008 13.3) and, as a header of its own, correctionField:
   the egress pipeline removes it from the frame and the egress MAC re-inserts it (the layout of GEANT's
   ptp-tofino ptp_dp_tc_1s.p4) */
header ptp_h {
    bit<4>  transport_specific;
    bit<4>  message_type;          // 0 Sync, 1 Delay_Req, 8 Follow_Up, 9 Delay_Resp, ...
    bit<4>  reserved0;
    bit<4>  version;
    bit<16> message_length;
    bit<8>  domain;
    bit<8>  reserved1;
    bit<16> flags;
}

header ptp_cf_h {
    bit<64> value;                 // ns x 2^16
}

struct header_t {
    ethernet_h ethernet;
    ptp_h      ptp;
    ptp_cf_h   ptp_cf;
    ipv4_h     ipv4;
    udp_h      udp;
}

struct metadata_t {
    bit<64> tc_ts;                 // the ingress MAC timestamp in correctionField's units (ns x 2^16)
}

parser IngressParser(
    packet_in packet,
    out header_t hdr,
    out metadata_t ig_md,
    out ingress_intrinsic_metadata_t ig_intr_md
) {
    TofinoIngressParser() tofino_parser;

    state start {
        tofino_parser.apply(packet, ig_intr_md);
        ig_md.tc_ts = 0;
        transition parse_ethernet;
    }

    state parse_ethernet {
        packet.extract(hdr.ethernet);
        transition select(hdr.ethernet.ether_type) {
            ETHERTYPE_IPV4: parse_ipv4;
            ETHERTYPE_PTP: parse_ptp;
            default: accept;
        }
    }

    state parse_ptp {
        packet.extract(hdr.ptp);
        packet.extract(hdr.ptp_cf);
        transition accept;
    }

    state parse_ipv4 {
        packet.extract(hdr.ipv4);
        transition select(hdr.ipv4.protocol) {
            IP_PROTOCOLS_UDP: parse_udp;
            default: accept;
        }
    }

    state parse_udp {
        packet.extract(hdr.udp);
        transition accept;
    }
}

control Ingress(
    inout header_t hdr,
    inout metadata_t ig_md,
    in ingress_intrinsic_metadata_t ig_intr_md,
    in ingress_intrinsic_metadata_from_parser_t ig_intr_prsr_md,
    inout ingress_intrinsic_metadata_for_deparser_t ig_intr_dprsr_md,
    inout ingress_intrinsic_metadata_for_tm_t ig_intr_tm_md
) {
    action drop() {
        ig_intr_dprsr_md.drop_ctl = 0x1;
    }

    action set_unicast_port(PortId_t port) {
        ig_intr_tm_md.ucast_egress_port = port;
    }

    action set_multicast_group(MulticastGroupId_t mcast_grp, bit<16> rid) {
        ig_intr_tm_md.mcast_grp_a = mcast_grp;
        ig_intr_tm_md.rid = rid;
        ig_intr_tm_md.enable_mcast_cutthru = 1;
    }

    action set_qid(QueueId_t qid) {
        ig_intr_tm_md.qid = qid;
    }

    /* the transparent clock's first half: correction - ingress time, in the frame */
    action tc_ingress() {
        hdr.ptp_cf.value = hdr.ptp_cf.value - ig_md.tc_ts;
    }

    table t_tc {
        key = {
            hdr.ptp.message_type: exact;
        }
        actions = {
            tc_ingress;
            NoAction;
        }
        size = 16;
        default_action = NoAction();
    }

    /* the egress queue: by ethertype, and UDP destination port when there is one */
    table t_qos {
        key = {
            hdr.ethernet.ether_type: ternary;
            hdr.udp.isValid(): ternary;
            hdr.udp.dst_port: ternary;
        }
        actions = {
            set_qid;
            NoAction;
        }
        size = 64;
        default_action = NoAction();
    }

    table t_forward {
        key = {
            ig_intr_md.ingress_port: exact;
            hdr.ethernet.dst_addr: exact;
        }
        actions = {
            set_unicast_port;
            set_multicast_group;
            drop;
        }
        size = 8192;
        default_action = drop();
    }

    apply {
        if (!hdr.ethernet.isValid()) {
            drop();
            return;
        }

        t_forward.apply();
        t_qos.apply();
        if (hdr.ptp.isValid()) {
            ig_md.tc_ts[63:16] = ig_intr_md.ingress_mac_tstamp;
            t_tc.apply();
        }
    }
}

control IngressDeparser(
    packet_out packet,
    inout header_t hdr,
    in metadata_t ig_md,
    in ingress_intrinsic_metadata_for_deparser_t ig_intr_dprsr_md
) {
    apply {
        packet.emit(hdr.ethernet);
        packet.emit(hdr.ptp);
        packet.emit(hdr.ptp_cf);
        packet.emit(hdr.ipv4);
        packet.emit(hdr.udp);
    }
}

struct egress_metadata_t {
    ptp_metadata_t tc_md;          // prepended to the frame for the egress MAC, which consumes it
}

parser EgressParser(
    packet_in packet,
    out header_t hdr,
    out egress_metadata_t eg_md,
    out egress_intrinsic_metadata_t eg_intr_md
) {
    TofinoEgressParser() tofino_parser;

    state start {
        tofino_parser.apply(packet, eg_intr_md);
        transition parse_ethernet;
    }

    state parse_ethernet {
        packet.extract(hdr.ethernet);
        transition select(hdr.ethernet.ether_type) {
            ETHERTYPE_IPV4: parse_ipv4;
            ETHERTYPE_PTP: parse_ptp;
            default: accept;
        }
    }

    state parse_ptp {
        packet.extract(hdr.ptp);
        packet.extract(hdr.ptp_cf);
        transition accept;
    }

    state parse_ipv4 {
        packet.extract(hdr.ipv4);
        transition select(hdr.ipv4.protocol) {
            IP_PROTOCOLS_UDP: parse_udp;
            default: accept;
        }
    }

    state parse_udp {
        packet.extract(hdr.udp);
        transition accept;
    }
}

control Egress(
    inout header_t hdr,
    inout egress_metadata_t eg_md,
    in egress_intrinsic_metadata_t eg_intr_md,
    in egress_intrinsic_metadata_from_parser_t eg_intr_from_prsr,
    inout egress_intrinsic_metadata_for_deparser_t eg_intr_md_for_dprsr,
    inout egress_intrinsic_metadata_for_output_port_t eg_intr_md_for_oport
) {
    action xdrop() {
        eg_intr_md_for_dprsr.drop_ctl = 0x1;
    }

    /* drop after queueing: the cross traffic, by IPv4/UDP destination port */
    table t_xdrop {
        key = {
            hdr.ipv4.isValid(): ternary;
            hdr.udp.dst_port: ternary;
        }
        actions = {
            xdrop;
            NoAction;
        }
        size = 16;
        default_action = NoAction();
    }

    /* the transparent clock's second half: correctionField leaves the frame and the egress MAC
       re-inserts it as updated_cf + its tx time (whole ns) at frame byte 22 = 14 (Ethernet) + 8
       (correctionField's offset in the PTP header). The MAC also patches a UDP checksum, 2 bytes at
       cksum_off, and 0 does NOT turn that off (2026-10-30: offset 0 rewrote the Syncs' destination MAC
       01:1b:19.. -> fd:f9:19..); PTP over Ethernet has no checksum, so apply_qos.py points it at PTP header
       bytes 16..17 (frame 30), reserved (messageTypeSpecific in 1588-2019) and ignored by ptp4l */
    action tc_egress(bit<8> cksum_off) {
        eg_intr_md_for_oport.update_delay_on_tx = 1;
        eg_md.tc_md.setValid();
        eg_md.tc_md.udp_cksum_byte_offset = cksum_off;
        eg_md.tc_md.cf_byte_offset = 22;
        eg_md.tc_md.updated_cf = hdr.ptp_cf.value[63:16];
        hdr.ptp_cf.setInvalid();
    }

    table t_tc_eg {
        key = {
            hdr.ptp.message_type: exact;
        }
        actions = {
            tc_egress;
            NoAction;
        }
        size = 16;
        default_action = NoAction();
    }

    apply {
        t_xdrop.apply();
        if (hdr.ptp.isValid()) {
            t_tc_eg.apply();
        }
    }
}

control EgressDeparser(
    packet_out packet,
    inout header_t hdr,
    in egress_metadata_t eg_md,
    in egress_intrinsic_metadata_for_deparser_t eg_intr_dprsr_md
) {
    apply {
        packet.emit(eg_md.tc_md);
        packet.emit(hdr.ethernet);
        packet.emit(hdr.ptp);
        packet.emit(hdr.ptp_cf);
        packet.emit(hdr.ipv4);
        packet.emit(hdr.udp);
    }
}

Pipeline(
    IngressParser(),
    Ingress(),
    IngressDeparser(),
    EgressParser(),
    Egress(),
    EgressDeparser()
) pipe;

Switch(pipe) main;
