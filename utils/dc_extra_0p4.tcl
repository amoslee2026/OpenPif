# dc_extra_0p4.tcl — 2.5 GHz（period 0.4 ns）档的额外约束模板
# 用法：bash utils/dc_synth.sh ... --extra-tcl utils/dc_extra_0p4.tcl
#
# 重要事实（2026-12-01 远端节点 实测）：
#   `set_max_level` **不是 DC 命令**（dc_shell: Error: unknown command 'set_max_level' (CMD-005)）——
#   它是 Cadence Genus/RC 的命令。DC 里控逻辑级数只能"间接"：
#     1) 用更紧的 max_delay / 边界预算逼综合器少堆级数；
#     2) 用 max_fanout / max_transition 限制宽扇出与驱动；
#     3) 把 levels 当**综合后报告的判据**（超了再针对性 retiming / 加约束迭代）。
#   因此本文件不写 set_max_level（写了会打断 flow）。

# ---- 1) 边界与扇出/跳变（按 0.4 ns 档收紧）----
set_max_fanout 24 [current_design]
set_max_transition 0.04 [current_design]
set_max_capacitance 0.12 [current_design]

# ---- 2) 关键路径收紧：把 reg2reg 目标压到预算 0.33 ns ----
# 块级只有单时钟 clk，故用 set_max_delay 对"寄存器到寄存器"设 0.33（= 400 − 70 边界）。
# 注意：clk 端口名由 dc_synth.sh 的 create_clock 决定（clk_i / clk / sys_clk_i 之一）。
set _clk_ports [get_ports -quiet clk_i]
if {[sizeof_collection $_clk_ports] == 0} { set _clk_ports [get_ports -quiet clk] }
if {[sizeof_collection $_clk_ports] == 0} { set _clk_ports [get_ports -quiet sys_clk_i] }
if {[sizeof_collection $_clk_ports] > 0} {
  set _all_regs [all_registers -data_pins]
  if {[sizeof_collection $_all_regs] > 0} {
    set_max_delay 0.33 -from $_all_regs -to $_all_regs
    puts "EXTRA0P4: set_max_delay 0.33 reg2reg"
  }
}

# ---- 3) 关键范围：让综合器优先优化接近临界的路径 ----
set_critical_range 0.05 [current_design]

# ---- 4) 报告：levels 作为事后判据（不做约束）----
# compile 后由 dc_synth.sh 的 report_qor / report_timing 出 levels；
# 判据见 plan/ongoing/timing_budget_0p4.tsv 的 levels_max 列（主力 pillar = 20）。
puts "EXTRA0P4: fanout=24 transition=0.04 max_delay=0.33 critical_range=0.05（levels 仅报告判据）"
