# analysis.tcl — ip_synth analysis 阶段:对已有已映射 ddc 只做时序/面积分析(不改网表)。
# 生成方:ip_synth.sh(gen_analysis_tcl);占位符在生成期烘焙,不依赖运行时 env
# (site launcher 会清环境,$::env(...) 不可靠——与 dc_synth 同口径)。
# 轨道:dc_synth --stage link --early-tcl analysis.tcl --seed-ddc <ddc>
#   → seed ddc 被 rsync 到 run/<wd>/netlist/<top>.ddc,本脚本 read 之;
#   early 脚本按约定自行 exit,user.sdc / dc.tcl 后续段不再执行。
set _top @TOP@
set _ddc netlist/${_top}.ddc
if {![file exists $_ddc]} {
  puts "ERROR-ANA: missing $_ddc (run trial/signoff first, or point --seed-ddc at it)"
  exit 2
}
read_ddc $_ddc
current_design $_top
set_verification_top

# ---- 时钟(端口名随块而变,与 dc.tcl 同候选表)----
set _clk_port ""
foreach p {clk_i clk sys_clk_i} {
  if {[llength [get_ports -quiet $p]] > 0} { set _clk_port $p; break }
}
if {$_clk_port eq ""} {
  puts "WARNING-ANA: no clock port (clk_i/clk/sys_clk_i); timing report will be empty"
} else {
  create_clock -name clk -period @PERIOD@ [get_ports $_clk_port]
  set_clock_uncertainty -setup @UNC@        [all_clocks]
  set_clock_uncertainty -hold  @UNC_HOLD@   [all_clocks]
}
foreach p {clk sys_clk_i} {
  if {$_clk_port ne "" && $_clk_port ne $p && [llength [get_ports -quiet $p]] > 0} {
    create_clock -name clk_$p -period @PERIOD@ [get_ports $p]
    set_clock_uncertainty -setup @UNC@   [get_clocks clk_$p]
    set_clock_uncertainty -hold  @UNC_HOLD@[get_clocks clk_$p]
  }
}
# ---- IO 边界(与 dc.tcl 烘焙段同口径:min 独立)----
set _in @IO@
set _out @IO@
set _imin @IO_MIN@
if {[string is double -strict $_in]} {
  if {$_in > 0.0} {
    # TIM-111：排除全部时钟端口（含 secondary clock clk_sys_clk_i/vclk），避免假 I/O 路径
    set _clk_ports [get_ports -quiet {clk_i clk sys_clk_i clk_sys_clk_i vclk}]
    set _nci [all_inputs]
    if {[sizeof_collection $_clk_ports] > 0} {
      set _nci [remove_from_collection $_nci $_clk_ports]
    }
    set_input_delay  -clock clk -max $_in  $_nci
    set_input_delay  -clock clk -min $_imin $_nci
  }
}
if {[string is double -strict $_out]} {
  if {$_out > 0.0} {
    set_output_delay -clock clk -max $_out [all_outputs]
    set_output_delay -clock clk -min $_imin [all_outputs]
  }
}
catch {file mkdir report}
catch {report_timing -max_paths 20 -nworst 3 > report/timing.rpt}
catch {report_timing -delay_type min -max_paths 20 -nworst 3 > report/timing_min.rpt}
catch {report_area > report/area.rpt}
catch {report_area -hierarchy > report/area_hier.rpt}
catch {check_timing > report/check_timing.rpt}
catch {report_qor > report/qor.rpt}
puts "INFO-ANA: done top=$_top period=@PERIOD@"
exit