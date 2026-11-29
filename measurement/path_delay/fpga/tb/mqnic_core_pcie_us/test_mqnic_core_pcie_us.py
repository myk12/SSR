# SPDX-License-Identifier: BSD-2-Clause-Views
# Copyright (c) 2021-2023 The Regents of the University of California
#
# nicmeas in the whole Corundum core (../../../METHOD.md): the TB class and
# run_test_nic are Corundum's (app/template), with the PTP clock at the period
# the core was built for; the nicmeas test follows nicprobe's.

import logging
import os
import struct
import sys

import scapy.utils
from scapy.layers.l2 import Ether
from scapy.layers.inet import IP, UDP

import cocotb
from cocotb.log import SimLog
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, Timer

from cocotbext.axi import AxiStreamBus
from cocotbext.axi import AxiSlave, AxiBus, SparseMemoryRegion
from cocotbext.eth import EthMac
from cocotbext.pcie.core import RootComplex
from cocotbext.pcie.xilinx.us import UltraScalePlusPcieDevice

try:
    import mqnic
except ImportError:
    # attempt import from current directory
    sys.path.insert(0, os.path.join(os.path.dirname(__file__)))
    try:
        import mqnic
    finally:
        del sys.path[0]


class TB(object):
    def __init__(self, dut, msix_count=32):
        self.dut = dut

        self.log = SimLog("cocotb.tb")
        self.log.setLevel(logging.DEBUG)

        # PCIe
        self.rc = RootComplex()

        self.rc.max_payload_size = 0x1  # 256 bytes
        self.rc.max_read_request_size = 0x2  # 512 bytes

        self.dev = UltraScalePlusPcieDevice(
            # configuration options
            pcie_generation=3,
            # pcie_link_width=16,
            user_clk_frequency=250e6,
            alignment="dword",
            cq_straddle=len(dut.pcie_if_inst.pcie_us_if_cq_inst.rx_req_tlp_valid_reg) > 1,
            cc_straddle=len(dut.pcie_if_inst.pcie_us_if_cc_inst.out_tlp_valid) > 1,
            rq_straddle=len(dut.pcie_if_inst.pcie_us_if_rq_inst.out_tlp_valid) > 1,
            rc_straddle=len(dut.pcie_if_inst.pcie_us_if_rc_inst.rx_cpl_tlp_valid_reg) > 1,
            rc_4tlp_straddle=len(dut.pcie_if_inst.pcie_us_if_rc_inst.rx_cpl_tlp_valid_reg) > 2,
            pf_count=1,
            max_payload_size=1024,
            enable_client_tag=True,
            enable_extended_tag=True,
            enable_parity=False,
            enable_rx_msg_interface=False,
            enable_sriov=False,
            enable_extended_configuration=False,

            pf0_msi_enable=False,
            pf0_msi_count=32,
            pf1_msi_enable=False,
            pf1_msi_count=1,
            pf2_msi_enable=False,
            pf2_msi_count=1,
            pf3_msi_enable=False,
            pf3_msi_count=1,
            pf0_msix_enable=True,
            pf0_msix_table_size=msix_count-1,
            pf0_msix_table_bir=0,
            pf0_msix_table_offset=0x00010000,
            pf0_msix_pba_bir=0,
            pf0_msix_pba_offset=0x00018000,
            pf1_msix_enable=False,
            pf1_msix_table_size=0,
            pf1_msix_table_bir=0,
            pf1_msix_table_offset=0x00000000,
            pf1_msix_pba_bir=0,
            pf1_msix_pba_offset=0x00000000,
            pf2_msix_enable=False,
            pf2_msix_table_size=0,
            pf2_msix_table_bir=0,
            pf2_msix_table_offset=0x00000000,
            pf2_msix_pba_bir=0,
            pf2_msix_pba_offset=0x00000000,
            pf3_msix_enable=False,
            pf3_msix_table_size=0,
            pf3_msix_table_bir=0,
            pf3_msix_table_offset=0x00000000,
            pf3_msix_pba_bir=0,
            pf3_msix_pba_offset=0x00000000,

            # signals
            # Clock and Reset Interface
            user_clk=dut.clk,
            user_reset=dut.rst,
            # user_lnk_up
            # sys_clk
            # sys_clk_gt
            # sys_reset
            # phy_rdy_out

            # Requester reQuest Interface
            rq_bus=AxiStreamBus.from_prefix(dut, "m_axis_rq"),
            pcie_rq_seq_num0=dut.s_axis_rq_seq_num_0,
            pcie_rq_seq_num_vld0=dut.s_axis_rq_seq_num_valid_0,
            pcie_rq_seq_num1=dut.s_axis_rq_seq_num_1,
            pcie_rq_seq_num_vld1=dut.s_axis_rq_seq_num_valid_1,
            # pcie_rq_tag0
            # pcie_rq_tag1
            # pcie_rq_tag_av
            # pcie_rq_tag_vld0
            # pcie_rq_tag_vld1

            # Requester Completion Interface
            rc_bus=AxiStreamBus.from_prefix(dut, "s_axis_rc"),

            # Completer reQuest Interface
            cq_bus=AxiStreamBus.from_prefix(dut, "s_axis_cq"),
            # pcie_cq_np_req
            # pcie_cq_np_req_count

            # Completer Completion Interface
            cc_bus=AxiStreamBus.from_prefix(dut, "m_axis_cc"),

            # Transmit Flow Control Interface
            # pcie_tfc_nph_av=dut.pcie_tfc_nph_av,
            # pcie_tfc_npd_av=dut.pcie_tfc_npd_av,

            # Configuration Management Interface
            cfg_mgmt_addr=dut.cfg_mgmt_addr,
            cfg_mgmt_function_number=dut.cfg_mgmt_function_number,
            cfg_mgmt_write=dut.cfg_mgmt_write,
            cfg_mgmt_write_data=dut.cfg_mgmt_write_data,
            cfg_mgmt_byte_enable=dut.cfg_mgmt_byte_enable,
            cfg_mgmt_read=dut.cfg_mgmt_read,
            cfg_mgmt_read_data=dut.cfg_mgmt_read_data,
            cfg_mgmt_read_write_done=dut.cfg_mgmt_read_write_done,
            # cfg_mgmt_debug_access

            # Configuration Status Interface
            # cfg_phy_link_down
            # cfg_phy_link_status
            # cfg_negotiated_width
            # cfg_current_speed
            cfg_max_payload=dut.cfg_max_payload,
            cfg_max_read_req=dut.cfg_max_read_req,
            # cfg_function_status
            # cfg_vf_status
            # cfg_function_power_state
            # cfg_vf_power_state
            # cfg_link_power_state
            # cfg_err_cor_out
            # cfg_err_nonfatal_out
            # cfg_err_fatal_out
            # cfg_local_error_out
            # cfg_local_error_valid
            # cfg_rx_pm_state
            # cfg_tx_pm_state
            # cfg_ltssm_state
            cfg_rcb_status=dut.cfg_rcb_status,
            # cfg_obff_enable
            # cfg_pl_status_change
            # cfg_tph_requester_enable
            # cfg_tph_st_mode
            # cfg_vf_tph_requester_enable
            # cfg_vf_tph_st_mode

            # Configuration Received Message Interface
            # cfg_msg_received
            # cfg_msg_received_data
            # cfg_msg_received_type

            # Configuration Transmit Message Interface
            # cfg_msg_transmit
            # cfg_msg_transmit_type
            # cfg_msg_transmit_data
            # cfg_msg_transmit_done

            # Configuration Flow Control Interface
            cfg_fc_ph=dut.cfg_fc_ph,
            cfg_fc_pd=dut.cfg_fc_pd,
            cfg_fc_nph=dut.cfg_fc_nph,
            cfg_fc_npd=dut.cfg_fc_npd,
            cfg_fc_cplh=dut.cfg_fc_cplh,
            cfg_fc_cpld=dut.cfg_fc_cpld,
            cfg_fc_sel=dut.cfg_fc_sel,

            # Configuration Control Interface
            # cfg_hot_reset_in
            # cfg_hot_reset_out
            # cfg_config_space_enable
            # cfg_dsn
            # cfg_bus_number
            # cfg_ds_port_number
            # cfg_ds_bus_number
            # cfg_ds_device_number
            # cfg_ds_function_number
            # cfg_power_state_change_ack
            # cfg_power_state_change_interrupt
            cfg_err_cor_in=dut.status_error_cor,
            cfg_err_uncor_in=dut.status_error_uncor,
            # cfg_flr_in_process
            # cfg_flr_done
            # cfg_vf_flr_in_process
            # cfg_vf_flr_func_num
            # cfg_vf_flr_done
            # cfg_pm_aspm_l1_entry_reject
            # cfg_pm_aspm_tx_l0s_entry_disable
            # cfg_req_pm_transition_l23_ready
            # cfg_link_training_enable

            # Configuration Interrupt Controller Interface
            # cfg_interrupt_int
            # cfg_interrupt_sent
            # cfg_interrupt_pending
            # cfg_interrupt_msi_enable
            # cfg_interrupt_msi_mmenable
            # cfg_interrupt_msi_mask_update
            # cfg_interrupt_msi_data
            # cfg_interrupt_msi_select
            # cfg_interrupt_msi_int
            # cfg_interrupt_msi_pending_status
            # cfg_interrupt_msi_pending_status_data_enable
            # cfg_interrupt_msi_pending_status_function_num
            # cfg_interrupt_msi_sent
            # cfg_interrupt_msi_fail
            cfg_interrupt_msix_enable=dut.cfg_interrupt_msix_enable,
            cfg_interrupt_msix_mask=dut.cfg_interrupt_msix_mask,
            cfg_interrupt_msix_vf_enable=dut.cfg_interrupt_msix_vf_enable,
            cfg_interrupt_msix_vf_mask=dut.cfg_interrupt_msix_vf_mask,
            cfg_interrupt_msix_address=dut.cfg_interrupt_msix_address,
            cfg_interrupt_msix_data=dut.cfg_interrupt_msix_data,
            cfg_interrupt_msix_int=dut.cfg_interrupt_msix_int,
            cfg_interrupt_msix_vec_pending=dut.cfg_interrupt_msix_vec_pending,
            cfg_interrupt_msix_vec_pending_status=dut.cfg_interrupt_msix_vec_pending_status,
            cfg_interrupt_msix_sent=dut.cfg_interrupt_msix_sent,
            cfg_interrupt_msix_fail=dut.cfg_interrupt_msix_fail,
            # cfg_interrupt_msi_attr
            # cfg_interrupt_msi_tph_present
            # cfg_interrupt_msi_tph_type
            # cfg_interrupt_msi_tph_st_tag
            cfg_interrupt_msi_function_number=dut.cfg_interrupt_msi_function_number,

            # Configuration Extend Interface
            # cfg_ext_read_received
            # cfg_ext_write_received
            # cfg_ext_register_number
            # cfg_ext_function_number
            # cfg_ext_write_data
            # cfg_ext_write_byte_enable
            # cfg_ext_read_data
            # cfg_ext_read_data_valid
        )

        # self.dev.log.setLevel(logging.DEBUG)

        self.rc.make_port().connect(self.dev)

        self.driver = mqnic.Driver()

        self.dev.functions[0].configure_bar(0, 2**len(dut.core_pcie_inst.axil_ctrl_araddr), ext=True, prefetch=True)
        if hasattr(dut.core_pcie_inst, 'pcie_app_ctrl'):
            self.dev.functions[0].configure_bar(2, 2**len(dut.core_pcie_inst.axil_app_ctrl_araddr), ext=True, prefetch=True)

        core_inst = dut.core_pcie_inst.core_inst

        # Ethernet
        self.port_mac = []

        eth_int_if_width = len(core_inst.m_axis_tx_tdata) / len(core_inst.m_axis_tx_tvalid)
        eth_clock_period = 6.4
        eth_speed = 10e9

        if eth_int_if_width == 64:
            # 10G
            eth_clock_period = 6.4
            eth_speed = 10e9
        elif eth_int_if_width == 128:
            # 25G
            eth_clock_period = 2.56
            eth_speed = 25e9
        elif eth_int_if_width == 512:
            # 100G
            eth_clock_period = 3.102
            eth_speed = 100e9

        for iface in core_inst.iface:
            for k in range(len(iface.port)):
                cocotb.start_soon(Clock(iface.port[k].port_rx_clk, eth_clock_period, units="ns").start())
                cocotb.start_soon(Clock(iface.port[k].port_tx_clk, eth_clock_period, units="ns").start())

                iface.port[k].port_rx_rst.setimmediatevalue(0)
                iface.port[k].port_tx_rst.setimmediatevalue(0)

                mac = EthMac(
                    tx_clk=iface.port[k].port_tx_clk,
                    tx_rst=iface.port[k].port_tx_rst,
                    tx_bus=AxiStreamBus.from_prefix(iface.interface_inst.port[k].port_inst.port_tx_inst, "m_axis_tx"),
                    tx_ptp_time=iface.port[k].port_tx_ptp_ts_tod if core_inst.PTP_TS_FMT_TOD.value else iface.port[k].port_tx_ptp_ts_rel,
                    tx_ptp_ts=iface.interface_inst.port[k].port_inst.port_tx_inst.s_axis_tx_cpl_ts,
                    tx_ptp_ts_tag=iface.interface_inst.port[k].port_inst.port_tx_inst.s_axis_tx_cpl_tag,
                    tx_ptp_ts_valid=iface.interface_inst.port[k].port_inst.port_tx_inst.s_axis_tx_cpl_valid,
                    rx_clk=iface.port[k].port_rx_clk,
                    rx_rst=iface.port[k].port_rx_rst,
                    rx_bus=AxiStreamBus.from_prefix(iface.interface_inst.port[k].port_inst.port_rx_inst, "s_axis_rx"),
                    rx_ptp_time=iface.port[k].port_rx_ptp_ts_tod if core_inst.PTP_TS_FMT_TOD.value else iface.port[k].port_rx_ptp_ts_rel,
                    ifg=12, speed=eth_speed
                )

                self.port_mac.append(mac)

        dut.eth_tx_status.setimmediatevalue(2**len(core_inst.m_axis_tx_tvalid)-1)
        dut.eth_tx_fc_quanta_clk_en.setimmediatevalue(2**len(core_inst.m_axis_tx_tvalid)-1)
        dut.eth_rx_status.setimmediatevalue(2**len(core_inst.m_axis_tx_tvalid)-1)
        dut.eth_rx_lfc_req.setimmediatevalue(0)
        dut.eth_rx_pfc_req.setimmediatevalue(0)
        dut.eth_rx_fc_quanta_clk_en.setimmediatevalue(2**len(core_inst.m_axis_tx_tvalid)-1)

        # DDR
        self.ddr_group_size = core_inst.DDR_GROUP_SIZE.value
        self.ddr_ram = []
        self.ddr_axi_if = []
        if hasattr(core_inst, 'ddr'):
            ram = None
            for i, ch in enumerate(core_inst.ddr.dram_if_inst.ch):
                cocotb.start_soon(Clock(ch.ch_clk, 3.332, units="ns").start())
                ch.ch_rst.setimmediatevalue(0)
                ch.ch_status.setimmediatevalue(1)

                if i % self.ddr_group_size == 0:
                    ram = SparseMemoryRegion()
                    self.ddr_ram.append(ram)
                self.ddr_axi_if.append(AxiSlave(AxiBus.from_prefix(ch, "axi_ch"), ch.ch_clk, ch.ch_rst, target=ram))

        # HBM
        self.hbm_group_size = core_inst.HBM_GROUP_SIZE.value
        self.hbm_ram = []
        self.hbm_axi_if = []
        if hasattr(core_inst, 'hbm'):
            ram = None
            for i, ch in enumerate(core_inst.hbm.dram_if_inst.ch):
                cocotb.start_soon(Clock(ch.ch_clk, 2.222, units="ns").start())
                ch.ch_rst.setimmediatevalue(0)
                ch.ch_status.setimmediatevalue(1)

                if i % self.hbm_group_size == 0:
                    ram = SparseMemoryRegion()
                    self.hbm_ram.append(ram)
                self.hbm_axi_if.append(AxiSlave(AxiBus.from_prefix(ch, "axi_ch"), ch.ch_clk, ch.ch_rst, target=ram))

        dut.ctrl_reg_wr_wait.setimmediatevalue(0)
        dut.ctrl_reg_wr_ack.setimmediatevalue(0)
        dut.ctrl_reg_rd_data.setimmediatevalue(0)
        dut.ctrl_reg_rd_wait.setimmediatevalue(0)
        dut.ctrl_reg_rd_ack.setimmediatevalue(0)

        # The PTP clock at the period the core was built for (1024/165 ns on
        # the AU200), so the PHC's increment and the clock agree.
        ptp_clk_period = int(dut.PTP_CLK_PERIOD_NS_NUM.value) / int(dut.PTP_CLK_PERIOD_NS_DENOM.value)
        cocotb.start_soon(Clock(dut.ptp_clk, round(ptp_clk_period, 3), units="ns").start())
        dut.ptp_rst.setimmediatevalue(0)
        cocotb.start_soon(Clock(dut.ptp_sample_clk, 8, units="ns").start())

        dut.s_axis_stat_tdata.setimmediatevalue(0)
        dut.s_axis_stat_tid.setimmediatevalue(0)
        dut.s_axis_stat_tvalid.setimmediatevalue(0)

        self.loopback_enable = False
        cocotb.start_soon(self._run_loopback())

    async def init(self):

        for mac in self.port_mac:
            mac.rx.reset.setimmediatevalue(0)
            mac.tx.reset.setimmediatevalue(0)

        self.dut.ptp_rst.setimmediatevalue(0)

        for ram in self.ddr_axi_if + self.ddr_axi_if:
            ram.write_if.reset.setimmediatevalue(0)

        await RisingEdge(self.dut.clk)
        await RisingEdge(self.dut.clk)

        for mac in self.port_mac:
            mac.rx.reset.setimmediatevalue(1)
            mac.tx.reset.setimmediatevalue(1)

        self.dut.ptp_rst.setimmediatevalue(1)

        for ram in self.ddr_axi_if + self.ddr_axi_if:
            ram.write_if.reset.setimmediatevalue(1)

        await FallingEdge(self.dut.rst)
        await Timer(100, 'ns')

        await RisingEdge(self.dut.clk)
        await RisingEdge(self.dut.clk)

        for mac in self.port_mac:
            mac.rx.reset.setimmediatevalue(0)
            mac.tx.reset.setimmediatevalue(0)

        self.dut.ptp_rst.setimmediatevalue(0)

        for ram in self.ddr_axi_if + self.ddr_axi_if:
            ram.write_if.reset.setimmediatevalue(0)

        await self.rc.enumerate()

    async def _run_loopback(self):
        while True:
            await RisingEdge(self.dut.clk)

            if self.loopback_enable:
                for mac in self.port_mac:
                    if not mac.tx.empty():
                        await mac.rx.send(await mac.tx.recv())

