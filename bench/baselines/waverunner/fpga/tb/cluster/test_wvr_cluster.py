"""test_wvr_cluster.py - three Waverunner replicas (wvr_dataplane, unmodified RTL)
with host memory, Corundum's three DMA engines and the switch modelled here.

The clock is driven by hand, one loop for all nodes: with the clock low every
handshake of the coming edge is sampled (valid and ready as they stand), the
edge is taken, then every model drives its inputs for the next cycle. So a
model never reacts to a value inside the cycle it was produced in, as the
real engines do not.

Models, per node:
  data DMA read    a proposal read lands in the log buffer's RAM one row (128
                   bytes, both segments) a cycle after a random 60-160 cycle
                   latency; status with its tag after the last row
  data DMA write   a page: rows read back through the stage's RAM read port,
                   then written to host memory, status after a latency
  ctrl DMA write   a record: the same through the record writer's read port
  the port         frames out of lane 0 to the switch; frames in from it
  the host         proposal ring, page ring, record ring; the application
                   consumes records and pages and rings the consumer doorbells
The switch delivers a frame after a fixed latency to the node owning its
destination MAC, or to every other node for ff:ff:ff:ff:ff:ff, unless the
test's drop rule says otherwise.
"""
import collections
import random
import struct

import cocotb
from cocotb.triggers import Timer, RisingEdge

T_APPEND, T_OK, T_REJECT, T_RETX, T_COMMIT, T_HALT, T_REQUEST = 1, 2, 3, 4, 5, 6, 7

# ---- registers (wvr_csr.v)
R_CONTROL, R_STATUS, R_NODE, R_OP, R_TERM, R_LAST_TERM, R_LAST, R_COMMIT = 0x010, 0x014, 0x018, 0x01C, 0x020, 0x024, 0x028, 0x030
R_PROP_BASE, R_PROP_DEPTH, R_PROP_PROD, R_PROP_CONS = 0x040, 0x048, 0x04C, 0x050
R_LOG_BASE, R_LOG_DEPTH, R_LOG_CONS, R_LOG_PROD = 0x058, 0x060, 0x064, 0x068
R_CPL_BASE, R_CPL_DEPTH, R_CPL_CONS, R_CPL_PROD = 0x06C, 0x074, 0x078, 0x07C
R_SRC_MAC_HI, R_SRC_MAC_LO, R_STAGE_SLOTS, R_RETX_SLOTS, R_BATCH, R_BATCH_TO = 0x080, 0x084, 0x088, 0x08C, 0x090, 0x094
R_PEER, R_CNT, R_MATCH = 0x0A0, 0x100, 0x180
CNT = ["requests", "commits", "rejects_in", "retx_in", "msg_drops", "retx_started", "frames_sent", "tx_appends",
       "tx_replies", "reply_drops", "rx_appended", "rx_ignored", "retx_sent", "reject_sent", "rx_no_room", "rx_bad",
       "replies_in", "log_transfers", "log_errors", "prop_reads", "prop_read_errors", "log_staged", "nreq_in",
       "nreq_drop"]

PROP_BASE, PROP_DEPTH = 0x0100000, 8        # 256 x 2 KiB
LOG_BASE, LOG_DEPTH = 0x0200000, 10         # 1024 messages of at most 34 beats
LOG_SLOT_MAX = 34 * 64
CPL_BASE, CPL_DEPTH = 0x0A00000, 12         # 4096 x 64 B
SEG_ADDR_W = 12                              # RAM_ADDR_WIDTH 19 - log2(2 x 64)
M512 = (1 << 512) - 1


def mac(i):
    return 0x020000000010 + i


def payload(i, n):
    return bytes(((i * 7 + k) & 0xFF) for k in range(n))


def tagged_op(t, n):
    """an operation that names its request: t in the first four bytes"""
    return (t.to_bytes(4, "little") + payload(t, n))[:n]


