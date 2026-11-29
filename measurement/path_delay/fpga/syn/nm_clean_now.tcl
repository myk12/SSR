# nm_clean_now: the clock crossings (rtl/nm_clean_now.v), in the style of Corundum's ptp_td_leaf.tcl.
# The MAC and core clocks are unrelated (QSFP vs PCIe reference), so without these Vivado would time the
# crossings as synchronous paths and fail them.

foreach inst [get_cells -hier -filter {(ORIG_REF_NAME == nm_clean_now || REF_NAME == nm_clean_now)}] {
    puts "Inserting timing constraints for nm_clean_now instance $inst"

    set src_clk [get_clocks -of_objects [get_pins "$inst/c_cnt_reg_reg[0]/C"]]
    set dst_clk [get_clocks -of_objects [get_pins "$inst/tgl_sync1_reg_reg/C"]]
    set src_period [if {[llength $src_clk]} {get_property -min PERIOD $src_clk} {expr 1.0}]
    set dst_period [if {[llength $dst_clk]} {get_property -min PERIOD $dst_clk} {expr 1.0}]
    set min_period [expr {min($src_period, $dst_period)}]

    # the Gray-coded count: one bit changes a clean cycle, so the bits must arrive within a clean period of
    # each other (bus skew), else the synchroniser could see two changes as one mixed value
    set_property ASYNC_REG TRUE [get_cells -hier -regexp ".*/(gray|tgl)_sync\[12\]_reg_reg(\\\[\\d+\\\])?" -filter "PARENT == $inst"]
    set_max_delay -from [get_cells "$inst/c_gray_reg_reg[*]"] -to [get_cells "$inst/gray_sync1_reg_reg[*]"] -datapath_only $min_period
    set_bus_skew  -from [get_cells "$inst/c_gray_reg_reg[*]"] -to [get_cells "$inst/gray_sync1_reg_reg[*]"] $src_period

    # the pair's toggle
    set_max_delay -from [get_cells "$inst/c_snap_tgl_reg_reg"] -to [get_cells "$inst/tgl_sync1_reg_reg"] -datapath_only $min_period

    # the pair itself: written on the toggle's clean edge, taken (into cap_*_reg, which DONT_TOUCH keeps as
    # registers of their own) two to three core cycles after the toggle crossed, and then left alone for
    # 2^SNAP_LOG2 clean cycles; a core period bounds it with room to spare. No -to: whatever the pair's
    # registers drive is this crossing (build3 named the destinations, synthesis renamed them, and the
    # paths were timed as synchronous: WNS -2.4 ns)
    set_max_delay -from [get_cells "$inst/c_snap_cnt_reg_reg[*]"] -datapath_only $dst_period
    set_max_delay -from [get_cells "$inst/c_snap_ts_reg_reg[*]"] -datapath_only $dst_period
}