@cocotb.test()
async def run_test_nic(dut):

    tb = TB(dut, msix_count=2**len(dut.core_pcie_inst.irq_index))

    await tb.init()

    tb.log.info("Init driver")
    await tb.driver.init_pcie_dev(tb.rc.find_device(tb.dev.functions[0].pcie_id))
    for interface in tb.driver.interfaces:
        await interface.ndevs[0].open()

    tb.log.info("Init complete")

    tb.log.info("Send and receive single packet")

    for interface in tb.driver.interfaces:
        data = bytearray([x % 256 for x in range(1024)])

        await interface.ndevs[0].start_xmit(data, 0)

        pkt = await tb.port_mac[interface.index*interface.port_count].tx.recv()
        tb.log.info("Packet: %s", pkt)

        await tb.port_mac[interface.index*interface.port_count].rx.send(pkt)

        pkt = await interface.ndevs[0].recv()

        tb.log.info("Packet: %s", pkt)
        if interface.if_feature_rx_csum:
            assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff

    tb.log.info("RX and TX checksum tests")

    payload = bytes([x % 256 for x in range(256)])
    eth = Ether(src='5A:51:52:53:54:55', dst='DA:D1:D2:D3:D4:D5')
    ip = IP(src='192.168.1.100', dst='192.168.1.101')
    udp = UDP(sport=1, dport=2)
    test_pkt = eth / ip / udp / payload

    if tb.driver.interfaces[0].if_feature_tx_csum:
        test_pkt2 = test_pkt.copy()
        test_pkt2[UDP].chksum = scapy.utils.checksum(bytes(test_pkt2[UDP]))

        await tb.driver.interfaces[0].ndevs[0].start_xmit(test_pkt2.build(), 0, 34, 6)
    else:
        await tb.driver.interfaces[0].ndevs[0].start_xmit(test_pkt.build(), 0)

    pkt = await tb.port_mac[0].tx.recv()
    tb.log.info("Packet: %s", pkt)

    await tb.port_mac[0].rx.send(pkt)

    pkt = await tb.driver.interfaces[0].ndevs[0].recv()

    tb.log.info("Packet: %s", pkt)
    if tb.driver.interfaces[0].if_feature_rx_csum:
        assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff
    assert Ether(pkt.data).build() == test_pkt.build()

    tb.log.info("Queue mapping offset test")

    data = bytearray([x % 256 for x in range(1024)])

    tb.loopback_enable = True

    for k in range(4):
        await tb.driver.interfaces[0].set_rx_queue_map_indir_table(0, 0, tb.driver.interfaces[0].ndevs[0].rxq[k].index)

        await tb.driver.interfaces[0].ndevs[0].start_xmit(data, 0)

        pkt = await tb.driver.interfaces[0].ndevs[0].recv()

        tb.log.info("Packet: %s", pkt)
        if tb.driver.interfaces[0].if_feature_rx_csum:
            assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff
        assert pkt.queue == tb.driver.interfaces[0].ndevs[0].rxq[k].index

    tb.loopback_enable = False

    await tb.driver.interfaces[0].ndevs[0].update_rx_queue_map_indir_table()

    tb.log.info("Queue mapping RSS mask test")

    await tb.driver.interfaces[0].set_rx_queue_map_rss_mask(0, 0x00000003)

    tb.loopback_enable = True

    queues = set()

    for k in range(64):
        payload = bytes([x % 256 for x in range(256)])
        eth = Ether(src='5A:51:52:53:54:55', dst='DA:D1:D2:D3:D4:D5')
        ip = IP(src='192.168.1.100', dst='192.168.1.101')
        udp = UDP(sport=1, dport=k+0)
        test_pkt = eth / ip / udp / payload

        if tb.driver.interfaces[0].if_feature_tx_csum:
            test_pkt2 = test_pkt.copy()
            test_pkt2[UDP].chksum = scapy.utils.checksum(bytes(test_pkt2[UDP]))

            await tb.driver.interfaces[0].ndevs[0].start_xmit(test_pkt2.build(), 0, 34, 6)
        else:
            await tb.driver.interfaces[0].ndevs[0].start_xmit(test_pkt.build(), 0)

    for k in range(64):
        pkt = await tb.driver.interfaces[0].ndevs[0].recv()

        tb.log.info("Packet: %s", pkt)
        if tb.driver.interfaces[0].if_feature_rx_csum:
            assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff

        queues.add(pkt.queue)

    assert len(queues) == 4

    tb.loopback_enable = False

    await tb.driver.interfaces[0].set_rx_queue_map_rss_mask(0, 0xffffffff)

    tb.log.info("Multiple small packets")

    count = 64

    pkts = [bytearray([(x+k) % 256 for x in range(60)]) for k in range(count)]

    tb.loopback_enable = True

    for p in pkts:
        await tb.driver.interfaces[0].ndevs[0].start_xmit(p, 0)

    for k in range(count):
        pkt = await tb.driver.interfaces[0].ndevs[0].recv()

        tb.log.info("Packet: %s", pkt)
        assert pkt.data == pkts[k]
        if tb.driver.interfaces[0].if_feature_rx_csum:
            assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff

    tb.loopback_enable = False

    tb.log.info("Multiple TX queues")

    count = 1024

    pkts = [bytearray([(x+k) % 256 for x in range(60)]) for k in range(count)]

    tb.loopback_enable = True

    for k in range(len(pkts)):
        await tb.driver.interfaces[0].ndevs[0].start_xmit(pkts[k], k % tb.driver.interfaces[0].ndevs[0].txq_count)

    for k in range(count):
        pkt = await tb.driver.interfaces[0].ndevs[0].recv()

        tb.log.info("Packet: %s", pkt)
        if tb.driver.interfaces[0].if_feature_rx_csum:
            assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff

    tb.loopback_enable = False

    tb.log.info("Multiple large packets")

    count = 64

    pkts = [bytearray([(x+k) % 256 for x in range(1514)]) for k in range(count)]

    tb.loopback_enable = True

    for p in pkts:
        await tb.driver.interfaces[0].ndevs[0].start_xmit(p, 0)

    for k in range(count):
        pkt = await tb.driver.interfaces[0].ndevs[0].recv()

        tb.log.info("Packet: %s", pkt)
        assert pkt.data == pkts[k]
        if tb.driver.interfaces[0].if_feature_rx_csum:
            assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff

    tb.loopback_enable = False

    tb.log.info("Jumbo frames")

    count = 64

    pkts = [bytearray([(x+k) % 256 for x in range(9014)]) for k in range(count)]

    tb.loopback_enable = True

    for p in pkts:
        await tb.driver.interfaces[0].ndevs[0].start_xmit(p, 0)

    for k in range(count):
        pkt = await tb.driver.interfaces[0].ndevs[0].recv()

        tb.log.info("Packet: %s", pkt)
        assert pkt.data == pkts[k]
        if tb.driver.interfaces[0].if_feature_rx_csum:
            assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff

    tb.loopback_enable = False

    if len(tb.driver.interfaces) > 1:
        tb.log.info("All interfaces")

        count = 64

        pkts = [bytearray([(x+k) % 256 for x in range(1514)]) for k in range(count)]

        tb.loopback_enable = True

        for k, p in enumerate(pkts):
            await tb.driver.interfaces[k % len(tb.driver.interfaces)].ndevs[0].start_xmit(p, 0)

        for k in range(count):
            pkt = await tb.driver.interfaces[k % len(tb.driver.interfaces)].ndevs[0].recv()

            tb.log.info("Packet: %s", pkt)
            assert pkt.data == pkts[k]
            if tb.driver.interfaces[0].if_feature_rx_csum:
                assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff

        tb.loopback_enable = False

    if len(tb.driver.interfaces[0].ndevs) > 1:
        tb.log.info("All interface 0 netdevs")

        for ndev in tb.driver.interfaces[0].ndevs:
            if not ndev.port_up:
                await ndev.open()

        count = 64

        pkts = [bytearray([(x+k) % 256 for x in range(1514)]) for k in range(count)]

        tb.loopback_enable = True

        queues = set()

        for k, p in enumerate(pkts):
            await tb.driver.interfaces[0].ndevs[k % len(tb.driver.interfaces[0].ndevs)].start_xmit(p, 0)

        for k in range(count):
            pkt = await tb.driver.interfaces[0].ndevs[k % len(tb.driver.interfaces[0].ndevs)].recv()

            tb.log.info("Packet: %s", pkt)
            assert pkt.data == pkts[k]
            if tb.driver.interfaces[0].if_feature_rx_csum:
                assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff

        tb.loopback_enable = False

    if tb.driver.interfaces[0].if_feature_lfc:
        tb.log.info("Test LFC pause frame RX")

        await tb.driver.interfaces[0].ports[0].set_lfc_ctrl(mqnic.MQNIC_PORT_LFC_CTRL_TX_LFC_EN | mqnic.MQNIC_PORT_LFC_CTRL_RX_LFC_EN)
        await tb.driver.hw_regs.read_dword(0)

        lfc_xoff = Ether(src='DA:D1:D2:D3:D4:D5', dst='01:80:C2:00:00:01', type=0x8808) / struct.pack('!HH', 0x0001, 2000)

        await tb.port_mac[0].rx.send(bytes(lfc_xoff))

        count = 16

        pkts = [bytearray([(x+k) % 256 for x in range(1514)]) for k in range(count)]

        tb.loopback_enable = True

        for p in pkts:
            await tb.driver.interfaces[0].ndevs[0].start_xmit(p, 0)

        for k in range(count):
            pkt = await tb.driver.interfaces[0].ndevs[0].recv()

            tb.log.info("Packet: %s", pkt)
            assert pkt.data == pkts[k]
            if tb.driver.interfaces[0].if_feature_rx_csum:
                assert pkt.rx_checksum == ~scapy.utils.checksum(bytes(pkt.data[14:])) & 0xffff

        tb.loopback_enable = False



