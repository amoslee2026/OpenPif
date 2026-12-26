# flat_block.tcl — 块级「打平口径」DC 注入脚本（TS-39 / I-258；W4 FlatSurvey 复用）
#
# 用法（作为 dc_synth.sh 的 --extra-tcl）：
#   IN_DELAY=0.03 OUT_DELAY=0.03 bash utils/dc_run.sh <Agent> -- \
#     env DC_BACKEND=stock BLK_MODE=compile RUN_TAG=<uniq> N=4 AGENT_TAG=<Agent> \
#     bash utils/dc_synth.sh --stage blocks --blocks "<dir>:<top>" --period 0.5 \
#          --extra-tcl utils/dc_flat/flat_block.tcl
#   只配 BLK_MODE=compile（本文件自己 compile 后 exit 接管流程）。
#
# 为什么需要它：`--stage blocks` 默认 `compile -map_effort medium -area_effort low`
# 且保留层次（`hdlin_enable_hier_map true`）⇒ 跨边界不做联合优化，DC 会把 `+`
# 映射成纹波加法器；那份数字不能判 0.5 ns（实测同一份 RTL 与 flat 综合差 3.6×，
# 见 reports/experiment/div-srt2-parallel-select-20261126.md §7）。本文件在 compile
# **之前**把层次全打平，再用 `compile_ultra` 全平优化 ⇒ 只用于「块级 flat QoR」
# 这一个口径，不能当 `--stage compile` 的顶层 QoR。
#
# clockless 块（agu / branch / decode …）：dc_synth.sh 只在存在 clk_i/clk/sys_clk_i
# 端口时才 create_clock；没有时钟时**所有路径无约束** ⇒ DC 只按面积映射（最小驱动、
# 纹波式拼串），得到的是**假数**。这里在无时钟时补一个**虚拟时钟**（io→io），
# period 从已生成的 ./dc.tcl 里抓（site launcher 会清环境，不能用 `$::env`）。
#
# 实例（2026-11-26，openpif_alu 同一份 RTL、同样 --period 0.34、同 flat 打平）：
#   无时钟口径（不补虚拟时钟）: 70 级 / 1.61 ns / 314 µm² → 会被误判成「离 0.5 ns 差 3 倍」
#   虚拟时钟口径（本脚本）    : 22 级 / 0.3373 ns / 601 µm² → 真实结论是「余量约 50 ps」
#   ⇒ **clockless 块不补虚拟时钟，levels 与 arrival 都不可比，禁止进任何 QoR 表。**
#
# 输出（远端 run/<wd>/report/）：qor / area / area_hier / timing / violators /
# timing_boundary（reg2reg）/ timing_io_in（端口→寄存器）/ timing_io_out（寄存器→端口），
# 以及一行诊断 `BOUND-SETS from=<N> to=<M>`、`INFO-FLAT: …`、`FLAT-DONE`。
# 判据口径：`qor.rpt` 的 Levels of Logic / Critical Path Length / Slack；
# `BOUND-SETS from=0 to=0` = clockless 块（io→io 口径，in/out 各 0.03、uncertainty 0.05
# ⇒ 可用 = period − 0.11）。

set_app_var hdlin_enable_hier_map false
set report_default_significant_digits 4

# ---- period：有 clock 用它，否则从 dc.tcl 抓烘焙值（generate 期已替换 $PERIOD）---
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

# ---- 口径自检（I-493，2026-11-29）：arrival 只在**目标周期**下可判 ----
# DC 只要还能满足约束就把 arrival 封在 period−uncertainty−setup（slack≈0）⇒ 同一份 RTL/同一 tcl，
# 0.4 ns 报 0.3266、0.5 ns 报 0.4406（+11 级 HA1 进位树）。凡 period ≠ 0.4 的报告，
# arrival/levels 不得进 ≤330 ps 判据表（Blk-05 的 csr flat 440 就是 0.5 档读数被当成 0.4 档）。
if {$flat_period ne "" && $flat_period > 0.401} {
  puts "WARN-PERIOD: period=$flat_period != 0.4（TS-47 目标档）；本报告不可用于 <=330 ps 判据"
}

set r2r_from [all_registers -clock_pins]
set r2r_to   [all_registers -data_pins]
puts "BOUND-SETS from=[sizeof_collection $r2r_from] to=[sizeof_collection $r2r_to]"
if {[catch {report_timing -max_paths 20 -nworst 3 -from $r2r_from -to $r2r_to \
    > report/timing_boundary.rpt} msg]} { puts "BOUND-ERR r2r: $msg" }
if {[catch {report_timing -max_paths 20 -nworst 3 -to $r2r_to \
    > report/timing_io_in.rpt} msg]} { puts "BOUND-ERR io_in: $msg" }
if {[catch {report_timing -max_paths 20 -nworst 3 -from $r2r_from \
    > report/timing_io_out.rpt} msg]} { puts "BOUND-ERR io_out: $msg" }

# 可选：按输入端口族各报一条最差路径。默认空；需要时在这里填，例如
#   set FAM_PORTS {alu_a_i alu_b_i alu_op_i}
# 会额外产出 report/t_<port>.rpt（判「某条通路是否还挂在最差路径上」很方便）。
set FAM_PORTS {}
foreach pfam $FAM_PORTS {
  if {[catch {report_timing -max_paths 5 -nworst 1 -from [get_ports -quiet ${pfam}*] \
      > report/t_${pfam}.rpt} msg]} { puts "FAM-ERR $pfam: $msg" }
}

puts "BOUNDARY-DONE has_boundary=flat"
puts "FLAT-DONE"
exit
