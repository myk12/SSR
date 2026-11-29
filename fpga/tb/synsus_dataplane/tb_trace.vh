// tb_trace.vh - a transaction trace of every port of the DUT, for the
// equivalence check of the dataplane simplification (docs/simplify.md 3).
// With +trace, every handshake on every interface is one line: the time, the
// interface, and what crossed it (outputs whenever valid && ready; the DUT's
// ready for its inputs only as the cycles they were accepted). Values on a
// bus while nobody takes them are not compared: they are not the function.
// Two RTL versions with the same function on this stimulus write the same file.
integer tr_fd = 0;
integer tr_i;
initial if ($test$plusargs("trace")) tr_fd = $fopen($sformatf("%s/trace.txt", `SYNSUS_TB_BUILD), "w");

always @(posedge clk) if (tr_fd != 0 && !rst) begin
    for (tr_i = 0; tr_i < IF_COUNT; tr_i = tr_i + 1) begin
        if (dut_m_axis_if_tx_tvalid[tr_i] && dut_m_axis_if_tx_tready[tr_i])
            $fwrite(tr_fd, "%0t txm%0d %h %h %b %h %h %h\n", $time, tr_i,
                    dut_m_axis_if_tx_tdata[tr_i*AXIS_DATA_WIDTH +: AXIS_DATA_WIDTH],
                    dut_m_axis_if_tx_tkeep[tr_i*AXIS_KEEP_WIDTH +: AXIS_KEEP_WIDTH],
                    dut_m_axis_if_tx_tlast[tr_i],
                    dut_m_axis_if_tx_tid[tr_i*AXIS_TX_ID_WIDTH +: AXIS_TX_ID_WIDTH],
                    dut_m_axis_if_tx_tdest[tr_i*AXIS_TX_DEST_WIDTH +: AXIS_TX_DEST_WIDTH],
                    dut_m_axis_if_tx_tuser[tr_i*AXIS_TX_USER_WIDTH +: AXIS_TX_USER_WIDTH]);
        if (dut_s_axis_if_tx_tvalid[tr_i] && dut_s_axis_if_tx_tready[tr_i])
            $fwrite(tr_fd, "%0t txs%0d\n", $time, tr_i);
        if (dut_m_axis_if_rx_tvalid[tr_i] && dut_m_axis_if_rx_tready[tr_i])
            $fwrite(tr_fd, "%0t rxm%0d %h %h %b %h %h %h\n", $time, tr_i,
                    dut_m_axis_if_rx_tdata[tr_i*AXIS_DATA_WIDTH +: AXIS_DATA_WIDTH],
                    dut_m_axis_if_rx_tkeep[tr_i*AXIS_KEEP_WIDTH +: AXIS_KEEP_WIDTH],
                    dut_m_axis_if_rx_tlast[tr_i],
                    dut_m_axis_if_rx_tid[tr_i*AXIS_RX_ID_WIDTH +: AXIS_RX_ID_WIDTH],
                    dut_m_axis_if_rx_tdest[tr_i*AXIS_RX_DEST_WIDTH +: AXIS_RX_DEST_WIDTH],
                    dut_m_axis_if_rx_tuser[tr_i*AXIS_RX_USER_WIDTH +: AXIS_RX_USER_WIDTH]);
        if (dut_s_axis_if_rx_tvalid[tr_i] && dut_s_axis_if_rx_tready[tr_i])
            $fwrite(tr_fd, "%0t rxs%0d\n", $time, tr_i);
        if (dut_m_axis_if_tx_cpl_valid[tr_i] && dut_m_axis_if_tx_cpl_ready[tr_i])
            $fwrite(tr_fd, "%0t cplm%0d %h %h\n", $time, tr_i,
                    dut_m_axis_if_tx_cpl_ts[tr_i*PTP_TS_WIDTH +: PTP_TS_WIDTH],
                    dut_m_axis_if_tx_cpl_tag[tr_i*TX_TAG_WIDTH +: TX_TAG_WIDTH]);
        if (dut_s_axis_if_tx_cpl_valid[tr_i] && dut_s_axis_if_tx_cpl_ready[tr_i])
            $fwrite(tr_fd, "%0t cpls%0d\n", $time, tr_i);
    end
    if (rd_desc_valid && rd_desc_ready)
        $fwrite(tr_fd, "%0t rdd %h %h %h %h %h\n", $time, rd_desc_dma_addr, rd_desc_ram_sel, rd_desc_ram_addr, rd_desc_len, rd_desc_tag);
    if (wr_desc_valid && wr_desc_ready)
        $fwrite(tr_fd, "%0t wrd %h %h %h %h %h\n", $time, wr_desc_dma_addr, wr_desc_ram_sel, wr_desc_ram_addr, wr_desc_len, wr_desc_tag);
    if (cwr_desc_valid && cwr_desc_ready)
        $fwrite(tr_fd, "%0t cwrd %h %h %h %h %h\n", $time, cwr_desc_dma_addr, cwr_desc_ram_sel, cwr_desc_ram_addr, cwr_desc_len, cwr_desc_tag);
    for (tr_i = 0; tr_i < RAM_SEG_COUNT; tr_i = tr_i + 1) begin
        if (wr_valid[tr_i] && wr_ready[tr_i])
            $fwrite(tr_fd, "%0t ramw%0d\n", $time, tr_i);
        if (wr_done[tr_i])
            $fwrite(tr_fd, "%0t ramwd%0d\n", $time, tr_i);
        if (cram_rd_valid[tr_i] && cram_rd_ready[tr_i])
            $fwrite(tr_fd, "%0t stgr%0d\n", $time, tr_i);
        if (cram_rd_resp_valid[tr_i])
            $fwrite(tr_fd, "%0t stgd%0d %h\n", $time, tr_i, cram_rd_data[tr_i*RAM_SEG_DATA_WIDTH +: RAM_SEG_DATA_WIDTH]);
        if (ccram_rd_valid[tr_i] && ccram_rd_ready[tr_i])
            $fwrite(tr_fd, "%0t verr%0d\n", $time, tr_i);
        if (ccram_rd_resp_valid[tr_i])
            $fwrite(tr_fd, "%0t verd%0d %h\n", $time, tr_i, ccram_rd_data[tr_i*RAM_SEG_DATA_WIDTH +: RAM_SEG_DATA_WIDTH]);
    end
    if (csr_rd_ack)
        $fwrite(tr_fd, "%0t csrr %h %h\n", $time, csr_addr, csr_rdata);
    if (csr_wr_ack)
        $fwrite(tr_fd, "%0t csrw %h\n", $time, csr_addr);
end
