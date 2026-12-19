# =============================================================================
# dc_core_elab_check.tcl — 在 DC 里对 **RTL 全核** 做 elaborate + 签核 SDC 覆盖检查
#
# 目的：全核已映射网表尚不存在（SC-1-10 全核综合未出网表）时，用 RTL elaborate
#       （不 compile）证明签核 SDC 对 core_top **完整端口契约**可 source、
#       check_timing 无未约束端点/无未定义时钟。GTECH 阶段没有延迟，report_timing
#       只看结构（levels），不作为 QoR。
#
# 远端布局（run_dc_elab_check.sh 准备）：
#   src/rtl/**  src/utils/synth/**  src/logs/synth/sram_blackbox/**  src/filelist.f
#   designs/sdc/openpif_core_signoff_0p4.sdc   corners/n6_corners.tcl
# 用法： dc_shell -f dc_core_elab_check.tcl   （env: SDC_CORNER）
# =============================================================================

set corner [expr {[info exists env(SDC_CORNER)] ? $env(SDC_CORNER) : "tt"}]
set rd "./report/$corner"
file mkdir $rd
set_app_var sh_enable_page_mode false
set_app_var hdlin_enable_hier_map true
set_app_var timing_enable_multiple_clocks_per_reg true

source ./corners/n6_corners.tcl
set libs [n6_corner_libs $corner]
set target_library $libs
set link_library   [concat "*" $libs]
define_design_lib WORK -path ./WORK

foreach d {src src/rtl src/utils/synth src/logs/synth/sram_blackbox} {
  lappend search_path $d
}

set files {}
set fh [open src/filelist.f r]
while {[gets $fh line] >= 0} {
  set line [string trim $line]
  if {$line ne "" && [string index $line 0] ne "#"} { lappend files $line }
}
close $fh
puts "INFO-DC: filelist entries=[llength $files] corner=$corner"

set nfail 0
foreach f $files {
  if {[catch {analyze -format sverilog "src/$f"} e]} {
    incr nfail
    puts "ERROR-DC: analyze failed: src/$f :: $e"
    if {$nfail > 5} { puts "ERROR-DC: too many analyze failures, abort"; exit 3 }
  }
}
if {$nfail > 0} { puts "ERROR-DC: analyze failures=$nfail"; exit 3 }

if {[catch {elaborate openpif_core_top} e]} {
  puts "ERROR-DC: elaborate failed: $e"; exit 4
}
current_design openpif_core_top
if {[catch {link} e]} { puts "ERROR-DC: link failed: $e"; exit 5 }
puts "INFO-DC: elaborated core_top cells=[sizeof_collection [get_cells -hier]]"

# ---- 签核 SDC ------------------------------------------------------------
if {[catch {source ./constraints/openpif_core_signoff_0p4.sdc} e]} {
  puts "ERROR-DC: SDC source failed: $e"; exit 6
}

# ---- 生成"纯 SDC"副本并验证 read_sdc 路径 --------------------------------
# 背景：PT/DC 的 read_sdc 用受限 SDC 解释器，不提供 get_object_name/current_design/
# foreach_in_collection 等 db 访问命令 ⇒ 参数化源文件只能 `source`。
# 标准做法：source 之后用 write_sdc 派生一份展开后的纯 SDC，供只吃 read_sdc 的流程使用。
set lean [expr {[info exists env(SDC_LEAN)] ? $env(SDC_LEAN) : "0"}]
set plain "$rd/openpif_core_signoff_0p4.plain.sdc"
set wr_ok 0 ; set rs_ok 0
if {$lean eq "1"} {
  puts "INFO-DC: LEAN mode -> skip write_sdc/read_sdc + 慢报告（只做 check_timing/clock/exceptions）"
} else {
if {[catch {write_sdc $plain} e]} {
  puts "WARN-DC: write_sdc failed: $e"
}
if {[file exists $plain]} {
  set wr_ok 1
  puts "INFO-DC: plain SDC written: $plain"
  if {[llength [info commands remove_sdc]] == 0} {
    # DC 无 remove_sdc 时不在本会话重读（会重复约束、污染 check_timing）；
    # read_sdc 路径已由 PT 两阶段流程验证（utils/sta/pt_read_sdc_check.tcl）。
    puts "INFO-DC: remove_sdc unavailable -> skip in-session read_sdc (PT 2-phase covers it)"
  } else {
    remove_sdc
    if {[catch {read_sdc $plain} e]} {
      puts "ERROR-DC: read_sdc(plain) failed: $e"
    } else {
      set rs_ok 1
      puts "INFO-DC: read_sdc(plain) OK"
    }
    catch {redirect $rd/check_timing_read_sdc.rpt {check_timing}}
  }
}
}

# ---- 检查 ----------------------------------------------------------------
# 注：DC 的 check_timing 不支持 -verbose（CMD-010，那是 PT 的选项）。
catch {redirect $rd/check_timing.rpt {check_timing}}
if {$lean eq "1"} {
  puts "INFO-DC: LEAN: skip check_design (110k 行) / report_port / area / timing"
} else {
catch {redirect $rd/check_design.rpt {check_design}}
catch {redirect $rd/timing.rpt {report_timing -max_paths 5 -path_type summary}}
catch {redirect $rd/area.rpt {report_area}}
}
catch {redirect $rd/clocks.rpt {report_clock}}
catch {redirect $rd/exceptions_fp.rpt {report_false_path}}
catch {redirect $rd/exceptions_mcp.rpt {report_multicycle_path}}
if {[info exists ::sdc_port_uncovered_n]} {
  puts "INFO-DC: PORT-COVERAGE uncovered=$::sdc_port_uncovered_n in=$::sdc_port_in_n out=$::sdc_port_out_n"
} else {
  set ::sdc_port_uncovered_n -1
}

set fh [open $rd/check_timing.rpt r]
set txt [read $fh]; close $fh
set n_uncon [regexp -all -line {^\s*unconstrained} $txt]
set n_loop [regexp -all -nocase {loop} $txt]

set fh [open $rd/summary.tsv w]
puts $fh "corner\t$corner"
puts $fh "design\topenpif_core_top"
puts $fh "stage\telaborate (no compile; GTECH)"
puts $fh "cells\t[sizeof_collection [get_cells -hier]]"
puts $fh "clocks\t[get_object_name [all_clocks]]"
puts $fh "check_timing_unconstrained_lines\t$n_uncon"
puts $fh "check_timing_loop_hits\t$n_loop"
puts $fh "port_coverage_uncovered\t$::sdc_port_uncovered_n"
puts $fh "plain_sdc_written\t$wr_ok"
puts $fh "plain_sdc_read_sdc_ok\t$rs_ok"
close $fh
puts "INFO-DC: done -> $rd/summary.tsv"
exit
