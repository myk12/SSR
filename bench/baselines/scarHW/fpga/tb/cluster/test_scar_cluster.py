"""test_scar_cluster.py - three scarHW replicas (scar_dataplane, unmodified RTL)
with host memory, Corundum's three DMA engines, the PHCs and the switch modelled here.

The clock is driven by hand, one loop for all nodes: with the clock low every
handshake of the coming edge is sampled (valid and ready as they stand), the
edge is taken, then every model drives its inputs for the next cycle. So a
model never reacts to a value inside the cycle it was produced in, as the
real engines do not.

Models, per node:
  data DMA read    a proposal read lands in the request buffer's RAM one row
                   (128 bytes) a cycle after a random 60-160 cycle latency
  data DMA write   a record: rows read back through the staging RAM's read
                   port, then written to host memory, status after a latency
  ctrl DMA write   a completion descriptor: the same through its read port
  the PHC          ns = 4 x cycle x (1 + drift) + offset, per node
  the port         frames out of lane 0 to the switch; frames in from it
  the host         proposal ring, record ring, completion ring; the
                   application reads the records and rings the doorbells
The switch delivers a frame after a fixed latency to the node owning its
destination MAC, unless the test's drop rule says otherwise.
"""
import collections
import os
import random
import struct

import cocotb
from cocotb.triggers import Timer, RisingEdge

T_POPUC, T_START, T_START_REQ = 1, 2, 3
K_DECIDE, K_HALT = 1, 2

# ---- registers (scar_csr.v)
R_CONTROL, R_STATUS, R_NODE, R_VALUE, R_ROUND, R_ADJ, R_BOOT, R_STAGE = 0x010, 0x014, 0x018, 0x01C, 0x020, 0x024, 0x028, 0x02C
R_PROP_BASE, R_PROP_DEPTH, R_PROP_PROD, R_PROP_CONS = 0x040, 0x048, 0x04C, 0x050
R_REC_BASE, R_REC_DEPTH, R_REC_CONS, R_REC_PROD = 0x058, 0x060, 0x064, 0x068
R_CPL_BASE, R_CPL_DEPTH, R_CPL_CONS = 0x06C, 0x074, 0x078
R_SRC_MAC_HI, R_SRC_MAC_LO, R_INST, R_ENGINE, R_PEER, R_CNT = 0x080, 0x084, 0x088, 0x090, 0x0A0, 0x100
R_ENGINES = 0x030
CNT = ["dispatched", "_1", "rec_written", "prop_reads", "decided", "late_decided", "rounds", "catchups", "merged",
       "discarded", "proposed", "heartbeats", "starts", "tx_frames", "rec_errors", "prop_read_errors"]

PROP_BASE, PROP_DEPTH = 0x0100000, 8        # 256 x 2 KiB
REC_BASE, REC_DEPTH = 0x0200000, 9          # 512 records of at most 130 beats
REC_SLOT_MAX = 130 * 64
CPL_BASE, CPL_DEPTH = 0x1400000, 12         # 4096 x 64 B
SEG_ADDR_W = 12                              # RAM_ADDR_WIDTH 19 - log2(2 x 64)
M512 = (1 << 512) - 1


def mac(i):
    return 0x020000000010 + i


def value(node, k, n):
    """request k of node: its first 8 bytes say whose it is"""
    head = struct.pack("<HHI", 0xA5A5, node, k)
    return head + bytes(((node * 31 + k * 7 + j) & 0xFF) for j in range(n - 8))


class Memory:
    def __init__(self):
        self.regions = [[PROP_BASE, bytearray(2048 << PROP_DEPTH)], [REC_BASE, bytearray(REC_SLOT_MAX << REC_DEPTH)],
                        [CPL_BASE, bytearray(64 << CPL_DEPTH)]]

    def _find(self, addr, n):
        for base, buf in self.regions:
            if base <= addr and addr + n <= base + len(buf):
                return buf, addr - base
        raise AssertionError("DMA outside host memory: %x + %d" % (addr, n))

    def read(self, addr, n):
        buf, o = self._find(addr, n)
        return bytes(buf[o:o + n])

    def write(self, addr, data):
        buf, o = self._find(addr, len(data))
        buf[o:o + len(data)] = data


