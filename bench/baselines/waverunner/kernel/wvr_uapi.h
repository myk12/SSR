/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * wvr_uapi.h - /dev/wvrN: what user space sees of mqnic_app_wvr.ko.
 *
 * The driver allocates the three rings at probe (the proposal ring, the
 * user-space log, the log's completion descriptors), programs their bases and
 * depths, and maps them, with the register page, into whoever opens the
 * device. Everything else - configuration, enabling, proposing, reading the
 * log - is user space writing registers and memory directly, as Synsus's
 * zero-copy path does (control/wvr_dev.c).
 */
#ifndef WVR_UAPI_H
#define WVR_UAPI_H

#include <linux/ioctl.h>
#include <linux/types.h>

/* mmap() offsets */
#define WVR_MMAP_PROP_RING      0x00000000ULL   /* 2^prop_depth_log2 entries of 2 KiB */
#define WVR_MMAP_LOG_RING       0x10000000ULL   /* 2^log_depth_log2 message slots of up to 34 x 64 B */
#define WVR_MMAP_CPL_RING       0x20000000ULL   /* 2^cpl_depth_log2 completion descriptors of 64 B */
#define WVR_MMAP_REGS           0x30000000ULL   /* the register page, 4 KiB, uncached */

struct wvr_info {
	__u32 rb_version;
	__u32 prop_depth_log2;
	__u32 log_depth_log2;
	__u32 cpl_depth_log2;
	__u64 prop_ring_bytes;
	__u64 log_ring_bytes;
	__u64 cpl_ring_bytes;
	__s32 numa_node;
	__u32 reserved[7];
};

#define WVR_IOC_MAGIC           'W'
#define WVR_IOC_GET_INFO        _IOR(WVR_IOC_MAGIC, 0x01, struct wvr_info)

#endif