# =============================================================================
# nicmeas
# =============================================================================
#
# The two ports are cabled to each other here (port 0's transmit into port 1's
# receive and back), as the switch does on the board: a frame sent on one port
# comes back on the other, through every tap of both. The register map is
# nm_csr.v's (../../../host/nm_regs.h).

NM_ID, NM_NOW, NM_CTRL, NM_PERIOD, NM_JITTER, NM_BURST, NM_LEN, NM_COUNT, NM_FLOW = \
    0x000, 0x00C, 0x010, 0x014, 0x018, 0x01C, 0x020, 0x024, 0x028
NM_SAMPLE, NM_STATUS = 0x038, 0x03C
NM_SENT, NM_MISSED, NM_CPL, NM_CPL_COLLIDE, NM_RX, NM_REC, NM_REC_DROP, NM_REC_COLLIDE = \
    0x040, 0x044, 0x048, 0x04C, 0x050, 0x054, 0x058, 0x05C
NM_REC_LEVEL, NM_REC_POP, NM_REC_W0, NM_TEMPLATE = 0x100, 0x104, 0x110, 0x200
NM_CTRL_ENABLE, NM_CTRL_MEAS, NM_CTRL_CLEAR = 0x1, 0x2, 0x100
NM_UDP_PORT = 6070


