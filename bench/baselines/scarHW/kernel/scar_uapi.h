/* SPDX-License-Identifier: BSD-2-Clause-Views */
/*
 * scar_uapi.h - /dev/scarN: what user space sees of mqnic_app_scar.ko.
 *
 * The driver allocates the three rings at probe (the proposal ring, the
 * decision record ring, its completion descriptors), programs their bases,
 * and maps them, with the register page, into whoever opens the device.
 * Everything else - configuration (the record ring's depth depends on N and
 * the value size), enabling, proposing, reading decisions - is user space
 * writing registers and memory directly, as Synsus's zero-copy path does
 * (control/scar_dev.c).
 */
#ifndef SCAR_UAPI_H
#define SCAR_UAPI_H

#include <linux/ioctl.h>
#include <linux/types.h>

/* mmap() offsets */
#define SCAR_MMAP_PROP_RING     0x00000000ULL   /* 2^prop_depth_log2 entries of 2 KiB */
#define SCAR_MMAP_REC_RING      0x10000000ULL   /* rec_ring_bytes: record slots of the run's size */
#define SCAR_MMAP_CPL_RING      0x20000000ULL   /* 2^cpl_depth_log2 completion descriptors of 64 B */
#define SCAR_MMAP_REGS          0x30000000ULL   /* the register page, 4 KiB, uncached */

struct scar_info {
	__u32 rb_version;
	__u32 prop_depth_log2;
	__u32 cpl_depth_log2;
	__u32 reserved0;
	__u64 prop_ring_bytes;
	__u64 rec_ring_bytes;
	__u64 cpl_ring_bytes;
	__s32 numa_node;
	__u32 reserved[7];
};

#define SCAR_IOC_MAGIC          'S'
#define SCAR_IOC_GET_INFO       _IOR(SCAR_IOC_MAGIC, 0x41, struct scar_info)

#endif
