/* measurement_headers.p4 - the measurement headers that hybrid_arch.p4 parses and stamps.
 *
 * hybrid_arch.p4 and fabric_qos_tc.p4 include "include/headers.p4" and "include/util.p4", the common
 * files of the Tofino SDE's P4-16 examples (Intel; their license does not allow redistribution, so they
 * are not in this repository). Our only change to them is these two headers, appended to headers.p4
 * before its closing #endif:
 *   meas_hdr_h    the eight-timestamp header of the path-delay measurement (ts4 = switch ingress)
 *   hopvar_hdr_h  the hop-delay header: the switch writes its ingress MAC timestamp into slot
 *                 ts_count at every traversal (ts0 at the first switch ingress), then increments ts_count
 */

// MEAS Headers
const bit<32> MEAS_MAGIC = 0x4d454153;
header meas_hdr_h {
    bit<32> magic; // should be MEAS_MAGIC
    bit<16> ver;
    bit<16> hdr_len;

    bit<64> req_id;

    bit<32> valid_bitmap;
    bit<16> clock_domain;
    bit<16> flags;

    bit<64> ts1;
    bit<64> ts2;
    bit<64> ts3;
    bit<64> ts4;
    bit<64> ts5;
    bit<64> ts6;
    bit<64> ts7;
    bit<64> ts8;

    bit<32> src_dev_id;
    bit<32> sw_id;

    bit<32> queue_meta;
    bit<32> error_bitmap;
}

// HOPVAR Headers
const bit<32> HOPVAR_MAGIC = 0x484f5056;

header hopvar_hdr_h {
    bit<32> magic; // should be HOPVAR_MAGIC
    bit<16> ver;
    bit<16> hdr_len;

    bit<64> req_id;
    bit<16> flags;
    bit<16> ts_count;

    bit<48> ts0;
    bit<48> ts1;
    bit<48> ts2;
    bit<48> ts3;
    bit<48> ts4;
    bit<48> ts5;
    bit<48> ts6;
    bit<48> ts7;
    bit<48> ts8;
    bit<48> ts9;

    bit<32> valid_bitmap;
    bit<32> reserved;
} 