class Memory:
    def __init__(self):
        self.regions = [[PROP_BASE, bytearray(2048 << PROP_DEPTH)], [LOG_BASE, bytearray(LOG_SLOT_MAX << LOG_DEPTH)],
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
        self.rx_q = collections.deque()        # (due, frame)
        self.rx_cur = None                     # [frame, offset]
        self.reg_q = collections.deque()       # [kind, addr, data, event, result]
        self.reg_act = None
        self.msgs = []                         # every log message read, in order
        self.cpls = 0                          # completion descriptors read
        self.msg_seq = 0                       # messages read
        self.commit = 0                        # leader: the last COMMIT message
        self.prod = 0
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
        d.ptp_sync_ts_tod.value = (1 << 48) | ((self.tb.now * 4) % 1000000000) << 16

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
        return {name: await self.rd_reg(R_CNT + 4 * k) for k, name in enumerate(CNT)}

    async def configure(self, n, leader, op, batch=1, batch_timeout=0, retx_slots=None):
        frame_beats = 2 + (op + 63) // 64
        self.msg_beats = frame_beats + (frame_beats & 1)
        self.op = op
        self.leader = (leader == self.i)
        await self.wr_reg(R_NODE, self.i | (n << 8) | (leader << 16) | ((n // 2 + 1) << 24))
        await self.wr_reg(R_OP, op)
        await self.wr_reg(R_TERM, 1)
        await self.wr_reg(R_LAST_TERM, 0)
        await self.wr64(R_LAST, 0)
        await self.wr64(R_COMMIT, 0)
        await self.wr64(R_PROP_BASE, PROP_BASE)
        await self.wr_reg(R_PROP_DEPTH, PROP_DEPTH)
        await self.wr64(R_LOG_BASE, LOG_BASE)
        await self.wr_reg(R_LOG_DEPTH, LOG_DEPTH)
        await self.wr64(R_CPL_BASE, CPL_BASE)
        await self.wr_reg(R_CPL_DEPTH, CPL_DEPTH)
        await self.wr_reg(R_SRC_MAC_HI, mac(self.i) >> 32)
        await self.wr_reg(R_SRC_MAC_LO, mac(self.i) & 0xFFFFFFFF)
        await self.wr_reg(R_STAGE_SLOTS, 2048 // self.msg_beats)
        await self.wr_reg(R_RETX_SLOTS, retx_slots or (await self.rd_reg(0x098)) // frame_beats)
        await self.wr_reg(R_BATCH, batch)
        await self.wr_reg(R_BATCH_TO, batch_timeout)
        for k in range(n):
            await self.wr_reg(R_PEER + 8 * k, mac(k) & 0xFFFFFFFF)
            await self.wr_reg(R_PEER + 8 * k + 4, mac(k) >> 32)

    async def enable(self):
        await self.wr_reg(R_CONTROL, 1 | (int(self.leader) << 1))

    async def post(self, k, tagged=False):
        """k requests; tagged: operation tagged_op(1000 x (node + 1) + n) for this node's n-th, so a
        request made at any node is told apart (forwarding tests), else payload(n) (the leader alone)"""
        for _ in range(k):
            e = bytes(64) + (tagged_op(1000 * (self.i + 1) + self.prod + 1, self.op) if tagged
                             else payload(self.prod + 1, self.op))
            self.mem.write(PROP_BASE + (self.prod % (1 << PROP_DEPTH)) * 2048, e)
            self.prod += 1
        await self.wr_reg(R_PROP_PROD, self.prod)

    def poll(self):
        """completion descriptors, then the messages they cover"""
        new = []
        while True:
            raw = self.mem.read(CPL_BASE + (self.cpls % (1 << CPL_DEPTH)) * 64, 64)
            magic, count, node, _, seq = struct.unpack_from("<IHBBQ", raw)
            if magic != 0x33525657 or seq != self.msg_seq + count or count == 0:
                return new
            for _ in range(count):
                m = self.mem.read(LOG_BASE + (self.msg_seq % (1 << LOG_DEPTH)) * self.msg_beats * 64,
                                  self.msg_beats * 64)
                assert m[42] == 0x57, "node %d message %d: no magic" % (self.i, self.msg_seq)
                msg = dict(type=m[43], src=m[44], dst=m[45], term=int.from_bytes(m[48:52], "little"),
                           index=int.from_bytes(m[52:58], "little"), pterm=int.from_bytes(m[58:62], "little"),
                           commit=int.from_bytes(m[62:68], "little"), fault=m[68], op=bytes(m[128:128 + self.op]),
                           t=self.tb.now)
                self.msgs.append(msg)
                new.append(msg)
                if msg["type"] == T_COMMIT:
                    assert msg["commit"] > self.commit, "commits go up"
                    self.commit = msg["commit"]
                self.msg_seq += 1
            self.cpls += 1

    def entries(self):
        """the ENTRY messages: log index -> operation"""
        return {m["index"] + 1: m["op"] for m in self.msgs if m["type"] == T_APPEND}


class Cluster:
    def __init__(self, dut, n=3, seed=1, latency=60):
        self.dut = dut
        self.now = 0
        self.rnd = random.Random(seed)
        self.latency = latency
        self.nodes = [Node(self, i, getattr(dut, "node%d" % i)) for i in range(n)]
        self.drop = lambda src, dst, frame: False
        self.frames = []                       # (now, src, dst, type, index)
        self.dropped = 0

    def route(self, src, frame):
        assert frame[12:14] == b"\x08\x00" and frame[23] == 17 and frame[36:38] == (5555).to_bytes(2, "big"), \
            "node %d sent a frame that is not Waverunner's UDP" % src
        assert frame[42] == 0x57 and frame[44] == src, "node %d: bad header" % src
        ip = frame[14:34]
        s = sum(int.from_bytes(ip[k:k + 2], "big") for k in range(0, 20, 2))
        s = (s & 0xFFFF) + (s >> 16)
        assert (s & 0xFFFF) + (s >> 16) == 0xFFFF, "node %d: IPv4 header checksum" % src
        assert int.from_bytes(frame[16:18], "big") == len(frame) - 14, "IPv4 total length"
        dst_mac = int.from_bytes(frame[0:6], "big")
        targets = [k for k in range(len(self.nodes)) if mac(k) == dst_mac]
        assert len(targets) == 1, "frame to MAC %x" % dst_mac
        t = targets[0]
        self.frames.append((self.now, src, t, frame[43], int.from_bytes(frame[52:58], "little")))
        if self.drop(src, t, frame):
            self.dropped += 1
            return
        self.nodes[t].rx_q.append((self.now + self.latency, frame))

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
                ld = self.nodes[0]
                d._log.info("cycle %d: leader commit %d, messages %d %d %d; frames %d dropped %d", self.now,
                            ld.commit, *[len(x.msgs) for x in self.nodes], len(self.frames), self.dropped)

    async def cycles(self, k):
        for _ in range(k):
            await RisingEdge(self.dut.clk)

    async def until(self, pred, limit, what):
        for _ in range(limit):
            if pred():
                return
            await RisingEdge(self.dut.clk)
        st = [hex(await nd.rd_reg(R_STATUS)) for nd in self.nodes]
        raise AssertionError("timeout waiting for %s; status %s; leader %s" % (what, st, await self.nodes[0].counters()))

    async def start(self, op, leader=0, **kw):
        d = self.dut
        d.rst.value = 1
        cocotb.start_soon(self.clock())
        await self.cycles(8)
        d.rst.value = 0
        await self.cycles(4)
        n = len(self.nodes)
        for nd in self.nodes:
            await nd.configure(n, leader, op, **kw)
        for nd in self.nodes:                    # followers first, then the leader (paper, 5.3)
            if not nd.leader:
                await nd.enable()
        await self.nodes[leader].enable()
        cocotb.start_soon(self.app())

    async def app(self):
        """Every node's application: read the log, ring the consumer doorbells."""
        while True:
            await self.cycles(40)
            for nd in self.nodes:
                if nd.poll():
                    await nd.wr_reg(R_LOG_CONS, nd.msg_seq)
                    await nd.wr_reg(R_CPL_CONS, nd.cpls)

    def check_entries(self, nd, upto):
        e = nd.entries()
        for i in range(1, upto + 1):
            assert i in e, "node %d has no entry %d" % (nd.i, i)
            assert e[i] == payload(i, nd.op), "node %d entry %d: operation differs" % (nd.i, i)


async def replicate(dut, op, count, batch_posts, drop=None, **kw):
    c = Cluster(dut)
    if drop:
        c.drop = drop
    await c.start(op, **kw)
    ld = c.nodes[0]
    posted = 0
    while posted < count:
        k = min(batch_posts, count - posted)
        await ld.post(k)
        posted += k
        await c.cycles(c.rnd.randint(0, 200))
    await c.until(lambda: ld.commit == count, 60000, "leader commit %d" % count)
    return c


async def everywhere(dut, op, per_node, batch_posts, gap):
    """Every node posts per_node tagged requests; the followers' go to the leader as REQUEST frames."""
    c = Cluster(dut)
    await c.start(op)
    ld, n = c.nodes[0], len(c.nodes)
    posted = [0] * n
    while min(posted) < per_node:
        for nd in c.nodes:
            k = min(batch_posts, per_node - posted[nd.i])
            if k:                                       # never more than the ring holds
                k = min(k, (1 << PROP_DEPTH) - (nd.prod - await nd.rd_reg(R_PROP_CONS)))
            if k > 0:
                await nd.post(k, tagged=True)
                posted[nd.i] += k
        await c.cycles(c.rnd.randint(0, gap))
    return c


def check_same_log(c, upto):
    """Every node holds the same operation at every index 1..upto, each request exactly once."""
    logs = [nd.entries() for nd in c.nodes]
    ops = []
    for i in range(1, upto + 1):
        vals = [lg.get(i) for lg in logs]
        assert vals[0] is not None and all(v == vals[0] for v in vals), "index %d differs: %s" % (i, [v[:2] if v else v for v in vals])
        ops.append(vals[0])
    assert len(set(ops)) == len(ops), "a request appended twice"
    return ops


@cocotb.test()
async def t7_requests_at_every_node(dut):
    """Every replica proposes (rev 4): the followers forward to the leader in REQUEST frames, the
    leader appends both sources in turn, every node's log is the same, every request in it once,
    and each follower learns of its own requests' commit from a later APPEND's commitIndex."""
    per, op = 40, 256
    c = await everywhere(dut, op, per, batch_posts=3, gap=150)
    ld, n = c.nodes[0], len(c.nodes)
    total = per * n
    await c.until(lambda: ld.commit == total, 80000, "leader commit %d" % total)
    await ld.post(1, tagged=True)                       # an APPEND carrying commitIndex = total
    for nd in c.nodes:
        await c.until(lambda: len(nd.entries()) >= total + 1, 20000, "node %d entries" % nd.i)
    ops = check_same_log(c, total)
    want = {tagged_op(1000 * (k + 1) + j + 1, op) for k in range(n) for j in range(per)}
    assert set(ops) == want, "the log is not the requests made"
    for nd in c.nodes[1:]:
        mine = [i for i, o in nd.entries().items() if o in {tagged_op(1000 * (nd.i + 1) + j + 1, op) for j in range(per)}]
        assert len(mine) == per
        seen = max(m["commit"] for m in nd.msgs if m["type"] == T_APPEND)
        assert seen >= max(mine), (nd.i, seen, max(mine))
    cl = await ld.counters()
    assert cl["nreq_in"] == per * (n - 1) and cl["nreq_drop"] == 0 and cl["requests"] == total + 1, cl
    for nd in c.nodes[1:]:
        f = await nd.counters()
        assert f["requests"] == per and f["rx_appended"] == total + 1, f      # forwarded / appended
    dut._log.info("leader %s", cl)


@cocotb.test()
async def t8_leader_buffer_full(dut):
    """Both followers flood the leader with 64-byte requests faster than it appends: the network
    request buffer (128 slots) fills, REQUESTs beyond it are dropped and counted, everything taken
    is appended once and the logs agree."""
    per, op = 300, 64
    c = await everywhere(dut, op, per, batch_posts=100, gap=0)
    ld, n = c.nodes[0], len(c.nodes)
    for _ in range(40):                                 # until every REQUEST has arrived or been dropped
        cl = await ld.counters()
        if cl["nreq_in"] + cl["nreq_drop"] == per * (n - 1):
            break
        await c.cycles(2000)
    total = per + cl["nreq_in"]
    assert cl["nreq_drop"] > 0 and cl["nreq_in"] + cl["nreq_drop"] == per * (n - 1), cl
    await c.until(lambda: ld.commit == total, 80000, "leader commit %d" % total)
    for nd in c.nodes:
        await c.until(lambda: len(nd.entries()) >= total, 20000, "node %d entries" % nd.i)
    check_same_log(c, total)
    dut._log.info("leader %s", cl)


@cocotb.test()
async def t0_smoke(dut):
    """Five 64-byte operations."""
    c = await replicate(dut, op=64, count=5, batch_posts=5)
    for nd in c.nodes:
        await c.until(lambda: len(nd.entries()) >= 5, 20000, "node %d entries" % nd.i)
        c.check_entries(nd, 5)


@cocotb.test()
async def t1_small_operations(dut):
    """120 64-byte operations: two unicast APPENDs each (Figure 4), every one in the log twice at the leader."""
    c = await replicate(dut, op=64, count=120, batch_posts=7)
    for nd in c.nodes:
        await c.until(lambda: len(nd.entries()) >= 120, 20000, "node %d entries" % nd.i)
        c.check_entries(nd, 120)
    cl = await c.nodes[0].counters()
    assert cl["tx_appends"] == 240 and cl["retx_started"] == 0 and cl["requests"] == 120, cl
    commits = [m["commit"] for m in c.nodes[0].msgs if m["type"] == T_COMMIT]
    assert commits == sorted(commits) and commits[-1] == 120
    for nd in c.nodes[1:]:
        f = await nd.counters()
        assert f["rx_appended"] == 120 and f["tx_replies"] == 120, f      # one APPEND_OK per APPEND
    dut._log.info("leader %s", cl)


@cocotb.test()
async def t2_full_operations(dut):
    """60 1984-byte operations."""
    c = await replicate(dut, op=1984, count=60, batch_posts=5)
    for nd in c.nodes:
        await c.until(lambda: len(nd.entries()) >= 60, 20000, "node %d entries" % nd.i)
        c.check_entries(nd, 60)


@cocotb.test()
async def t3_loss_and_retransmission(dut):
    """Lost APPENDs: the next one shows the gap, the follower asks, the buffer resends
    everything. Lost APPEND_OKs: covered by the other follower or the next OK."""
    lost_app = {(1, 5), (1, 6), (2, 20), (1, 40), (2, 41)}      # (to follower, its index)
    lost_ok = {(2, 10), (1, 30), (2, 55)}                       # (from follower, its lastLogIndex)
    seen = set()

    def drop(src, dst, frame):
        typ, idx = frame[43], int.from_bytes(frame[52:58], "little")
        key = (dst, idx + 1) if typ == T_APPEND else (src, idx)
        if typ == T_APPEND and key in lost_app and key not in seen:
            seen.add(key)
            return True
        if typ == T_OK and key in lost_ok and key not in seen:
            seen.add(key)
            return True
        return False

    c = await replicate(dut, op=256, count=80, batch_posts=4, drop=drop)
    for nd in c.nodes:
        await c.until(lambda: len(nd.entries()) >= 80, 30000, "node %d entries" % nd.i)
        c.check_entries(nd, 80)
    cl = await c.nodes[0].counters()
    f1 = await c.nodes[1].counters()
    assert cl["retx_in"] >= 1 and cl["retx_started"] >= 1 and f1["retx_sent"] >= 1 and f1["rx_ignored"] >= 1, (cl, f1)
    dut._log.info("leader %s | node1 %s | dropped %d", cl, f1, c.dropped)


@cocotb.test()
async def t4_dead_follower(dut):
    """Node 2 hears nothing and says nothing: node 0 and node 1 are a quorum."""
    c = await replicate(dut, op=64, count=60, batch_posts=6, drop=lambda s, d, f: d == 2 or s == 2)
    c.check_entries(c.nodes[1], 60)
    st = await c.nodes[0].rd_reg(R_STATUS)
    assert st & 1 and not st & 2, hex(st)


@cocotb.test()
async def t5_batched_log(dut):
    """MCDMA batching (4.3): batch 4, timeout 300 cycles - fewer descriptors than messages."""
    c = await replicate(dut, op=64, count=40, batch_posts=10, batch=4, batch_timeout=300)
    for nd in c.nodes:
        await c.until(lambda: len(nd.entries()) >= 40, 20000, "node %d entries" % nd.i)
        c.check_entries(nd, 40)
        assert nd.cpls < len(nd.msgs), (nd.i, nd.cpls, len(nd.msgs))


@cocotb.test()
async def t6_beyond_the_buffer(dut):
    """A follower asks for an entry the buffer no longer holds: the leader halts (4.4)."""
    def drop(src, dst, frame):
        idx = int.from_bytes(frame[52:58], "little")
        return frame[43] == T_APPEND and dst == 1 and 4 <= idx <= 20      # prevLogIndex 4..20: entries 5..21
    c = Cluster(dut)
    c.drop = drop
    await c.start(64, retx_slots=8)                  # 8 APPENDs: 4 entries
    ld = c.nodes[0]
    await ld.post(30)
    await c.until(lambda: any(m["type"] == T_HALT for m in ld.msgs), 40000, "a HALT message")
    st = await ld.rd_reg(R_STATUS)
    assert st & 2 and (st >> 8) & 0xFF == 2, hex(st)