def nm_flow_reg(port, flow, word):
    """port p's counter of a flow: word 0 ARRIVED, 1 RECEIVED, 2 LOST, 3 LATE"""
    return 0x400 + 0x100 * port + 0x10 * flow + 4 * word


STAMPS = ["t_gen", "t_sync_tx", "t_direct_tx", "t_mac_tx", "t_mac_rx", "t_direct_rx", "t_sync_rx", "t_if_rx"]


def d32(a, b):
    """b - a on the 32-bit ns clock, signed."""
    v = (b - a) & 0xFFFFFFFF
    return v - (1 << 32) if v >> 31 else v


def nm_template(length, src_port):
    """the 42 bytes the host tool writes: Ethernet, IPv4 (its checksum computed), UDP with checksum 0"""
    ip = bytearray(20)
    ip[0], ip[8], ip[9] = 0x45, 64, 17
    ip[2:4] = (length - 14).to_bytes(2, "big")
    ip[12:16] = bytes([10, 0, 0, 1 + src_port])
    ip[16:20] = bytes([10, 0, 0, 2 - src_port])
    ip[10:12] = scapy.utils.checksum(bytes(ip)).to_bytes(2, "big")
    udp = (5000).to_bytes(2, "big") + NM_UDP_PORT.to_bytes(2, "big") + (length - 34).to_bytes(2, "big") + b"\0\0"
    eth = bytes.fromhex("02000000005a") + bytes([2, 0, 0, 0, 0, 0x10 + src_port]) + b"\x08\x00"
    t = eth + bytes(ip) + udp
    assert len(t) == 42
    return t


