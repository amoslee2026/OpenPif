# =============================================================================
# adapt_l2_ports.tcl — **验证适配层（不是签核约束）**
#
# 背景：签核 SDC 只对 `openpif_core_top` 的端口契约成立。手头最大的已映射网表是
# `openpif_l2_top`（mc_mc16 块级 DC 产物）：它有同样的 clk_i/sys_clk_i/rst_n_i 与
# AXI 主口（m_*），但多了 l1d/l1i/ciu/evt/err 等**块内**端口，且没有 core 侧
# irq/mtime/dbg/retire 端口。
# 为了让 `check_timing` 的剩余条目只反映"签核 SDC 自身的问题"而不是端口集合不匹配，
# 这里给 l2_top 多出来的端口补上同一套 in/out 预算，并单独标注。
#
# **禁止**把本文件的内容搬进 designs/sdc/openpif_core_signoff_0p4.sdc。
# =============================================================================

puts "INFO-PT-adapt: verification shim for non-core_top ports (l2_top netlist)"

set _adapt_in_delay  0.030
set _adapt_out_delay 0.040
set _adapt_clk clk

# 1) 复位端口（l2 用 rst_n_i）
foreach p {rst_n_i} {
  set c [get_ports -quiet $p]
  if {[sizeof_collection $c] > 0} {
    set_false_path -from $c
    set_input_delay -clock $_adapt_clk -max 0.0 $c
    set_input_delay -clock $_adapt_clk -min 0.0 $c
  }
}

# 2) 剩余输入：除时钟端口外，未在签核 SDC 覆盖的，统一给 30 ps
set _clk_ports [get_ports -quiet {clk_i sys_clk_i}]
set _covered_in {}
foreach p {m_arready m_awready m_wready m_rid m_rdata m_rresp m_rlast m_rvalid \
           m_bid m_bresp m_bvalid rst_n_i} {
  set c [get_ports -quiet $p]
  if {[sizeof_collection $c] > 0} { set _covered_in [add_to_collection $_covered_in $c] }
}
set _rest_in [remove_from_collection [all_inputs] [add_to_collection $_clk_ports $_covered_in]]
set _n 0
foreach_in_collection p $_rest_in {
  set_input_delay -clock $_adapt_clk -max $_adapt_in_delay  $p
  set_input_delay -clock $_adapt_clk -min $_adapt_in_delay  $p
  incr _n
}

# 3) 剩余输出：除已覆盖的 AXI 输出外，统一给 40 ps
set _covered_out {}
foreach p {m_arvalid m_awvalid m_wvalid m_rready m_bready m_bid m_bresp m_bvalid \
           m_arid m_araddr m_arlen m_arsize m_arburst m_arlock m_arcache m_arprot \
           m_ardomain m_arsnoop m_awid m_awaddr m_awlen m_awsize m_awburst m_awlock \
           m_awcache m_awprot m_awbar m_awdomain m_awsnoop m_wdata m_wstrb m_wlast} {
  set c [get_ports -quiet $p]
  if {[sizeof_collection $c] > 0} { set _covered_out [add_to_collection $_covered_out $c] }
}
set _rest_out [remove_from_collection [all_outputs] $_covered_out]
set _m 0
foreach_in_collection p $_rest_out {
  set_output_delay -clock $_adapt_clk -max $_adapt_out_delay $p
  set_output_delay -clock $_adapt_clk -min $_adapt_out_delay $p
  incr _m
}
puts "INFO-PT-adapt: extra ports budgeted in=$_n out=$_m (in=$_adapt_in_delay out=$_adapt_out_delay)"
