# =============================================================================
# pt_read_sdc_check.tcl — 第二阶段：用受限解释器 read_sdc 加载"纯 SDC"副本
#
# 为什么需要两阶段：PT 的 read_sdc 不提供 get_object_name/current_design/
# foreach_in_collection 等 db 访问命令 ⇒ 参数化签核 SDC 只能 `source`。
# 第一阶段（pt_signoff_check.tcl，SDC_WRITE_PLAIN=1）用 write_sdc 派生纯 SDC；
# 本脚本在**新会话**里 read_sdc 它，证明只有 read_sdc 的流程也能吃这份约束。
#
# 产物：report/<corner>/read_sdc/{check_timing.rpt,exceptions.rpt,summary.tsv,pt.log}
# 用法： SDC_CORNER=tt SDC_TOP=... SDC_NETLIST=... SDC_PLAIN=... pt_shell -f pt_read_sdc_check.tcl
# =============================================================================

set corner  [expr {[info exists env(SDC_CORNER)] ? $env(SDC_CORNER) : "tt"}]
set top     [expr {[info exists env(SDC_TOP)]    ? $env(SDC_TOP)    : "openpif_l2_top"}]
set netlist [expr {[info exists env(SDC_NETLIST)]? $env(SDC_NETLIST): "netlist/openpif_l2_top.syn.v"}]
set plain   [expr {[info exists env(SDC_PLAIN)]  ? $env(SDC_PLAIN)  : "constraints/openpif_core_signoff_0p4.plain.sdc"}]
set rd "./report/$corner/read_sdc"
file mkdir $rd

set_app_var sh_enable_page_mode false
source ./corners/n6_corners.tcl
set libs [n6_corner_libs $corner]
set link_path "* [join $libs { }]"
set target_library $libs
read_verilog $netlist
current_design $top
link_design

if {![file exists $plain]} {
  puts "ERROR-PT2: plain SDC missing: $plain"
  exit 3
}
if {[catch {read_sdc $plain} e]} {
  puts "ERROR-PT2: read_sdc failed: <$e>"
  exit 4
}
puts "INFO-PT2: read_sdc OK ($plain)"

# 与阶段一相同的适配层（l2 块网表才有非 core 契约端口）
if {[file exists ./adapt_l2_ports.tcl] && [info exists env(SDC_ADAPT)] && $env(SDC_ADAPT) eq "1"} {
  source ./adapt_l2_ports.tcl
}

catch {redirect $rd/check_timing.rpt {check_timing -verbose}}
catch {redirect $rd/exceptions.rpt {report_exceptions}}
catch {redirect $rd/clock_groups.rpt {report_clock}}
catch {redirect $rd/qor.rpt {report_qor}}

set fh [open $rd/check_timing.rpt r]
set txt [read $fh]; close $fh
set n_uncon 0
if {[regexp {There are (\d+) ports with no clock-relative input delay} $txt -> n_uncon]} {}
set ok [expr {[regexp {check_timing succeeded} $txt] ? 1 : 0}]

set fh [open $rd/summary.tsv w]
puts $fh "corner\t$corner"
puts $fh "plain_sdc\t$plain"
puts $fh "read_sdc_ok\t1"
puts $fh "check_timing_succeeded\t$ok"
puts $fh "ports_without_input_delay\t$n_uncon"
puts $fh "cells\t[sizeof_collection [get_cells -hier]]"
close $fh
puts "INFO-PT2: done -> $rd/summary.tsv"
exit