class NicMeasBench:
    def __init__(self, dut):
        self.dut = dut
        self.tb = TB(dut, msix_count=2**len(dut.core_pcie_inst.irq_index))
        self.log = self.tb.log

    async def bringup(self):
        tb = self.tb
        await tb.init()
        await tb.driver.init_pcie_dev(tb.rc.find_device(tb.dev.functions[0].pcie_id))
        for interface in tb.driver.interfaces:
            await interface.ndevs[0].open()
        self.regs = tb.driver.app_hw_regs
        assert self.regs is not None, "no application BAR"
        assert await self.regs.read_dword(NM_ID) == 0x4E4D4501
        cocotb.start_soon(self._cable())
        # every copy of the PTP clock locked before any stamp is compared (nicprobe's lesson:
        # while they converge the MAC clocks' stamps wander tens of ns against the core's)
        core = self.dut.core_pcie_inst.core_inst
        app = core.app.app_block_inst
        leaves = [app.port[n].tx_leaf_inst.locked for n in range(2)] + [app.port[n].rx_leaf_inst.locked for n in range(2)]
        for _ in range(2000):
            # bit 1: nm_clean_now has its clock (version 3), so the core-clock stamps are its own
            if all(int(x.value) == 1 for x in leaves) and await self.regs.read_dword(NM_STATUS) & 3 == 3:
                break
            await Timer(1, "us")
        else:
            assert False, "the PTP clocks never locked"
        self.log.info("PTP clocks locked at %s", cocotb.utils.get_sim_time("ns"))
        await Timer(5, "us")
        return self

    async def _cable(self):
        # port 0 <-> port 1, frame by frame (the MAC models keep their timing)
        a, b = self.tb.port_mac[0], self.tb.port_mac[1]
        while True:
            await RisingEdge(self.dut.clk)
            if not a.tx.empty():
                await b.rx.send(await a.tx.recv())
            if not b.tx.empty():
                await a.rx.send(await b.tx.recv())

    async def flow_counts(self, port, flow):
        return [await self.regs.read_dword(nm_flow_reg(port, flow, k)) for k in range(4)]

    async def run(self, *, port, meas, flow, count, length=1024, period=250, jitter=15, burst=1, sample=0):
        r = self.regs
        await r.write_dword(NM_CTRL, NM_CTRL_CLEAR)
        t = nm_template(length, port)
        for k in range(11):
            await r.write_dword(NM_TEMPLATE + 4 * k, struct.unpack("<I", (t + b"\0\0")[4 * k:4 * k + 4])[0])
        for a, v in ((NM_PERIOD, period), (NM_JITTER, jitter), (NM_BURST, burst), (NM_LEN, length), (NM_COUNT, count),
                     (NM_FLOW, flow), (NM_SAMPLE, sample)):
            await r.write_dword(a, v)
        await r.write_dword(NM_CTRL, NM_CTRL_ENABLE | (NM_CTRL_MEAS if meas else 0) | (port << 4))
        # wait for every frame to have come back (one takes ~2 us here)
        for _ in range(400):
            await Timer(1, "us")
            if await r.read_dword(NM_SENT) == count and (await self.flow_counts(1 - port, flow))[1] == count:
                break
        await r.write_dword(NM_CTRL, 0)
        recs = []
        level = await r.read_dword(NM_REC_LEVEL)
        for _ in range(level):
            w = [await r.read_dword(NM_REC_W0 + 4 * k) for k in range(10)]
            await r.write_dword(NM_REC_POP, 1)
            recs.append(w)
        counters = {name: await r.read_dword(a) for name, a in (("sent", NM_SENT), ("missed", NM_MISSED),
                    ("cpl", NM_CPL), ("rx", NM_RX), ("rec", NM_REC), ("rec_drop", NM_REC_DROP))}
        counters["flow"] = await self.flow_counts(1 - port, flow)
        self.log.info("nicmeas counters: %s", counters)
        return recs, counters

    def check(self, recs, *, count, port, length):
        assert len(recs) == count, f"{len(recs)} records, {count} frames"
        for i, w in enumerate(recs):
            seq, info = w[0], w[1]
            t = dict(zip(STAMPS, [w[2], w[3], w[4], w[5], w[6], w[7], w[8], w[9]]))
            assert seq == i, f"record {i}: seq {seq}"
            assert info >> 31 == 1, f"seq {seq}: the CMAC transmit timestamp was not found"
            assert (info >> 30) & 1 == 0, f"seq {seq}: the MAC flagged the frame bad"
            assert (info >> 27) & 7 == 1 - port, f"seq {seq}: received on interface {(info >> 27) & 7}"
            assert (info >> 16) & 0xFF == (port << 1) | 1, f"seq {seq}: flags {(info >> 16) & 0xFF:#x}"
            assert info & 0xFFFF == length, f"seq {seq}: length {info & 0xFFFF}"
            seg = [d32(t[STAMPS[k]], t[STAMPS[k + 1]]) for k in range(len(STAMPS) - 1)]
            assert all(s >= 0 for s in seg) and all(s < 2000 for s in seg), \
                f"seq {seq}: the stamps out of path order: " + ", ".join(f"{STAMPS[k]}->{STAMPS[k+1]} {seg[k]}" for k in range(len(seg)))
            assert seg[1] > 0 and seg[5] > 0, f"seq {seq}: the asynchronous FIFOs took no time ({seg})"
            if i == 0:
                self.log.info("seq 0, ns: " + ", ".join(f"{STAMPS[k]}->{STAMPS[k+1]} {seg[k]}" for k in range(len(seg))))