class WriteEngine:
    """One DMA write engine (data or control): descriptors in order, the bytes
    read back through the app's RAM read port, then host memory, then status."""

    def __init__(self, node, prefix, ram):
        self.n, self.p, self.ram = node, prefix, ram
        self.q = collections.deque()          # (dma_addr, ram_addr, len, tag)
        self.act = None                       # [desc, rows, next_cmd_row, seg0 data list, seg1 data list]
        self.status = collections.deque()     # (due, tag)
        self.cmd_drive = None

    def sample(self, d):
        if int(getattr(d, "m_axis_%s_dma_write_desc_valid" % self.p).value):
            self.q.append((int(getattr(d, "m_axis_%s_dma_write_desc_dma_addr" % self.p).value),
                           int(getattr(d, "m_axis_%s_dma_write_desc_ram_addr" % self.p).value),
                           int(getattr(d, "m_axis_%s_dma_write_desc_len" % self.p).value),
                           int(getattr(d, "m_axis_%s_dma_write_desc_tag" % self.p).value)))
        if self.act is not None:
            a = self.act
            if self.cmd_drive is not None:
                ready = int(getattr(d, "%s_dma_ram_rd_cmd_ready" % self.ram).value) & 3
                if ready == 3:
                    a[2] += 1
            valid = int(getattr(d, "%s_dma_ram_rd_resp_valid" % self.ram).value) & 3
            data = int(getattr(d, "%s_dma_ram_rd_resp_data" % self.ram).value)
            if valid & 1:
                a[3].append(data & M512)
            if valid & 2:
                a[4].append((data >> 512) & M512)
            if len(a[3]) >= a[1] and len(a[4]) >= a[1]:
                dma_addr, ram_addr, ln, tag = a[0]
                raw = b"".join(a[3][r].to_bytes(64, "little") + a[4][r].to_bytes(64, "little") for r in range(a[1]))
                self.n.mem.write(dma_addr, raw[:ln])
                self.status.append((self.n.tb.now + 8, tag))
                self.act = None

    def drive(self, d):
        if self.act is None and self.q:
            desc = self.q.popleft()
            rows = (desc[2] + 127) // 128
            self.act = [desc, rows, 0, [], []]
        self.cmd_drive = None
        if self.act is not None and self.act[2] < self.act[1]:
            row = self.act[0][1] // 128 + self.act[2]
            self.cmd_drive = row
            getattr(d, "%s_dma_ram_rd_cmd_addr" % self.ram).value = row | (row << SEG_ADDR_W)
            getattr(d, "%s_dma_ram_rd_cmd_valid" % self.ram).value = 3
        else:
            getattr(d, "%s_dma_ram_rd_cmd_valid" % self.ram).value = 0
        sv = getattr(d, "s_axis_%s_dma_write_desc_status_valid" % self.p)
        if self.status and self.status[0][0] <= self.n.tb.now:
            _, tag = self.status.popleft()
            getattr(d, "s_axis_%s_dma_write_desc_status_tag" % self.p).value = tag
            getattr(d, "s_axis_%s_dma_write_desc_status_error" % self.p).value = 0
            sv.value = 1
        else:
            sv.value = 0



