#!/usr/bin/env python3
"""synsus_counters.py [DEV] - the Synsus core's event counters (kernel/synsus_regs.h 0x400-0x534) from the register page of
/dev/synsusN (mmap offset SYNSUS_MMAP_REGS), one `name=value` line. Read-only: safe while the cluster runs (root)."""
import mmap, os, struct, sys

REGS = {"halts": 0x410, "time_faults": 0x414, "tx_ctrl": 0x440, "tx_pay": 0x444, "tx_overrun": 0x44c, "tx_missed": 0x450,
        "rx_frames": 0x480, "rx_ctrl": 0x488, "rx_ctrl_late": 0x490, "rx_window_drop": 0x494, "rx_member_drop": 0x498,
        "rx_sound_drop": 0x49c, "rx_run_drop": 0x4a0, "rx_round_drop": 0x4a4, "rx_stall": 0x4a8, "rx_ack_disagree": 0x4b0,
        "stage_full": 0x504, "pay_starve": 0x514, "pres_late": 0x51c, "pres_err": 0x520, "pres_err_miss": 0x524}
fd = os.open(sys.argv[1] if len(sys.argv) > 1 else "/dev/synsus0", os.O_RDWR)
m = mmap.mmap(fd, 4096, mmap.MAP_SHARED, mmap.PROT_READ, offset=0x30000000)
print(" ".join("%s=%d" % (k, struct.unpack_from("<I", m, off)[0]) for k, off in REGS.items()))