@cocotb.test()
async def run_test_nicmeas(dut):
    """The measured flow from port 0 to port 1: one record a frame, every stamp
    in path order, the CMAC's transmit stamp found, the receiving port's flow
    counters right. Then a load flow back to back from port 1 to port 0: no
    records, every frame counted, at line rate. Host frames go both ways while
    it runs, none of them lost, no frame of ours reaches the host."""
    b = await NicMeasBench(dut).bringup()
    tb = b.tb

    host = [bytearray([(x + k) % 256 for x in range(256)]) for k in range(8)]
    for p in host[:4]:
        await tb.driver.interfaces[0].ndevs[0].start_xmit(p, 0)

    b.log.info("the measured flow (5): port 0 -> port 1")
    recs, c = await b.run(port=0, meas=True, flow=5, count=12)
    b.check(recs, count=12, port=0, length=1024)
    assert c["sent"] == c["cpl"] == c["rx"] == c["rec"] == 12 and c["rec_drop"] == 0, c
    assert c["flow"] == [12, 12, 0, 0], c

    for p in host[4:]:
        await tb.driver.interfaces[1].ndevs[0].start_xmit(p, 0)

    b.log.info("a load flow (3) back to back: port 1 -> port 0, 128-B frames")
    t0 = cocotb.utils.get_sim_time("ns")
    recs, c = await b.run(port=1, meas=False, flow=3, count=40, length=128, period=0)
    assert recs == [] and c["rec"] == 0 and c["rx"] == 0, c
    assert c["sent"] == c["cpl"] == 40 and c["missed"] == 0, c
    assert c["flow"] == [40, 40, 0, 0], c
    b.log.info("40 load frames counted, %d ns of simulated time", cocotb.utils.get_sim_time("ns") - t0)

    for k, p in enumerate(host):
        got = await tb.driver.interfaces[1 if k < 4 else 0].ndevs[0].recv()
        assert got.data == p, f"host frame {k} came back as {bytes(got.data[:16]).hex()}"

    await RisingEdge(dut.clk)
    await RisingEdge(dut.clk)


