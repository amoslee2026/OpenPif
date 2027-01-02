# =============================================================================
# pt_signoff_check.tcl — 用 PrimeTime 验证签核 SDC（不要求收敛，只证明约束可被接受）
#
# 用法（远端工作目录已放好 netlist/constraints/corners/adapt）：
#   pt_shell -f pt_signoff_check.tcl
#   env: SDC_CORNER=tt|ss|ss_lv|ff|ff_hv   （缺省 tt）
#        SDC_TOP=<top module>              （缺省 openpif_l2_top）
#        SDC_NETLIST=<verilog>             （缺省 netlist/openpif_l2_top.syn.v）
#        SDC_ADAPT=1                       （缺省 1：给非 core 契约端口补预算，见 adapt_*.tcl）
#
# 产物（./report/<corner>/）：
#   sdc_source.log / check_timing.rpt / clock_groups.rpt / exceptions.rpt /
#   qor.rpt / timing_max.rpt / timing_min.rpt / drc.rpt / summary.tsv
# =============================================================================

set corner  [expr {[info exists env(SDC_CORNER)] ? $env(SDC_CORNER) : "tt"}]
set top     [expr {[info exists env(SDC_TOP)]    ? $env(SDC_TOP)    : "openpif_l2_top"}]
set netlist [expr {[info exists env(SDC_NETLIST)]? $env(SDC_NETLIST): "netlist/openpif_l2_top.syn.v"}]
set adapt   [expr {[info exists env(SDC_ADAPT)]  ? $env(SDC_ADAPT)  : "1"}]
set rd      "./report/$corner"
file mkdir $rd

set_app_var sh_enable_page_mode false
set_app_var timing_report_unconstrained_paths true

source ./corners/n6_corners.tcl
set libs [n6_corner_libs $corner]
puts "INFO-PT: corner=$corner libs=[llength $libs]"
foreach l $libs { puts "INFO-PT: lib=$l" }
set link_path "* [join $libs { }]"
set target_library $libs
set link_library   $link_path

read_verilog $netlist
current_design $top
if {[catch {link_design} e]} {
  puts "ERROR-PT: link_design failed: $e"
  exit 2
}
puts "INFO-PT: linked design=$top cells=[sizeof_collection [get_cells -hier]]"

# ---- 加载签核 SDC（source：文件含 Tcl 控制流/expr）--------------------------
set sdc_load [expr {[info exists env(SDC_LOAD)] ? $env(SDC_LOAD) : "source"}]
if {$sdc_load eq "read_sdc"} {
  if {[catch {read_sdc ./constraints/openpif_core_signoff_0p4.sdc} e]} {
    puts "ERROR-PT: SDC read_sdc failed: $e"
    exit 3
  }
} else {
  # 库按 SDC_CORNER 选，但签核 SDC 内部按 $sdc_corner 取 §4 corner 预设（uncertainty/derate），
  # 缺省 tt ⇒ 不注入会得到「ss/ff 库 + tt 预设」的混口径报告。这里让两者同源。
  if {[lsearch -exact {tt ss ss_lv ff ff_hv} $corner] >= 0} { set sdc_corner $corner }
  if {[catch {source ./constraints/openpif_core_signoff_0p4.sdc} e]} {
    puts "ERROR-PT: SDC source failed: $e"
    exit 3
  }
}
puts "INFO-PT: SDC loaded via $sdc_load"

# ---- 可选：派生纯 SDC（供只吃 read_sdc 的流程；PT 无 remove_sdc，故不在此重读）---
# 实测（2026-12-02，PT V-2023.12-SP5）：
#   write_sdc <file>            OK
#   write_sdc -no_timestamp ... CMD-010（不支持）
#   remove_sdc                  PT 无此命令
# 因此 read_sdc 路径由第二阶段脚本 pt_read_sdc_check.tcl 在**新会话**里验证。
set rt_ok -1
if {[info exists env(SDC_WRITE_PLAIN)] && $env(SDC_WRITE_PLAIN) eq "1"} {
  set pf ./constraints/openpif_core_signoff_0p4.plain.sdc
  set tmp ./constraints/plain_sdc_tmp.sdc
  # 先写临时名再 rename：LSF 抢占/重投时两个实例并发写同名文件会截断成 0 字节。
  # rename 必须带 exists 检查 + catch（实测 ss corner 曾因 tmp 不在而把整个 session 打挂）。
  if {[catch {write_sdc $tmp} e]} {
    puts "ERROR-PT: write_sdc failed: <$e>"
  } else {
    if {[file exists $tmp]} {
      if {[catch {file rename -force $tmp $pf} e2]} {
        puts "WARN-PT: rename plain failed (<$e2>), keep tmp"
        set pf $tmp
      }
    } else {
      puts "WARN-PT: write_sdc reported OK but $tmp missing"
    }
    if {[file exists $pf]} {
      set rt_ok 1
      puts "INFO-PT: plain SDC written: $pf size=[file size $pf]"
    }
  }
}

