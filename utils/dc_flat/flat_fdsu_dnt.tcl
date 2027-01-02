# flat_fdsu_dnt.tcl — 「打平 + FDSU dont_touch」块级口径（fpu_top 专用）
#
# 为什么需要第三个口径：
#   - `flat_block.tcl`（全打平 + compile_ultra）：`openpif_fpu_top` 会在 DW 除法/开方
#     核（`openpif_fdsu`）的 Ultra 映射上触发 DC 内部断言 `abx_Aig.c:927`，跑不完。
#   - `flat_hier_nofdsu.tcl`（保层次 + `-no_autoungroup`）：能跑完，但跨模块不做联合
#     优化 ⇒ 每个模块各自映射，`fpu_top` 的 0.4 ns 数字是**映射分配**的结果而非 RTL
#     深度（同一份 E7 128 位 CPA 在 fma 自己的 flat 块里 CPL 0.2999，在 hier 口径
#     0.3387，路径级数与门型完全同源）。按 `I-256`「hier 不作 QoR 判据」，这份数字
#     只能当上界。
#   - 本文件补上缺的那一格：**先给 FDSU 打 dont_touch，再全打平**，其余逻辑照常
#     `compile_ultra` 联合优化 ⇒ 既避开断言（div/sqrt 不参与映射），又保留跨模块优化。
#
# ✅ 2026-11-28 实测（`stEtop`，fpu_top @0.4）：**这条口径可用**。`set_dont_touch openpif_fdsu`
#   之后 `ungroup -all -flatten` 不会碰 FDSU 实例，其余逻辑照常联合优化，跑完全流程（≈18 min）。
#   结果：`Design WNS 0.0000 / TNS 0.0000 / Number of Violating Paths 0`，15 lv，
#   CPL 0.3395，面积 7910.2 µm²（对照：QoR/时序保层次口径 hier WNS −0.0181 → −0.0103，7682/7745 µm²）。
#   ⇒ 同一份 RTL，**打平**比**保层次**好 ~10~18 ps —— 与 `I-256`「hier 不作 QoR 判据」一致。
#   注意：dont_touch 下 FDSU 内部 DW div/sqrt 仍是 GTECH（未映射），high-fanout 阶段要处理
#   `u_fdsu/u_div_d/U_DIV/clk` 13285 load，耗时明显长于 hier 口径；FDSU 内部时序不在本数里
#   （与 hier 口径同）。要连 FDSU 一起判，需先把 div/sqrt 换成可映射实现（或黑盒化）。
#
# 与另外两个口径的关系（同 period / 同 IN_OUT_DELAY 时可横向比较）：
#   flat_block（无 dont_touch）  ⊃ abx_Aig 断言，fpu_top 不可用
#   flat_fdsu_dnt（本文件）      ⊃ 其余全部打平 + FDSU 原样保留
#   flat_hier_nofdsu             ⊃ 什么都 ungroun，最保守
#
# 用法：
#   bash utils/dc_run.sh <Agent> -- env DC_BACKEND=stock BLK_MODE=compile RUN_TAG=<uniq> \
#     N=4 AGENT_TAG=<Agent> IN_DELAY=0.03 OUT_DELAY=0.03 DC_RROOT=<abs 落盘根> \
#     bash utils/dc_synth.sh --stage blocks --blocks "fpu:openpif_fpu_top" \
#       --period 0.4 --extra-tcl utils/dc_flat/flat_fdsu_dnt.tcl

set_app_var hdlin_enable_hier_map false
set report_default_significant_digits 4

# ---- period：有 clock 用它，否则从 dc.tcl 抓烘焙值（generate 期已替换 $PERIOD）----
set flat_period ""
if {[llength [all_clocks]] > 0} {
  set flat_period [get_attribute [lindex [all_clocks] 0] period]
  puts "INFO-FLAT: existing clock period = $flat_period"
} elseif {[file exists ./dc.tcl]} {
  set fp [open ./dc.tcl r]
  set body [read $fp]
  close $fp
  if {[regexp {create_clock[^\n]*-period ([0-9.]+)} $body -> p]} { set flat_period $p }
  puts "INFO-FLAT: period parsed from ./dc.tcl = $flat_period"
}

# DW div/sqrt 核先锁死，再打平（ungroup 不会碰 dont_touch 的实例）
if {[llength [get_designs -quiet openpif_fdsu]] > 0} {
  set_dont_touch [get_designs openpif_fdsu]
  puts "INFO-FLAT: set_dont_touch openpif_fdsu (DW div/sqrt 核不参与映射)"
}

puts "INFO-FLAT: ungroup -all -flatten start"
if {[catch {ungroup -all -flatten} msg]} {
  puts "WARN-FLAT: ungroup failed: $msg"
} else {
  puts "INFO-FLAT: ungroup ok (designs now: [llength [get_designs -hierarchical]])"
}

if {[llength [all_clocks]] == 0} {
  if {$flat_period eq ""} {
    puts "ERROR-FLAT: clockless design and no period found (dc.tcl missing?); abort"
    exit 2
  }
  create_clock -name vclk -period $flat_period
  set_clock_uncertainty 0.05 [get_clocks vclk]
  set_input_delay  -clock vclk 0.03 [all_inputs]
  set_output_delay -clock vclk 0.03 [all_outputs]
  puts "INFO-FLAT: virtual clock period=$flat_period in/out=0.03 (io->io budget [expr {$flat_period - 0.11}])"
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
if {[catch {report_timing -max_paths 20 -nworst 3 -to $r2r_to \
    > report/timing_io_in.rpt} msg]} { puts "BOUND-ERR io_in: $msg" }
if {[catch {report_timing -max_paths 20 -nworst 3 -from $r2r_from \
    > report/timing_io_out.rpt} msg]} { puts "BOUND-ERR io_out: $msg" }

puts "BOUNDARY-DONE has_boundary=flat_fdsu_dnt"
puts "FLAT-DONE"
exit
