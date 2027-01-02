# =============================================================================
# DEPRECATED（2026-12-08，约束评审 F8）：本文件是**死档**——全仓没有任何脚本/文档消费它
#   （`rg -n "utils/sdc"` 只命中这两个文件自身），且口径与签核本体冲突：
#   period 0.667 ns、IO 0.10 ns、无条件 clk/sys_clk 异步组、uncertainty 未拆 setup/hold。
#   单一事实源 = designs/sdc/openpif_core_signoff_0p4.sdc（AGENTS.md §7）；
#   装载方式见 synth/openpif_core_top/generate_sdc/openpif_core_top.sdc（转接层）。
# =============================================================================
# =============================================================================
# openpif_exceptions.sdc — 追加式例外约束（配合 utils/dc_synth.sh --extra-tcl）
#
# 为什么追加而不是替换：`dc_synth.sh` 在 tcl 里已建时钟（clk / clk_sys_clk_i），
# DC 不允许同名重复 create_clock；这里只**补**旧内联约束缺的三类：
#   1) set_clock_groups -asynchronous（clk 与 sys_clk 是异步域，L2 BUS_CLK_RATIO
#      异步 FIFO 是唯一定义明确的跨域点）；
#   2) I/O delay（旧约束完全不设 => 顶层边界路径不被分析）；
#   3) 复位释放：旧的 set_false_path -from rst_n 已存在（无法回退），此处补
#      set_max_delay 作为可见性对照（若两者并存，SDC 优先级 false_path 更高，
#      因此这条只作记录；真正去掉 false_path 需改用 utils/sdc/openpif_core_top.sdc）。
#
# 多周期：本设计不使用（全部单周期语义）。新增任何 multicycle 必须写明依据。
# =============================================================================

set IO_BUDGET 0.10

# ---- 1) 异步时钟组 ----
# 内联约束的第二个时钟名是 `clk_sys_clk_i`（create_clock -name clk_$p）。
if {[llength [get_clocks -quiet clk]] > 0 && [llength [get_clocks -quiet clk_sys_clk_i]] > 0} {
  set_clock_groups -asynchronous -group [get_clocks clk] -group [get_clocks clk_sys_clk_i]
  puts "INFO-SDC: clock_groups clk <-> clk_sys_clk_i set asynchronous"
} elseif {[llength [get_clocks -quiet clk]] > 0 && [llength [get_clocks -quiet sys_clk]] > 0} {
  set_clock_groups -asynchronous -group [get_clocks clk] -group [get_clocks sys_clk]
  puts "INFO-SDC: clock_groups clk <-> sys_clk set asynchronous"
} else {
  puts "INFO-SDC: single clock domain, no clock_groups needed"
}

# ---- 2) I/O 预算（占位 15% 周期）----
set clk_ports [get_ports -quiet {clk_i sys_clk_i clk}]
set axi_ports [get_ports -quiet m_*]
set axi_in    [filter_collection $axi_ports "direction == in"]
set axi_out   [filter_collection $axi_ports "direction == out"]
set core_in   [remove_from_collection [remove_from_collection [all_inputs] $clk_ports] $axi_in]
set core_out  [remove_from_collection [all_outputs] $axi_out]
# 注意：`[lindex [all_clocks] 0]` 拿到的是集合串（"clk clk_sys_clk_i"），
# 双时钟设计上会报 CMD-036（-clock 需要 1 个对象）。必须先转成名字再取。
set _clk0 [lindex [get_object_name [all_clocks]] 0]
if {[llength $axi_in]  > 0} { set_input_delay  $IO_BUDGET -clock $_clk0 $axi_in  }
if {[llength $axi_out] > 0} { set_output_delay $IO_BUDGET -clock $_clk0 $axi_out }
if {[llength $core_in]  > 0} { set_input_delay  $IO_BUDGET -clock $_clk0 $core_in }
if {[llength $core_out] > 0} { set_output_delay $IO_BUDGET -clock $_clk0 $core_out }
puts "INFO-SDC: io budget $IO_BUDGET applied"