class Node:
    def __init__(self, tb, idx, dut):
        self.tb, self.i, self.d = tb, idx, dut
        self.mem = Memory()
        self.reads = []                        # [due, dma_addr, ram_addr, len, tag]
        self.rd_act = None                     # [rows of (addr, be, data), tag]
        self.rd_status = None
        self.wr = WriteEngine(self, "data", "data")
        self.cwr = WriteEngine(self, "ctrl", "ctrl")
        self.tx_buf = bytearray()
        self.tx_credit = 0.0                  # the port's line rate (Cluster.line), in beats
        self.rx_q = collections.deque()        # (due, frame)
        self.rx_cur = None                     # [frame, offset]
        self.reg_q = collections.deque()       # [kind, addr, data, event, result]
        self.reg_act = None
        self.offset, self.drift = 0, 0.0       # the PHC
        self.recs = []                         # every record read, in order
        self.cpls = 0
        self.rec_seq = 0
        self.prod = 0
        self.posted_t = {}                     # own request k -> cycle posted
        for name in ["reg_wr_en", "reg_rd_en", "m_axis_data_dma_read_desc_ready", "m_axis_data_dma_write_desc_ready",
                     "m_axis_ctrl_dma_write_desc_ready", "s_axis_data_dma_read_desc_status_valid",
                     "s_axis_data_dma_write_desc_status_valid", "s_axis_ctrl_dma_write_desc_status_valid",
                     "data_dma_ram_wr_cmd_valid", "data_dma_ram_rd_cmd_valid", "ctrl_dma_ram_rd_cmd_valid",
                     "s_axis_if_tx_tvalid", "s_axis_if_rx_tvalid", "s_axis_if_tx_cpl_valid", "s_axis_if_rx_tuser",
                     "ptp_sync_ts_tod_step", "ptp_sync_ts_rel_step", "ptp_sync_locked", "s_axis_if_rx_tid",
                     "s_axis_if_rx_tdest", "s_axis_if_tx_tid", "s_axis_if_tx_tdest", "s_axis_if_tx_tuser",
                     "s_axis_if_tx_tkeep", "s_axis_if_tx_tlast", "s_axis_if_tx_tdata", "s_axis_if_rx_tlast",
                     "s_axis_if_rx_tkeep", "s_axis_if_rx_tdata", "data_dma_ram_wr_cmd_sel", "data_dma_ram_rd_cmd_sel",
                     "ctrl_dma_ram_rd_cmd_sel", "s_axis_if_tx_cpl_ts", "s_axis_if_tx_cpl_tag", "reg_wr_strb",
                     "ptp_sync_ts_tod", "ptp_sync_ts_rel", "ptp_clk", "ptp_rst", "ptp_sample_clk", "ptp_td_sd",
                     "ptp_pps", "ptp_pps_str", "ptp_sync_pps", "ptp_sync_pps_str", "ptp_perout_locked",
                     "ptp_perout_error", "ptp_perout_pulse"]:
            getattr(dut, name).value = 0
        dut.m_axis_data_dma_read_desc_ready.value = 1
        dut.m_axis_data_dma_write_desc_ready.value = 1
        dut.m_axis_ctrl_dma_write_desc_ready.value = 1
        dut.data_dma_ram_rd_resp_ready.value = 3
        dut.ctrl_dma_ram_rd_resp_ready.value = 3
        dut.m_axis_if_tx_tready.value = 3
        dut.m_axis_if_rx_tready.value = 3
        dut.m_axis_if_tx_cpl_ready.value = 3

    def phc(self):
        return int(self.tb.now * 4 * (1.0 + self.drift)) + self.offset + 1000000

    # ---------------------------------------------------------------- per cycle
    def sample(self):
        d = self.d
        if self.reg_act is not None:
            k = self.reg_act
            if k[0] == "w" and int(d.reg_wr_ack.value):
                k[3].set()
                self.reg_act = None
            elif k[0] == "r" and int(d.reg_rd_ack.value):
                k[4] = int(d.reg_rd_data.value)
                k[3].set()
                self.reg_act = None
        if int(d.m_axis_data_dma_read_desc_valid.value):
            self.reads.append([self.tb.now + self.tb.rnd.randint(60, 160),
                               int(d.m_axis_data_dma_read_desc_dma_addr.value),
                               int(d.m_axis_data_dma_read_desc_ram_addr.value),
                               int(d.m_axis_data_dma_read_desc_len.value),
                               int(d.m_axis_data_dma_read_desc_tag.value)])
        self.wr.sample(d)
        self.cwr.sample(d)
        # the port: lane 0 out
        if (int(d.m_axis_if_tx_tvalid.value) & 1) and (int(d.m_axis_if_tx_tready.value) & 1):
            self.tx_credit -= 1
            data = int(d.m_axis_if_tx_tdata.value) & M512
            keep = int(d.m_axis_if_tx_tkeep.value) & ((1 << 64) - 1)
            raw = data.to_bytes(64, "little")
            self.tx_buf += bytes(raw[k] for k in range(64) if keep >> k & 1)
            if int(d.m_axis_if_tx_tlast.value) & 1:
                self.tb.route(self.i, bytes(self.tx_buf))
                self.tx_buf = bytearray()
        # lane 0 in
        if self.rx_cur is not None and (int(d.s_axis_if_rx_tready.value) & 1):
            self.rx_cur[1] += 64
            if self.rx_cur[1] >= len(self.rx_cur[0]):
                self.rx_cur = None
        # host frames on lane 0 never happen here; anything delivered to the host is a bug
        if int(d.m_axis_if_rx_tvalid.value) & 1:
            raise AssertionError("node %d: a frame went to the host's receive path" % self.i)

    def drive(self):
        d = self.d
        # registers
        d.reg_wr_en.value = 0
        d.reg_rd_en.value = 0
        if self.reg_act is None and self.reg_q:
            self.reg_act = self.reg_q.popleft()
        if self.reg_act is not None:
            k = self.reg_act
            if k[0] == "w":
                d.reg_wr_addr.value = k[1]
                d.reg_wr_data.value = k[2]
                d.reg_wr_strb.value = 0xF
                d.reg_wr_en.value = 1
            else:
                d.reg_rd_addr.value = k[1]
                d.reg_rd_en.value = 1
        # data DMA read: one row a cycle into the log buffer, then the status
        d.data_dma_ram_wr_cmd_valid.value = 0
        d.s_axis_data_dma_read_desc_status_valid.value = 0
        if self.rd_status is not None:
            d.s_axis_data_dma_read_desc_status_tag.value = self.rd_status
            d.s_axis_data_dma_read_desc_status_error.value = 0
            d.s_axis_data_dma_read_desc_status_valid.value = 1
            self.rd_status = None
        if self.rd_act is None:
            due = [r for r in self.reads if r[0] <= self.tb.now]
            if due:
                r = min(due, key=lambda x: x[0])
                self.reads.remove(r)
                _, dma_addr, ram_addr, ln, tag = r
                raw = self.mem.read(dma_addr, ln)
                rows = []
                for o in range(0, ln, 128):
                    chunk = raw[o:o + 128]
                    be = (1 << len(chunk)) - 1
                    rows.append(((ram_addr + o) // 128, be, int.from_bytes(chunk.ljust(128, b"\0"), "little")))
                self.rd_act = [rows, tag]
        if self.rd_act is not None:
            row, be, data = self.rd_act[0].pop(0)
            d.data_dma_ram_wr_cmd_addr.value = row | (row << SEG_ADDR_W)
            d.data_dma_ram_wr_cmd_be.value = be
            d.data_dma_ram_wr_cmd_data.value = data
            d.data_dma_ram_wr_cmd_valid.value = ((be & ((1 << 64) - 1)) != 0) | (((be >> 64) != 0) << 1)
            if not self.rd_act[0]:
                self.rd_status = self.rd_act[1]
                self.rd_act = None
        self.wr.drive(d)
        self.cwr.drive(d)
        # lane 0 in
        if self.rx_cur is None and self.rx_q and self.rx_q[0][0] <= self.tb.now:
            self.rx_cur = [self.rx_q.popleft()[1], 0]
        if self.rx_cur is not None:
            f, o = self.rx_cur
            chunk = f[o:o + 64]
            d.s_axis_if_rx_tdata.value = int.from_bytes(chunk.ljust(64, b"\0"), "little")
            d.s_axis_if_rx_tkeep.value = (1 << len(chunk)) - 1
            d.s_axis_if_rx_tlast.value = int(o + 64 >= len(f))
            d.s_axis_if_rx_tvalid.value = 1
        else:
            d.s_axis_if_rx_tvalid.value = 0
        # the port takes lane 0 at the line rate (Cluster.line beats a cycle; None: every cycle)
        if self.tb.line is not None:
            self.tx_credit = min(self.tx_credit + self.tb.line, 2.0)
            d.m_axis_if_tx_tready.value = 3 if self.tx_credit >= 1 else 2
        ns = self.phc()
        d.ptp_sync_ts_rel.value = (ns & ((1 << 48) - 1)) << 16
        d.ptp_sync_ts_tod.value = ((1 + ns // 1000000000) << 48) | ((ns % 1000000000) << 16)

    # ---------------------------------------------------------------- host side
    async def wr_reg(self, addr, val):
        ev = cocotb.triggers.Event()
        self.reg_q.append(["w", addr, val & 0xFFFFFFFF, ev, None])
        await ev.wait()

    async def rd_reg(self, addr):
        ev = cocotb.triggers.Event()
        op = ["r", addr, 0, ev, None]
        self.reg_q.append(op)
        await ev.wait()
        return op[4]

    async def wr64(self, addr, val):
        await self.wr_reg(addr, val & 0xFFFFFFFF)
        await self.wr_reg(addr + 4, val >> 32)

    async def counters(self):
        return {name: await self.rd_reg(R_CNT + 4 * k) for k, name in enumerate(CNT) if not name.startswith("_")}

    async def configure(self, n, vbytes, round_ns, adj_ns, boot_ns, engines=1):
        self.n, self.vbytes, self.vb = n, vbytes, vbytes // 64
        rb = 1 + n * self.vb
        self.rec_beats = rb + (rb & 1)
        await self.wr_reg(R_NODE, self.i | (n << 8))
        await self.wr_reg(R_VALUE, vbytes)
        await self.wr_reg(R_ROUND, round_ns)
        await self.wr_reg(R_ADJ, adj_ns)
        await self.wr_reg(R_BOOT, boot_ns)
        await self.wr_reg(R_STAGE, 2048 // self.rec_beats)
        await self.wr_reg(R_ENGINES, engines)
        await self.wr64(R_PROP_BASE, PROP_BASE)
        await self.wr_reg(R_PROP_DEPTH, PROP_DEPTH)
        await self.wr64(R_REC_BASE, REC_BASE)
        await self.wr_reg(R_REC_DEPTH, REC_DEPTH)
        await self.wr64(R_CPL_BASE, CPL_BASE)
        await self.wr_reg(R_CPL_DEPTH, CPL_DEPTH)
        await self.wr_reg(R_SRC_MAC_HI, mac(self.i) >> 32)
        await self.wr_reg(R_SRC_MAC_LO, mac(self.i) & 0xFFFFFFFF)
        for k in range(n):
            await self.wr_reg(R_PEER + 8 * k, mac(k) & 0xFFFFFFFF)
            await self.wr_reg(R_PEER + 8 * k + 4, mac(k) >> 32)

    async def enable(self):
        await self.wr_reg(R_CONTROL, 1)

    async def post(self, k):
        for _ in range(k):
            e = bytes(64) + value(self.i, self.prod, self.vbytes)
            self.mem.write(PROP_BASE + (self.prod % (1 << PROP_DEPTH)) * 2048, e)
            self.posted_t[self.prod] = self.tb.now
            self.prod += 1
        await self.wr_reg(R_PROP_PROD, self.prod)

    def poll(self):
        """completion descriptors, then the records they cover"""
        new = 0
        while True:
            raw = self.mem.read(CPL_BASE + (self.cpls % (1 << CPL_DEPTH)) * 64, 64)
            magic, count, node, _, seq = struct.unpack_from("<IHBBQ", raw)
            if magic != 0x43524353 or count != 1 or seq != self.rec_seq + 1:
                return new
            m = self.mem.read(REC_BASE + (self.rec_seq % (1 << REC_DEPTH)) * self.rec_beats * 64, self.rec_beats * 64)
            assert m[0:4] == b"SCR1", "node %d record %d: no magic" % (self.i, self.rec_seq)
            rec = dict(kind=m[4], node=m[5], n=m[6], round=m[7], inst=int.from_bytes(m[8:16], "little"),
                       values=m[16], hb=m[17], locked=m[18], suspect=m[19], reason=m[20], group=m[22], t=self.tb.now,
                       decide_ns=int.from_bytes(m[24:28], "little"), prop_ns=int.from_bytes(m[32:36], "little"))
            rec["vals"] = {k: m[64 + k * self.vb * 64: 64 + (k + 1) * self.vb * 64][:self.vbytes]
                           for k in range(self.n) if (rec["values"] >> k) & 1 and not (rec["hb"] >> k) & 1}
            self.recs.append(rec)
            self.rec_seq += 1
            self.cpls += 1
            new += 1

    def decisions(self):
        return [r for r in self.recs if r["kind"] == K_DECIDE]

    def delivered(self):
        """Alg. 4: every decided value but the heartbeats, ascending proposer id"""
        out = []
        for r in self.decisions():
            for k in sorted(r["vals"]):
                out.append((r["inst"], k, r["vals"][k]))
        return out


class Cluster:
    def __init__(self, dut, n=3, seed=1, latency=60):
        self.dut = dut
        self.now = 0
        self.rnd = random.Random(seed)
        self.latency = latency
        # LINE (beats a cycle, 0.78 = 100 Gb/s of 64-B beats at 250 MHz with the IFG) makes both
        # the sender's port and the switch's output port serialise frames at the line rate; the
        # frame then reaches the receiver when its last byte would (store and forward, as the
        # Corundum receive path is). Unset: every port takes a beat a cycle, delivery after `latency`.
        self.line = float(os.environ["LINE"]) if os.environ.get("LINE") else None
        self.port_free = [0] * n
        self.nodes = [Node(self, i, getattr(dut, "node%d" % i)) for i in range(n)]
        self.drop = lambda src, dst, frame: False
        self.frames = []                       # (now, src, dst, type, inst, round)
        self.dropped = 0
        self.base = {}                         # values delivered so far, per node (run())

    def route(self, src, frame):
        assert frame[12:14] == b"\x08\x00" and frame[23] == 17 and frame[36:38] == (6060).to_bytes(2, "big"), \
            "node %d sent a frame that is not scarHW's UDP" % src
        assert frame[42] == 0x53 and frame[44] == src, "node %d: bad header" % src
        ip = frame[14:34]
        s = sum(int.from_bytes(ip[k:k + 2], "big") for k in range(0, 20, 2))
        s = (s & 0xFFFF) + (s >> 16)
        assert (s & 0xFFFF) + (s >> 16) == 0xFFFF, "node %d: IPv4 header checksum" % src
        assert int.from_bytes(frame[16:18], "big") == len(frame) - 14, "IPv4 total length"
        nv = bin(frame[47] & ~frame[48] & 0xFF).count("1") if frame[43] == T_POPUC else 0
        assert len(frame) == 64 * (1 + nv * frame[50]), "node %d: frame length %d" % (src, len(frame))
        dst_mac = int.from_bytes(frame[0:6], "big")
        targets = [k for k in range(len(self.nodes)) if mac(k) == dst_mac]
        assert len(targets) == 1, "frame to MAC %x" % dst_mac
        t = targets[0]
        assert frame[45] == t, "dst id"
        self.frames.append((self.now, src, t, frame[43], int.from_bytes(frame[52:60], "little"), frame[46], frame[51]))
        if self.drop(src, t, frame):
            self.dropped += 1
            return
        if self.line is None:
            self.nodes[t].rx_q.append((self.now + self.latency, frame))
            return
        start = max(self.now + self.latency, self.port_free[t])
        self.port_free[t] = start + int(len(frame) / 64 / self.line + 0.999)
        q = self.nodes[t].rx_q
        q.append((self.port_free[t], frame))
        if len(q) > 1 and q[-2][0] > q[-1][0]:
            q[-1] = (q[-2][0], frame)

    async def clock(self):
        d = self.dut
        while True:
            await Timer(2, "ns")
            for nd in self.nodes:
                nd.sample()
            d.clk.value = 1
            await Timer(2, "ns")
            self.now += 1
            for nd in self.nodes:
                nd.drive()
            d.clk.value = 0
            if self.now % 5000 == 0:
                d._log.info("cycle %d: decisions %s; frames %d dropped %d", self.now,
                            [len(x.decisions()) for x in self.nodes], len(self.frames), self.dropped)

    async def cycles(self, k):
        for _ in range(k):
            await RisingEdge(self.dut.clk)

    async def until(self, pred, limit, what):
        for _ in range(limit):
            if pred():
                return
            await RisingEdge(self.dut.clk)
        st = [hex(await nd.rd_reg(R_STATUS)) for nd in self.nodes]
        cn = [await nd.counters() for nd in self.nodes]
        for f in self.frames[:120]:
            self.dut._log.info("frame t=%d %d->%d type %d inst %d round %d group %d", *f)
        raise AssertionError("timeout waiting for %s; status %s; counters %s" % (what, st, cn))

    async def start(self, vbytes=64, round_ns=1200, adj_ns=240, boot_ns=240, enable=None, engines=1):
        d = self.dut
        d.rst.value = 1
        cocotb.start_soon(self.clock())
        await self.cycles(8)
        d.rst.value = 0
        await self.cycles(4)
        n = len(self.nodes)
        for nd in self.nodes:
            await nd.configure(n, vbytes, round_ns, adj_ns, boot_ns, engines)
        for k in (enable if enable is not None else range(n)):
            await self.nodes[k].enable()
        cocotb.start_soon(self.app())

    async def app(self):
        """Every node's application: read the records, ring the consumer doorbells."""
        while True:
            await self.cycles(40)
            for nd in self.nodes:
                if nd.poll():
                    await nd.wr_reg(R_REC_CONS, nd.rec_seq)
                    await nd.wr_reg(R_CPL_CONS, nd.cpls)

    def check_agreement(self, nodes=None, upto=None):
        """Uniform agreement, instance by instance: every node that decided an instance decided the same set."""
        nodes = nodes if nodes is not None else self.nodes
        by = {}
        for nd in nodes:
            for r in nd.decisions():
                if upto is not None and r["inst"] > upto:
                    continue
                key = (r["values"], r["hb"], tuple(sorted(r["vals"].items())))
                gi = (r["group"], r["inst"]) if r["group"] else r["inst"]    # vanilla keeps the instance alone
                if gi in by:
                    assert by[gi][1] == key, "instance %s: node %d decided %s, node %d %s" % (
                        gi, nd.i, key[:2], by[gi][0], by[gi][1][:2])
                else:
                    by[gi] = (nd.i, key)
        return by

    def check_requests(self, nd, count, deliverer):
        """node nd's requests 0..count-1, each delivered once, in order, with its bytes"""
        mine = [(inst, v) for inst, k, v in deliverer.delivered() if k == nd.i]
        assert len(mine) == count, "node %d: %d of its %d requests delivered at node %d" % (nd.i, len(mine), count, deliverer.i)
        if not getattr(self, "groups", 1) > 1:
            for j, (inst, v) in enumerate(mine):
                assert v == value(nd.i, j, nd.vbytes), "node %d request %d: bytes differ" % (nd.i, j)
        else:   # pipelined: request j went to group j mod G; every one exactly once, with its bytes
            got = sorted(struct.unpack_from("<I", bytes(v), 4)[0] for _, v in mine)
            assert got == list(range(count)), "node %d: requests delivered %s" % (nd.i, got[:20])
            for _, v in mine:
                j = struct.unpack_from("<I", bytes(v), 4)[0]
                assert v == value(nd.i, j, nd.vbytes), "node %d request %d: bytes differ" % (nd.i, j)


async def run(c, posts, count_at=None, limit=200000, count_from=None):
    """posts: node -> number of requests, posted in small bursts at random times.
    Waits until every node of count_at has delivered them (only those of the
    proposers in count_from, when given: a muted proposer's later requests never are)."""
    left = dict(posts)
    while any(left.values()):
        for i, k in list(left.items()):
            if k:
                m = min(k, c.rnd.randint(1, 4))
                await c.nodes[i].post(m)
                left[i] -= m
        await c.cycles(c.rnd.randint(0, 400))
    watch = count_at if count_at is not None else c.nodes
    if count_from is not None:
        want = {k: c.nodes[k].prod for k in count_from}
        await c.until(lambda: all(sum(1 for _, k, _ in nd.delivered() if k == p) >= want[p]
                                  for nd in watch for p in want), limit, "requests of %s delivered" % list(want))
        return
    total = sum(posts.values())
    base = {nd.i: c.base.get(nd.i, 0) for nd in watch}
    await c.until(lambda: all(len(nd.delivered()) >= base[nd.i] + total for nd in watch), limit,
                  "%d values delivered" % total)
    for nd in watch:
        c.base[nd.i] = base[nd.i] + total


@cocotb.test()
async def t0_smoke(dut):
    """Node 0 proposes five 64-byte values; every instance decides in two rounds everywhere."""
    c = Cluster(dut)
    await c.start()
    await run(c, {0: 5})
    c.check_agreement()
    for nd in c.nodes:
        c.check_requests(c.nodes[0], 5, nd)
        assert all(r["round"] == 2 for r in nd.decisions()), [r["round"] for r in nd.decisions()]
    cn = [await nd.counters() for nd in c.nodes]
    dut._log.info("counters %s", cn)
    if hasattr(c, "round_cycles"):
        log_phases(c)
    assert cn[0]["starts"] >= 1


@cocotb.test()
async def t1_everyone_proposes(dut):
    """Every node proposes 30 values: load distribution, one value per proposer per instance."""
    c = Cluster(dut, seed=2)
    await c.start()
    await run(c, {0: 30, 1: 30, 2: 30})
    c.check_agreement()
    for nd in c.nodes:
        for p in c.nodes:
            c.check_requests(p, 30, nd)
    seqs = [nd.delivered() for nd in c.nodes]
    m = min(len(s) for s in seqs)
    assert all(s[:m] == seqs[0][:m] for s in seqs), "delivery order differs"
    cn = [await nd.counters() for nd in c.nodes]
    dut._log.info("counters %s", cn)
    if hasattr(c, "round_cycles"):
        log_phases(c)
    assert all(x["late_decided"] == 0 and x["rec_errors"] == 0 for x in cn), cn
    # most instances carry more than one value: the proposers ran in parallel
    multi = sum(1 for r in c.nodes[0].decisions() if len(r["vals"]) > 1)
    assert multi > 0


@cocotb.test()
async def t2_large_values(dut):
    """1024-byte values (16 beats): every frame of round 2 carries all of V."""
    c = Cluster(dut, seed=3)
    await c.start(vbytes=1024, round_ns=2000)
    await run(c, {0: 8, 1: 8, 2: 8})
    c.check_agreement()
    for nd in c.nodes:
        for p in c.nodes:
            c.check_requests(p, 8, nd)


@cocotb.test()
async def t3_start_request(dut):
    """Only node 2 has requests: it asks process 0 to start (Alg. 3); process 0 starts everyone."""
    c = Cluster(dut, seed=4)
    await c.start()
    await run(c, {2: 6})
    c.check_agreement()
    for nd in c.nodes:
        c.check_requests(c.nodes[2], 6, nd)
    cn = [await nd.counters() for nd in c.nodes]
    assert cn[0]["starts"] >= 1, cn


@cocotb.test()
async def t4_clock_offsets_and_drift(dut):
    """PHCs 300 ns apart and 0.3 % fast / slow: rounds stay aligned through catch-ups (6.2)."""
    c = Cluster(dut, seed=5)
    c.nodes[1].offset, c.nodes[1].drift = 150, 0.003
    c.nodes[2].offset, c.nodes[2].drift = -150, -0.003
    await c.start()
    await run(c, {0: 60, 1: 60, 2: 60}, limit=400000)
    c.check_agreement()
    for nd in c.nodes:
        for p in c.nodes:
            c.check_requests(p, 60, nd)
    cn = [await nd.counters() for nd in c.nodes]
    dut._log.info("counters %s", cn)
    if hasattr(c, "round_cycles"):
        log_phases(c)
    assert sum(x["catchups"] for x in cn) > 0, cn
    st = [await nd.rd_reg(R_STATUS) for nd in c.nodes]
    assert all(not x & 4 for x in st), [hex(x) for x in st]


@cocotb.test()
async def t5_crash(dut):
    """Node 2 goes silent after some instances: nodes 0 and 1 carry on without it
    (its value missing from V); node 2, excluded, suspects both and crashes."""
    c = Cluster(dut, seed=6)
    cut = {"on": False}
    c.drop = lambda s, d, f: cut["on"] and s == 2
    await c.start()
    await run(c, {0: 10, 1: 10, 2: 10})
    n_before = len(c.nodes[0].decisions())
    cut["on"] = True
    await run(c, {0: 10, 1: 10}, count_at=c.nodes[:2])
    await c.until(lambda: any(r["kind"] == K_HALT for r in c.nodes[2].recs), 20000, "node 2 halts")
    h = [r for r in c.nodes[2].recs if r["kind"] == K_HALT][0]
    assert h["reason"] == 1, h
    c.check_agreement()
    for nd in c.nodes[:2]:
        for p in c.nodes[:2]:
            c.check_requests(p, 20, nd)
    st = [await nd.rd_reg(R_STATUS) for nd in c.nodes]
    assert not st[0] & 4 and not st[1] & 4 and st[2] & 4, [hex(x) for x in st]
    dut._log.info("decisions before the cut %d, after %d", n_before, len(c.nodes[0].decisions()))


@cocotb.test()
async def t6_lost_messages(dut):
    """Single lost messages in round 1 and round 2: the receiver suspects the sender for that
    instance only; every instance still decides the same set everywhere."""
    lost = {("r1", 2, 0, 3), ("r2", 1, 2, 5), ("r1", 0, 1, 8), ("r2", 2, 1, 11)}
    seen = set()

    def drop(s, d, f):
        if f[43] != T_POPUC:
            return False
        key = ("r%d" % f[46], s, d, int.from_bytes(f[52:60], "little"))
        if key in lost and key not in seen:
            seen.add(key)
            return True
        return False

    c = Cluster(dut, seed=7)
    c.drop = drop
    await c.start()
    await run(c, {0: 20, 1: 20, 2: 20})
    assert seen == lost, seen
    c.check_agreement()
    for nd in c.nodes:
        for p in c.nodes:
            c.check_requests(p, 20, nd)
    st = [await nd.rd_reg(R_STATUS) for nd in c.nodes]
    assert all(not x & 4 for x in st), [hex(x) for x in st]


@cocotb.test()
async def t7_pipelined(dut):
    """scarHW pipelined (Fig. 2b): G replication groups (T7_ENGINES, default 4). Every node proposes
    10 G values; request i of a node goes to group i mod G; every value is delivered once, every
    group's instances agree, and the aggregator gives every node the same delivery sequence
    (decisions by group id)."""
    G = int(os.environ.get("T7_ENGINES", "4"))
    c = Cluster(dut, seed=8)
    c.groups = G
    await c.start(engines=G)
    n = 10 * G
    await run(c, {0: n, 1: n, 2: n}, limit=75000 * G)
    c.check_agreement()
    for nd in c.nodes:
        for p in c.nodes:
            c.check_requests(p, n, nd)
    seqs = [nd.delivered() for nd in c.nodes]
    m = min(len(x) for x in seqs)
    assert all(x[:m] == seqs[0][:m] for x in seqs), "delivery order differs"
    groups = sorted({r["group"] for r in c.nodes[0].decisions()})
    assert groups == list(range(G)), groups
    # the aggregator's order: group 0, 1, ..., G-1, 0, ... at every node
    g = [r["group"] for r in c.nodes[0].decisions()]
    assert all(g[k] == k % G for k in range(len(g))), g[:12]
    cn = [await nd.counters() for nd in c.nodes]
    dut._log.info("counters %s", cn)
    if hasattr(c, "round_cycles"):
        log_phases(c)


@cocotb.test()
async def t8_pipelined_offsets(dut):
    """scarHW pipelined with t4's clocks (300 ns apart, 0.3 % fast / slow): a unit holds a peer's
    next-round message until its own round changes, and that must not hold up the other units'
    frames (each unit has its own receive FIFO)."""
    G = int(os.environ.get("T7_ENGINES", "4"))
    c = Cluster(dut, seed=9)
    c.groups = G
    c.nodes[1].offset, c.nodes[1].drift = 150, 0.003
    c.nodes[2].offset, c.nodes[2].drift = -150, -0.003
    await c.start(engines=G)
    n = 60 * G
    await run(c, {0: n, 1: n, 2: n}, limit=400000 * G)
    c.check_agreement()
    for nd in c.nodes:
        for p in c.nodes:
            c.check_requests(p, n, nd)
    cn = [await nd.counters() for nd in c.nodes]
    dut._log.info("counters %s", cn)
    if hasattr(c, "round_cycles"):
        log_phases(c)
    assert sum(x["catchups"] for x in cn) > 0, cn
    st = [await nd.rd_reg(R_STATUS) for nd in c.nodes]
    assert all(not x & 4 for x in st), [hex(x) for x in st]


def log_phases(c):
    """Every group's round-1 sends from node 0 modulo the round (cycles): are the groups' rounds
    apart or together? The first ten and the last ten instances."""
    R = c.round_cycles
    for g in range(c.groups):
        t = [f[0] for f in c.frames if f[6] == g and f[1] == 0 and f[3] == T_POPUC and f[5] == 1]
        c.dut._log.info("group %d round-1 sends of node 0 mod %d: first %s last %s", g, R,
                        [x % R for x in t[:10]], [x % R for x in t[-10:]])


async def halt_watch(c):
    """Fail at the first halt record, or when a node stops delivering while another goes on
    (the aggregator waits at a group that never decides), with what led to it: the group, and
    its frames around the instance, sent and when."""
    last = [0] * len(c.nodes)
    still = [0] * len(c.nodes)
    while True:
        await c.cycles(500)
        for nd in c.nodes:
            h = [r for r in nd.recs if r["kind"] == K_HALT]
            d = len(nd.decisions())
            still[nd.i] = still[nd.i] + 1 if d == last[nd.i] else 0
            last[nd.i] = d
            stuck = still[nd.i] >= 40 and max(len(x.decisions()) for x in c.nodes) > d + 8
            if not h and not stuck:
                continue
            if h:
                h = h[0]
                g, inst = h["group"], h["inst"]
                c.dut._log.info("node %d HALT group %d inst %d round %d suspect %#x reason %d at cycle %d",
                                nd.i, g, inst, h["round"], h["suspect"], h["reason"], c.now)
            else:
                g = d % c.groups
                inst = d // c.groups + 1
                c.dut._log.info("node %d STUCK at %d decisions: waits for group %d inst %d (cycle %d)", nd.i, d, g, inst, c.now)
            for f in c.frames:
                if f[6] == g and f[4] <= inst + 1:
                    c.dut._log.info("  frame t=%d %d->%d type %d inst %d round %d group %d", *f)
            log_phases(c)
            raise AssertionError("node %d halted or stuck" % nd.i)


@cocotb.test()
async def t9_pipelined_load(dut):
    """scarHW pipelined under a backlog of 1-KiB values with the board's timing: LINE (line rate),
    LAT (one hop, cycles), T9_G units, T9_ROUND / T9_ADJ / T9_BOOT ns, T9_N values a node. No node
    may halt; every value is delivered and agreed. Used to find the shortest round for G units."""
    G = int(os.environ.get("T9_G", "4"))
    n = int(os.environ.get("T9_N", "40"))
    c = Cluster(dut, seed=11, latency=int(os.environ.get("LAT", "400")))
    c.groups = G
    c.round_cycles = int(os.environ.get("T9_ROUND", "4000")) // 4
    await c.start(vbytes=int(os.environ.get("T9_VBYTES", "1024")), round_ns=int(os.environ.get("T9_ROUND", "4000")),
                  adj_ns=int(os.environ.get("T9_ADJ", "2000")), boot_ns=int(os.environ.get("T9_BOOT", "2000")),
                  engines=G)
    cocotb.start_soon(halt_watch(c))
    gap = float(os.environ.get("T9_GAP", "0"))
    if gap:
        # an open-loop load: every node posts one request at a time, exponential gaps of
        # T9_GAP cycles on average (the board's Poisson load), then waits for all of them
        async def feed(nd):
            for _ in range(n):
                await nd.post(1)
                await c.cycles(max(1, int(c.rnd.expovariate(1.0 / gap))))
        for nd in c.nodes:
            cocotb.start_soon(feed(nd))
        await c.until(lambda: all(len(nd.delivered()) >= 3 * n for nd in c.nodes),
                      int(os.environ.get("T9_LIMIT", str(400000 * G))), "%d values delivered" % (3 * n))
    else:
        await run(c, {0: n, 1: n, 2: n}, limit=int(os.environ.get("T9_LIMIT", str(400000 * G))))
    c.check_agreement()
    st = [await nd.rd_reg(R_STATUS) for nd in c.nodes]
    assert all(not x & 4 for x in st), [hex(x) for x in st]
    cn = [await nd.counters() for nd in c.nodes]
    dut._log.info("counters %s", cn)
    if hasattr(c, "round_cycles"):
        log_phases(c)


async def rejoin(c, nd, start_cut_off=None):
    """The host's recovery of a halted node (scar-bench's watchdog): disable, flush the proposal ring
    (its own undecided requests are lost), both record rings back to the start, then enable with
    CONTROL.join. Returns the index of the node's first record after it."""
    await nd.wr_reg(R_CONTROL, 0)
    await nd.wr_reg(R_CONTROL, 0x100)                  # PROP_FLUSH, while disabled
    await c.cycles(200)
    first = len(nd.recs)
    nd.mem.write(REC_BASE, bytes(REC_SLOT_MAX << REC_DEPTH))
    nd.mem.write(CPL_BASE, bytes(64 << CPL_DEPTH))
    nd.rec_seq, nd.cpls = 0, 0
    await nd.wr_reg(R_REC_CONS, 0)
    await nd.wr_reg(R_CPL_CONS, 0)
    if start_cut_off:
        start_cut_off()
    await nd.wr_reg(R_CONTROL, 0x3)                    # enable | join
    return first


def check_rejoined(c, nd, first, posted_after):
    """nd's records from `first` on: no halt, instances contiguous from one later than any it decided
    before, each agreeing with the others' (check_agreement), and its requests posted after the rejoin
    delivered once, in order, at every node."""
    after = nd.recs[first:]
    assert after and all(r["kind"] == K_DECIDE for r in after), [r["kind"] for r in after][:8]
    insts = [r["inst"] for r in after]
    before = [r["inst"] for r in nd.recs[:first] if r["kind"] == K_DECIDE]
    assert insts == list(range(insts[0], insts[0] + len(insts))), insts[:12]
    assert not before or insts[0] > before[-1], (before[-1], insts[0])
    c.check_agreement()
    for d in c.nodes:
        got = [v for inst, k, v in d.delivered() if k == nd.i and inst >= insts[0]]
        want = [value(nd.i, j, nd.vbytes) for j in range(nd.prod - posted_after, nd.prod)]
        assert got == want, "node %d: %d of node %d's %d requests after the rejoin" % (d.i, len(got), nd.i, len(want))
    return insts[0]


@cocotb.test()
async def t10_rejoin(dut):
    """t5's crash, then node 2 rejoins (CONTROL.join, ours: scar_engine S_JOIN): it starts the instance
    the others start next, together with them (no catch-up needed), decides every instance from there
    in agreement, and its new requests are delivered everywhere. Twice: the second time the first
    estimate comes from a round-2 header."""
    c = Cluster(dut, seed=12)
    # node 2's frames are lost while "on"; while "rx" (its NIC is disabled for the recovery) the frames
    # to it are too: a disabled scarHW passes UDP 6060 to the host, which the harness does not take
    cut = {"on": False, "rx": False}
    c.drop = lambda s, d, f: (cut["on"] and s == 2) or (cut["rx"] and d == 2)
    await c.start()
    await run(c, {0: 10, 1: 10, 2: 10})
    for rep in range(2):
        cut["on"] = True
        await run(c, {0: 6, 1: 6}, count_at=c.nodes[:2])
        await c.until(lambda: c.nodes[2].recs and c.nodes[2].recs[-1]["kind"] == K_HALT, 20000, "node 2 halts")
        nd = c.nodes[2]
        cut["rx"] = True
        await c.cycles(c.latency + 100)                 # frames already on the way still land while enabled
        first = await rejoin(c, nd, start_cut_off=lambda: cut.update(on=False, rx=False))
        await c.cycles(c.rnd.randint(0, 600))           # the first header it sees: any round
        await run(c, {0: 8, 1: 8, 2: 8}, count_from=[0, 1, 2], count_at=[c.nodes[0], c.nodes[1]])
        await c.until(lambda: sum(1 for i, k, v in nd.delivered() if k == 2) >= 10 + 8 * (rep + 1) - 0, 60000,
                      "node 2's new requests delivered at node 2")
        j = check_rejoined(c, nd, first, 8)
        cn = [await x.counters() for x in c.nodes]
        dut._log.info("rejoin %d: node 2 back at instance %d, catchups %s", rep, j, [x["catchups"] for x in cn])
    st = [await x.rd_reg(R_STATUS) for x in c.nodes]
    assert all(not x & 4 for x in st), [hex(x) for x in st]