# ---- 适配层：把非 core_top 契约端口补上预算（仅验证用，不改签核 SDC）-------
if {$adapt eq "1" && [file exists ./adapt_l2_ports.tcl]} {
  source ./adapt_l2_ports.tcl
}

# ---- 报告 ----------------------------------------------------------------
if {[catch {redirect $rd/check_timing.rpt {check_timing -verbose}} e]} {
  puts "ERROR-PT: check_timing failed: $e"
}
if {[catch {redirect $rd/clock_groups.rpt {report_clock_groups}} e]} {
  # PT V-2023.12-SP5 无 report_clock_groups（CMD-005）⇒ 用 report_clock + 跨域时序证据代替
  puts "WARN-PT: report_clock_groups unavailable ($e) -> report_clock + cross-clock timing"
  catch {redirect $rd/clock_groups.rpt {report_clock}}
  catch {redirect -append $rd/clock_groups.rpt {
    report_timing -delay_type max -from [get_clocks clk] -to [get_clocks sys_clk] -max_paths 3 -path_type summary}}
  catch {redirect -append $rd/clock_groups.rpt {
    report_timing -delay_type max -from [get_clocks sys_clk] -to [get_clocks clk] -max_paths 3 -path_type summary}}
}
if {[catch {redirect $rd/exceptions.rpt {report_exceptions}} e]} {
  puts "WARN-PT: report_exceptions unavailable ($e) -> fallback"
  catch {redirect $rd/exceptions.rpt {report_false_path}}
  catch {redirect -append $rd/exceptions.rpt {report_multicycle_path}}
  catch {redirect -append $rd/exceptions.rpt {report_disable_timing}}
}
catch {redirect $rd/qor.rpt {report_qor}}
catch {redirect $rd/timing_max.rpt {report_timing -delay_type max -max_paths 10 -nworst 2 -path_type summary}}
catch {redirect $rd/timing_max_full.rpt {report_timing -delay_type max -max_paths 3}}
catch {redirect $rd/timing_min.rpt {report_timing -delay_type min -max_paths 10 -nworst 2 -path_type summary}}
catch {redirect $rd/drc.rpt {report_constraint -all_violators -max_transition -max_capacitance -max_fanout}}
catch {redirect $rd/coverage.rpt {report_analysis_coverage}}

# ---- 摘要：check_timing 的各个问题块计数 -----------------------------------
set fh [open $rd/check_timing.rpt r]
set txt [read $fh]
close $fh
set n_warn  [regexp -all -line {^Warning} $txt]
set n_uncon 0
if {[regexp {There are (\d+) ports with no clock-relative input delay} $txt -> n_uncon]} {}
set n_loop 0
if {[regexp {Checking 'loops'} $txt]} { set n_loop [regexp -all -line {^Warning.*loop} $txt] }
set ct_ok [expr {[regexp {check_timing succeeded} $txt] ? 1 : 0}]
set unexp_ok [expr {[regexp {Checking 'unconstrained_endpoints'\.\s*Information: Checking 'unexpandable_clocks'} $txt] ? 1 : 0}]
set qor_txt ""
if {[file exists $rd/qor.rpt]} {
  set fh [open $rd/qor.rpt r]; set qor_txt [read $fh]; close $fh
}
set wns_max "NA"; set wns_min "NA"
if {[regexp -line {slack\s+\(VIOLATED\)\s+(-?[0-9.]+)} $qor_txt -> s]} { set wns_max $s }
if {[catch {
  set wns_max [get_attribute [get_timing_paths -delay_type max -nworst 1] slack]
  set wns_min [get_attribute [get_timing_paths -delay_type min -nworst 1] slack]
} e]} { puts "WARN-PT: timing path slack query failed: $e" }

set fh [open $rd/summary.tsv w]
puts $fh "corner\t$corner"
puts $fh "top\t$top"
puts $fh "netlist\t$netlist"
puts $fh "libs\t[llength $libs]"
puts $fh "check_timing_warn_lines\t$n_warn"
puts $fh "check_timing_unconstrained_hits\t$n_uncon"
puts $fh "check_timing_loop_hits\t$n_loop"
puts $fh "check_timing_succeeded\t$ct_ok"
puts $fh "plain_sdc_written\t$rt_ok"
puts $fh "wns_max_ns\t$wns_max"
puts $fh "wns_min_ns\t$wns_min"
puts $fh "cells\t[sizeof_collection [get_cells -hier]]"
close $fh
puts "INFO-PT: done corner=$corner summary -> $rd/summary.tsv"
exit
