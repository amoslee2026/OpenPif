# temp/dc_flat_pipe.tcl — 方案 B（两级流水探针）的块级打平口径
#
# 与 `utils/dc_flat/flat_block.tcl` 的唯一差别：B 的顶层**有时钟**（clk_i），
# flat_block.tcl 只在"无时钟"分支补 io 约束 ⇒ 有时钟时端口路径不受约束、DC 不会
# 为 io→reg / reg→io 段优化（那正是 B 的两条关键段）。这里在既有 clock 上补
# in/out 0.03（与 clockless 口径同值：0.03 + 0.03 + 0.05 uncertainty ⇒ 0.29 可用），
# 其余（打平、compile_ultra、报告）与 flat_block.tcl 完全一致。
set_app_var hdlin_enable_hier_map false
set report_default_significant_digits 4

puts "INFO-FLAT: ungroup -all -flatten start"
if {[catch {ungroup -all -flatten} msg]} {
  puts "WARN-FLAT: ungroup failed: $msg"
} else {
  puts "INFO-FLAT: ungroup ok"
}

set clks [all_clocks]
if {[llength $clks] > 0} {
  set c [lindex $clks 0]
  set_input_delay  -clock $c 0.03 [all_inputs]
  set_output_delay -clock $c 0.03 [all_outputs]
  puts "INFO-FLAT: clock [get_attribute $c name] period=[get_attribute $c period] in/out=0.03"
} else {
  puts "ERROR-FLAT: no clock found (this probe expects clk_i); abort"
  exit 2
}

compile_ultra
puts "INFO-FLAT: compile_ultra done"

catch {report_qor > report/qor.rpt}
catch {report_area > report/area.rpt}
catch {report_area -hierarchy > report/area_hier.rpt}
catch {report_timing -max_paths 20 -nworst 3 > report/timing.rpt}
catch {report_constraint -all_violators > report/violators.rpt}

set r2r_from [all_registers -clock_pins]
set r2r_to   [all_registers -data_pins]
puts "BOUND-SETS from=[sizeof_collection $r2r_from] to=[sizeof_collection $r2r_to]"
if {[catch {report_timing -max_paths 20 -nworst 3 -from $r2r_from -to $r2r_to \
    > report/timing_boundary.rpt} msg]} { puts "BOUND-ERR r2r: $msg" }
