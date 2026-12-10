# sdc_check.tcl — ipflow SDC 完整性检查(early.tcl 轨道追加段;read_ddc 之后运行)。
# 生成方:ip_synth.sh(gen_analysis_tcl 烘焙 @OUT@/@PERIOD@/@SDC@;analysis 之外的
# stage 经 --extra-tcl 轨道由 dc_synth 在 compile 前 source——两者都不在此文件 exit,
# 末尾的 exit 属 analysis.tcl,本文件必须先于它跑完)。
# 输出:<@OUT@>/sdc_check.json + run.log 里的 SDCCHECK 行(远端侧由调用方归一)。
set _sc_dir "@OUT@"
# ---- 1. check_timing 各键计数 -------------------------------------------------
set _sc_noclock 0
set _sc_nouncon 0
set _sc_nopg 0
set _sc_nio 0
set _sc_ct_err 0
foreach _sc_k {no_clock clock_no_period data_check_no_clock unconstrained_endpoints
               no_path_groups} {
  set _sc_n 0
  if {[catch {set _sc_c [check_timing $_sc_k]} _e2]} {
    incr _sc_ct_err
    continue
  }
  foreach _sc_item $_sc_c {
    set _sc_n [expr $_sc_n + [sizeof_collection $_sc_item]]
  }
  switch $_sc_k {
    no_clock                 { set _sc_noclock $_sc_n }
    clock_no_period          { set _sc_nopg [expr $_sc_nopg + $_sc_n] }
    data_check_no_clock      { set _sc_nopg [expr $_sc_nopg + $_sc_n] }
    unconstrained_endpoints  { set _sc_nouncon $_sc_n }
    no_path_groups           { set _sc_nopg [expr $_sc_nopg + $_sc_n] }
  }
}
# no_path_group 兜底:check_timing 无此键且 report_path_groups 报空时补 1
if {[catch {report_path_groups} _e3]} {
  if {[string match "*no path group*" $_e3] || [string match "*empty*" $_e3]} {
    set _sc_nopg [expr $_sc_nopg + 1]
  }
}
# ---- 2. 无 IO delay 的输入端口计数 --------------------------------------------
if {![catch {all_inputs} _sc_allin]} {
  foreach _sc_p $_sc_allin {
    if {[sizeof_collection [get_attribute $_sc_p input_delay_from]] == 0} {
      incr _sc_nio
    }
  }
}
# ---- 3. JSON 输出(逐行拼接,避免 tcl 引号陷阱)---------------------------------
file mkdir [file dirname $_sc_dir]
set _sc_fh [open "$_sc_dir/sdc_check.json" w]
puts $_sc_fh "{"
puts $_sc_fh "  \"no_clock\": $_sc_noclock,"
puts $_sc_fh "  \"unconstrained_endpoints\": $_sc_nouncon,"
puts $_sc_fh "  \"no_io_delay\": $_sc_nio,"
puts $_sc_fh "  \"no_path_group\": $_sc_nopg,"
puts $_sc_fh "  \"check_timing_errors\": $_sc_ct_err,"
puts $_sc_fh "  \"period\": @PERIOD@,"
puts $_sc_fh "  \"sdc\": \"@SDC@\""
puts $_sc_fh "}"
close $_sc_fh
puts "SDCCHECK-DONE: no_clock=$_sc_noclock uncon=$_sc_nouncon io=$_sc_nio nopg=$_sc_nopg"