def nm_host_frame(length, src_port, seq, flow):
    """a host frame as the host tool's --role host sends it: the template, the header with flags bit 4,
    zero slots (the kernel sends UDP with checksum 0, so the taps may write the payload)"""
    hdr = bytearray(length - 42)
    hdr[0:4] = (0x4E4D4531).to_bytes(4, "big")
    hdr[4:6] = (1).to_bytes(2, "big")
    hdr[6:8] = (86).to_bytes(2, "big")
    hdr[8:16] = seq.to_bytes(8, "big")
    hdr[16:18] = (0x10).to_bytes(2, "big")
    hdr[18:20] = flow.to_bytes(2, "big")
    for k in range(128 - 42, length - 42):
        hdr[k] = (k * 7 + seq) & 0xFF
    return bytes(nm_template(length, src_port)) + bytes(hdr)


HOST_SLOTS = {"if_tx": 9, "sync_tx": 1, "direct_tx": 2, "direct_rx": 6, "sync_rx": 7, "if_rx": 8}
# version 3: if_tx / if_rx once more on mqnic's own core-clock copy (the A/B check of nm_clean_now)
HOST_OLD_SLOTS = {"if_tx_old": 3, "if_rx_old": 4}


@cocotb.test()
async def run_test_nicmeas_host(dut):
    """Host frames (flags bit 4) from interface 0 through port 0 -> port 1 to interface 1: each comes back
    to the host whole, with the if tx, sync, direct and if rx stamps in path order and their valid bits
    (the CMAC stamps are Corundum's here), counted under its flow at port 1, never recorded; a generated
    measured flow running at the same time is unaffected."""
    b = await NicMeasBench(dut).bringup()
    tb, r = b.tb, b.regs
    await r.write_dword(NM_CTRL, NM_CTRL_CLEAR)
    n = 6
    sent = [nm_host_frame(1024, 0, s, 6) for s in range(n)]
    for p in sent:
        await tb.driver.interfaces[0].ndevs[0].start_xmit(p, 0)
    for s in range(n):
        got = bytes((await tb.driver.interfaces[1].ndevs[0].recv()).data)
        assert len(got) == 1024, f"host frame {s}: {len(got)} B"
        assert got[:64] == sent[s][:64] and got[128:] == sent[s][128:], f"host frame {s}: changed outside the stamps"
        valid = int.from_bytes(got[124:128], "big")
        want = sum(1 << k for k in list(HOST_SLOTS.values()) + list(HOST_OLD_SLOTS.values()))
        assert valid == want, f"host frame {s}: valid {valid:#x}, expected {want:#x}"
        t = {name: int.from_bytes(got[64 + 6 * k + 2:64 + 6 * k + 6], "big") for name, k in HOST_SLOTS.items()}
        order = ["if_tx", "sync_tx", "direct_tx", "direct_rx", "sync_rx", "if_rx"]
        seg = [d32(t[order[k]], t[order[k + 1]]) for k in range(len(order) - 1)]
        assert all(0 <= x < 5000 for x in seg), f"host frame {s}: stamps out of path order " + \
            ", ".join(f"{order[k]}->{order[k+1]} {seg[k]}" for k in range(len(seg)))
        # the model's core clock does not spread, so the old copy and nm_clean_now must agree to within
        # nm_clean_now's quantisation (two MAC periods, 6.2 ns) plus the old leaf's own few ns
        old = {name: int.from_bytes(got[64 + 6 * k + 2:64 + 6 * k + 6], "big") for name, k in HOST_OLD_SLOTS.items()}
        ab = [d32(old["if_tx_old"], t["if_tx"]), d32(old["if_rx_old"], t["if_rx"])]
        ab = [x - (1 << 32) if x >= 1 << 31 else x for x in ab]
        assert all(abs(x) <= 12 for x in ab), f"host frame {s}: clean - old if_tx {ab[0]}, if_rx {ab[1]} ns"
        if s == 0:
            b.log.info("host frame 0, ns: " + ", ".join(f"{order[k]}->{order[k+1]} {seg[k]}" for k in range(len(seg))))
        b.log.info("host frame %d: clean - old if_tx %d, if_rx %d ns", s, ab[0], ab[1])
    c = await b.flow_counts(1, 6)
    assert c == [n, n, 0, 0], f"flow 6 at port 1: {c}"
    assert await r.read_dword(NM_REC) == 0 and await r.read_dword(NM_REC_LEVEL) == 0, "a host frame was recorded"

    b.log.info("the measured flow (5) alongside: port 0 -> port 1")
    recs, c = await b.run(port=0, meas=True, flow=5, count=6)
    b.check(recs, count=6, port=0, length=1024)
    assert c["flow"] == [6, 6, 0, 0], c

    await RisingEdge(dut.clk)
    await RisingEdge(dut.clk)
