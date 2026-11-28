/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * scar_regs.h - the scarHW baseline's register map and host formats, mirrored
 * from fpga/rtl/scar_csr.v and scar_packet.vh (their headers are the
 * reference; change them together). Shared by the driver and user space.
 */
#ifndef SCAR_REGS_H
#define SCAR_REGS_H

#define SCAR_RB_TYPE            0x53434801u     /* the app ID */
#define SCAR_RB_VERSION         0x00000300u     /* rev 3: rev 2 + CONTROL.join and the timer restart from its expiry (2026-11-05) */

#define SCAR_REG_TYPE           0x000
#define SCAR_REG_VERSION        0x004
#define SCAR_REG_SCRATCH        0x00C
#define SCAR_REG_CONTROL        0x010
#define   SCAR_CTL_ENABLE         (1u << 0)     /* a rising edge clears every engine state */
#define   SCAR_CTL_JOIN           (1u << 1)     /* with ENABLE: rejoin a running cluster (scar_engine S_JOIN; ours) */
#define   SCAR_CTL_PROP_FLUSH     (1u << 8)     /* disabled only */
#define   SCAR_CTL_PROP_CLEAR     (1u << 9)
#define SCAR_REG_STATUS         0x014
#define   SCAR_ST_STARTED         (1u << 0)
#define   SCAR_ST_RUNNING         (1u << 1)
#define   SCAR_ST_HALTED          (1u << 2)
#define   SCAR_ST_PROP_ERROR      (1u << 3)
#define   SCAR_ST_PROP_PENDING    (1u << 4)
#define   SCAR_ST_IDLE            (1u << 5)
#define   SCAR_ST_REASON(s)       (((s) >> 8) & 0xff)
#define SCAR_REG_NODE           0x018           /* id | N << 8 */
#define SCAR_REG_VALUE_BYTES    0x01C
#define SCAR_REG_ROUND_NS       0x020
#define SCAR_REG_ADJ_NS         0x024
#define SCAR_REG_BOOT_NS        0x028
#define SCAR_REG_STAGE_SLOTS    0x02C
#define SCAR_REG_ENGINES        0x030           /* replication units used (pipelined), 1 = vanilla */
#define SCAR_REG_UNITS          0x034           /* units built (RO) */
#define SCAR_REG_PROP_BASE      0x040
#define SCAR_REG_PROP_DEPTH     0x048
#define SCAR_REG_PROP_PRODUCER  0x04C
#define SCAR_REG_PROP_CONSUMER  0x050
#define SCAR_REG_PROP_READS     0x054
#define SCAR_REG_REC_BASE       0x058
#define SCAR_REG_REC_DEPTH      0x060
#define SCAR_REG_REC_CONSUMER   0x064
#define SCAR_REG_REC_PRODUCER   0x068
#define SCAR_REG_CPL_BASE       0x06C
#define SCAR_REG_CPL_DEPTH      0x074
#define SCAR_REG_CPL_CONSUMER   0x078
#define SCAR_REG_CPL_PRODUCER   0x07C
#define SCAR_REG_SRC_MAC_HI     0x080
#define SCAR_REG_SRC_MAC_LO     0x084
#define SCAR_REG_INSTANCE       0x088           /* lo, hi at +4 */
#define SCAR_REG_ENGINE         0x090           /* round | V << 8 | locked << 16 | suspect << 24 */
#define SCAR_REG_PEER_MAC(k)    (0x0A0 + 8 * (k))   /* lo; hi at +4 */
#define SCAR_REG_CNT(k)         (0x100 + 4 * (k))

#define SCAR_CNT_NAMES { "dispatched", "-", "rec_written", "prop_reads", "decided", "late_decided", "rounds", \
			 "catchups", "merged", "discarded", "proposed", "heartbeats", "starts", "tx_frames", \
			 "rec_errors", "prop_read_errors" }
#define SCAR_CNT_COUNT          16

/* halt reasons (STATUS[15:8], a HALT record's byte 20) */
#define SCAR_H_SUSPECT          1               /* suspected more than t processes (Alg. 2, line 9) */
#define SCAR_H_BEHIND           2               /* a message of a later instance (POPUCmi) */
#define SCAR_H_RING_FULL        3               /* no room for a decision record */
#define SCAR_H_PROP_ERROR       4

/* sizes */
#define SCAR_PROP_SLOT_BYTES    2048            /* a proposal entry: 64 ignored + the value */
#define SCAR_MAX_VALUE          1024
#define SCAR_MAX_N              7
#define SCAR_STAGE_BEATS        2048
#define SCAR_CPL_BYTES          64

/* a run's record slot: the 64-byte header and N value slots, an even number of beats */
static inline unsigned scar_vbeats(unsigned value_bytes) { return (value_bytes + 63) / 64; }
static inline unsigned scar_rec_beats(unsigned n, unsigned value_bytes)
{
	unsigned b = 1 + n * scar_vbeats(value_bytes);
	return b + (b & 1);
}

/* the decision record (scar_packet.vh) */
#define SCAR_REC_MAGIC          0x31524353u     /* "SCR1" */
#define SCAR_CPL_MAGIC          0x43524353u     /* "SCRC" */
#define SCAR_R_DECIDE           1
#define SCAR_R_HALT             2

#endif
