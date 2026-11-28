/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * wvr_regs.h - the Waverunner baseline's register map and host formats,
 * mirrored from fpga/rtl/wvr_csr.v and wvr_packet.vh (their headers are the
 * reference; change them together). Shared by the driver and user space.
 */
#ifndef WVR_REGS_H
#define WVR_REGS_H

#define WVR_RB_TYPE             0x57565201u     /* the app ID */
#define WVR_RB_VERSION          0x00000400u     /* rev 4: followers forward their hosts' requests */

#define WVR_REG_TYPE            0x000
#define WVR_REG_VERSION         0x004
#define WVR_REG_SCRATCH         0x00C
#define WVR_REG_CONTROL         0x010
#define   WVR_CTL_ENABLE          (1u << 0)     /* ACC_ENABLE */
#define   WVR_CTL_LEADER          (1u << 1)     /* isLeader, taken while disabled */
#define   WVR_CTL_PROP_FLUSH      (1u << 8)     /* disabled only */
#define   WVR_CTL_PROP_CLEAR      (1u << 9)
#define WVR_REG_STATUS          0x014
#define   WVR_ST_RUNNING          (1u << 0)
#define   WVR_ST_HALTED           (1u << 1)
#define   WVR_ST_PROP_ERROR       (1u << 2)
#define   WVR_ST_PROP_PENDING     (1u << 3)
#define   WVR_ST_IDLE             (1u << 4)
#define   WVR_ST_FAULT(s)         (((s) >> 8) & 0xff)  /* 1 term, 2 retransmission beyond the buffer */
#define WVR_REG_NODE            0x018           /* id | count << 8 | leader id << 16 | quorum << 24 */
#define WVR_REG_OP_BYTES        0x01C
#define WVR_REG_TERM            0x020
#define WVR_REG_LAST_TERM       0x024
#define WVR_REG_LAST_INDEX      0x028           /* lo, hi at +4 */
#define WVR_REG_COMMIT          0x030
#define WVR_REG_PROP_BASE       0x040
#define WVR_REG_PROP_DEPTH      0x048
#define WVR_REG_PROP_PRODUCER   0x04C
#define WVR_REG_PROP_CONSUMER   0x050
#define WVR_REG_PROP_READS      0x054
#define WVR_REG_LOG_BASE        0x058
#define WVR_REG_LOG_DEPTH       0x060
#define WVR_REG_LOG_CONSUMER    0x064
#define WVR_REG_LOG_PRODUCER    0x068
#define WVR_REG_CPL_BASE        0x06C
#define WVR_REG_CPL_DEPTH       0x074
#define WVR_REG_CPL_CONSUMER    0x078
#define WVR_REG_CPL_PRODUCER    0x07C
#define WVR_REG_SRC_MAC_HI      0x080
#define WVR_REG_SRC_MAC_LO      0x084
#define WVR_REG_STAGE_SLOTS     0x088
#define WVR_REG_RETX_SLOTS      0x08C
#define WVR_REG_RETX_BEATS      0x098           /* RO: the retransmission buffer in beats (a build option; 0 = rev 4 = 4096) */
#define WVR_REG_BATCH           0x090
#define WVR_REG_BATCH_TIMEOUT   0x094
#define WVR_REG_PEER_MAC(k)     (0x0A0 + 8 * (k))   /* lo; hi at +4 */
#define WVR_REG_CNT(k)          (0x100 + 4 * (k))
#define WVR_REG_MATCH(k)        (0x180 + 8 * (k))

#define WVR_CNT_NAMES { "requests", "commits", "rejects_in", "retx_in", "msg_drops", "retx_started", \
			"frames_sent", "tx_appends", "tx_replies", "reply_drops", "rx_appended", "rx_ignored", \
			"retx_sent", "reject_sent", "rx_no_room", "rx_bad", "replies_in", "log_transfers", \
			"log_errors", "prop_reads", "prop_read_errors", "log_staged", "nreq_in", "nreq_drop" }
#define WVR_CNT_COUNT           24

/* sizes */
#define WVR_PROP_SLOT_BYTES     2048            /* a proposal entry: 64 ignored + the operation */
#define WVR_HDR_BYTES           128             /* a frame's / log message's header */
#define WVR_MAX_OP              1984
#define WVR_LOG_SLOT_MAX        (34 * 64)       /* the largest log message slot */
#define WVR_STAGE_BEATS         2048
#define WVR_RETX_BEATS          4096            /* the paper's 256 KiB; a bigger build says so in WVR_REG_RETX_BEATS */
#define WVR_CPL_BYTES           64

/* a run's sizes, from its operation length */
static inline unsigned wvr_frame_beats(unsigned op) { return 2 + (op + 63) / 64; }
static inline unsigned wvr_msg_beats(unsigned op) { unsigned f = wvr_frame_beats(op); return f + (f & 1); }

/* log message types (byte 43 of a message) and fields */
#define WVR_T_APPEND            1               /* an ENTRY */
#define WVR_T_OK                2
#define WVR_T_REJECT            3
#define WVR_T_RETX              4
#define WVR_T_COMMIT            5
#define WVR_T_HALT              6
#define WVR_T_REQUEST           7               /* follower -> leader, never in a log */
#define WVR_OFF_TYPE            43
#define WVR_OFF_SRC             44
#define WVR_OFF_TERM            48
#define WVR_OFF_INDEX           52              /* 6 bytes: prevLogIndex of an ENTRY */
#define WVR_OFF_COMMIT          62              /* 6 bytes */
#define WVR_OFF_FAULT           68

#define WVR_CPL_MAGIC           0x33525657u     /* "WVR3" */

#endif
