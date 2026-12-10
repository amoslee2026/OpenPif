# =============================================================================
# DEPRECATED（2026-12-08，约束评审 F8）：本文件是**死档**——全仓没有任何脚本/文档消费它
#   （`rg -n "utils/sdc"` 只命中这两个文件自身），且口径与签核本体冲突：
#   period 0.667 ns、IO 0.10 ns、无条件 clk/sys_clk 异步组、uncertainty 未拆 setup/hold。
#   单一事实源 = designs/sdc/openpif_core_signoff_0p4.sdc（AGENTS.md §7）；
#   装载方式见 synth/openpif_core_top/generate_sdc/openpif_core_top.sdc（转接层）。
# =============================================================================
# =============================================================================
# openpif_core_top.sdc — OPENPIF 全核时序约束（DC/PT 共用，唯一事实源）
#
# 目标：0.667 ns（1.5 GHz），uncertainty 0.05 ns。
# 口径：**首轮 QoR 探针 + 逻辑侧分析**；SRAM 为 dummy 黑盒（宏时序未建库），
#       任何 WNS/fmax 只代表“逻辑侧”。
#
# 与旧内联约束（utils/dc_synth.sh 生成的 dc.tcl）的差异 —— 这四条是本次补齐的：
#   1) `set_clock_groups -asynchronous`：core 有 clk_i 与 sys_clk_i 两个域，
#      sys_clk_i 经 `openpif_l2_top` 的 BUS_CLK_RATIO 异步 FIFO 跨入；
#      旧内联约束把两域当同步分析 ⇒ CDC 路径被 0-skew 约束（假违例/过约束）。
#   2) I/O delay：旧约束完全不设 ⇒ 顶层边界路径不被分析（偏乐观）。
#   3) 复位：旧写法 `set_false_path -from rst_n` 会把异步释放路径整段藏掉；
#      按旧设计（designs/openpif/constraints/openpif_exceptions.sdc §6.1）改为
#      `set_max_delay` 表达“释放沿 1 拍内传播”，保留可见性。
#   4) 多周期：**本设计不使用**。所有寄存器路径均为单周期语义（含总线握手：
#      ready/valid 是组合单拍）；若将来引入多周期（如慢速外设采样），必须在本文件
#      新增条目并写明依据；无条目的路径一律按单周期分析。
#
# 用法：`utils/dc_synth.sh --sdc utils/sdc/openpif_core_top.sdc`
#      （不给 --sdc 时沿用旧内联约束，保持历史数据可比）
# =============================================================================

set PERIOD 0.667
set UNCERTAINTY 0.05
# I/O 预算：占位 15% 周期（真实 AXI 时序需对端协议表；现用于让边界参与优化）
set IO_BUDGET 0.10

# ---- 时钟 ----
if {[llength [get_ports -quiet clk_i]] > 0} {
  create_clock -name clk -period $PERIOD -waveform [list 0 [expr {$PERIOD/2}]] [get_ports clk_i]
}
if {[llength [get_ports -quiet sys_clk_i]] > 0} {
  create_clock -name sys_clk -period $PERIOD -waveform [list 0 [expr {$PERIOD/2}]] [get_ports sys_clk_i]
}
if {[llength [get_clocks -quiet clk]] > 0 && [llength [get_clocks -quiet sys_clk]] > 0} {
  # 异步域：L2 的 BUS_CLK_RATIO 异步 FIFO 是唯一定义明确的跨域点
  set_clock_groups -asynchronous -group [get_clocks clk] -group [get_clocks sys_clk]
}
set_clock_uncertainty $UNCERTAINTY [all_clocks]

# ---- 复位：异步置位、同步释放（只约束释放沿 1 拍，不做 false_path）----
if {[llength [get_ports -quiet rst_n]] > 0} {
  set_max_delay $PERIOD -from [get_ports rst_n]
  # 同步器首级：async_reg 结构吸收 recovery/removal，不做常规 setup/hold
  set_false_path -to [get_cells -quiet -hier -filter "ref_name =~ *sync*reg*"]
}

# ---- I/O ----
set clk_ports [get_ports -quiet {clk_i sys_clk_i}]
set axi_ports [get_ports -quiet m_*]
set axi_in    [filter_collection $axi_ports "direction == in"]
set axi_out   [filter_collection $axi_ports "direction == out"]
set core_in   [remove_from_collection [remove_from_collection [all_inputs] $clk_ports] $axi_in]
set core_out  [remove_from_collection [all_outputs] $axi_out]
if {[llength $axi_in]  > 0} { set_input_delay  $IO_BUDGET -clock sys_clk $axi_in }
if {[llength $axi_out] > 0} { set_output_delay $IO_BUDGET -clock sys_clk $axi_out }
if {[llength $core_in]  > 0} { set_input_delay  $IO_BUDGET -clock clk $core_in }
if {[llength $core_out] > 0} { set_output_delay $IO_BUDGET -clock clk $core_out }
