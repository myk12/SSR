/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * nicmeas's registers in BAR 2 (fpga/rtl/nm_csr.v has the same map; change
 * both together) and the frame's layout (fpga/rtl/nm_packet.vh).
 */
#ifndef NM_REGS_H
#define NM_REGS_H

#define NM_ID_VALUE         0x4E4D4501u

#define NM_ID               0x000
#define NM_VERSION          0x004
#define NM_BUILD            0x008   /* {port count, if count, FIFO depth log2} */
#define NM_NOW              0x00C   /* the relative PTP clock, ns (low 32 bits) */
#define NM_CTRL             0x010
#define   NM_CTRL_ENABLE      0x001
#define   NM_CTRL_MEAS        0x002 /* the measured flow: flags bit 0, records at the receiver */
#define   NM_CTRL_PORT_SHIFT  4     /* [6:4] the transmitting port */
#define   NM_CTRL_CLEAR       0x100 /* write: clear the counters, the flow tables and the FIFO */
#define NM_PERIOD           0x014   /* core cycles (4 ns) between bursts, 0 = back to back */
#define NM_JITTER           0x018   /* + (random & mask) cycles */
#define NM_BURST            0x01C
#define NM_LEN              0x020   /* bytes, >= NM_MIN_LEN; the template's IPv4 length must match */
#define NM_COUNT            0x024   /* 0 = no limit */
#define NM_FLOW             0x028   /* flow_id (16 bits; the counters use 3:0) */
#define NM_SAMPLE           0x038   /* record a measured frame if (seq & mask) == 0 */
#define NM_STATUS           0x03C
#define   NM_STATUS_PTP_LOCKED 0x1  /* mqnic's core-clock copy of the PTP clock is locked */
#define   NM_STATUS_CLEAN      0x2  /* version 3: nm_clean_now has its clock (the core-clock stamps come from it) */
#define NM_SENT             0x040
#define NM_MISSED           0x044   /* the generator's backlog overflowed */
#define NM_CPL              0x048   /* generated frames' transmit completions */
#define NM_CPL_COLLIDE      0x04C
#define NM_RX               0x050   /* measured frames at a sink */
#define NM_REC              0x054   /* records filed */
#define NM_REC_DROP         0x058   /* records lost to a full FIFO */
#define NM_REC_COLLIDE      0x05C
#define NM_REC_LEVEL        0x100
#define NM_REC_POP          0x104
#define NM_REC_W(k)         (0x110 + 4 * (k))
#define NM_TEMPLATE(k)      (0x200 + 4 * (k))   /* k = 0..10: bytes 4k..4k+3, byte 4k in bits 7:0 */
#define NM_FLOW_REG(p, f, w) (0x400 + 0x100 * (p) + 0x10 * (f) + 4 * (w))
enum { NM_FW_ARRIVED, NM_FW_RECEIVED, NM_FW_LOST, NM_FW_LATE };

/* A record: ten words. */
enum {
	NM_W_SEQ, NM_W_INFO, NM_W_GEN, NM_W_SYNC_TX, NM_W_DIRECT_TX, NM_W_MAC_TX,
	NM_W_MAC_RX, NM_W_DIRECT_RX, NM_W_SYNC_RX, NM_W_IF_RX, NM_W_COUNT
};
#define NM_INFO_MAC_TX_OK   0x80000000u
#define NM_INFO_BAD         0x40000000u          /* the MAC flagged the frame */
#define NM_INFO_RX_IF(i)    (((i) >> 27) & 7)
#define NM_INFO_FLAGS(i)    (((i) >> 16) & 0xff) /* bit 0 measured, 3:1 the port */
#define NM_INFO_LEN(i)      ((i) & 0xffff)

#define NM_UDP_PORT         6070
#define NM_TEMPLATE_LEN     42
#define NM_MIN_LEN          128
#define NM_FLOWS            16
#define NM_CORE_NS          4                     /* the core clock's period, nominal */
#define NM_WIRE_EXTRA       24                    /* FCS, preamble, inter-frame gap: bytes on the wire beyond a frame */

#endif
