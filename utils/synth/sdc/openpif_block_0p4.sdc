# =============================================================================
# openpif_block_0p4.sdc — OPENPIF 块级 2.5 GHz（period 0.400 ns）通用约束
#
# 用途：给 `utils/dc_synth.sh --stage blocks` 的**块级**综合提供一份真正的 SDC，
#       替换 dc.tcl 里内联的四行极简约束（create_clock + 一刀切 unc 0.05 + rst false path）。
# 加载：由 `dc_synth.sh --sdc <file>`（compile 之前 source）加载；也可用
#       `--extra-tcl utils/synth/sdc/openpif_block_0p4.sdc`（旧注入点，等效）。
#       通用档先 source，随后按需 source 同名块覆盖 `utils/synth/sdc/<block>_0p4.sdc`。
#
# 三条硬规矩（本文件遵守）：
#   1. 每段约束都写"依据"。没有依据的一律不写（宁可缺省）。
#   2. 不重复 create_clock：dc.tcl 已在 clk_i/clk/sys_clk_i 上建了名为 `clk` 的时钟；
#      这里只在**完全没有时钟**的块（纯组合块，如 openpif_st_fwd）建一个虚拟时钟。
#      clock 属性如需改，用 -add 或在"覆盖段"里改并注明顺序依赖。
#   3. 不用 set_max_delay 当级数约束（2026-12-01 实测：0.33 只值 −10 ps，代价 +3.7% cells）；
#      不用 false_path/multicycle 掩盖真 critical（见 §6、§7 的判据）。
#
# 预算来源（唯一来源，不臆造）：
#   * period 400 ps / reg2reg ≤330 ps / in+out ≤70 ps  → plan/ongoing/timing_budget_0p4.tsv
#     该表每行还有 in_delay_ps=30 / out_delay_ps=40（块级统一口径）。
#   * 端口级语义（单时钟、无跨时钟域、复位异步置位同步释放） → spec/design/microarch/interface.md §1
#   * 每级组合预算 / 流水划分 → spec/design/microarch/interface.md §6
#   * 0.4 ns 档 io 口径历史实测 → reports/experiment/flat_io_table_20261127.md
#     （in/out 各 0.03 时 bpu io 0.4863/−0.1663、mmu 0.5229/−0.2029）
# =============================================================================

# ---- 0. 旋钮（可被调用方/块覆盖文件在 source 之前覆盖）----------------------
# 单位统一 ns。默认值 = plan/ongoing/timing_budget_0p4.tsv 的块级口径。
if {![info exists sdc_period]}      { set sdc_period 0.400 }
# I/O 预算：优先**继承 dc.tcl 已烘焙的值**（in_delay/out_delay 由 dc_synth.sh 在生成期
# 写入，默认 IN/OUT_DELAY=0.02；调用方改 env 即改这里），否则退回 R1 的块级口径 30/40。
# 为什么继承：否则本文件的缺省会把调用方显式给的 IN_DELAY 覆盖掉，同一份报告里出现
# 两套 io 预算（2026-12-08 前的实际风险）。
# 注意 0 是**合法口径**（reg2reg-only 实验：dc_synth.sh 明确要求 `IN_DELAY=0 OUT_DELAY=0`），
# 不能被当成"未设置"而回退 30/40 —— 旧写法的 `$in_delay > 0.0` 就把 0 丢掉了。
if {![info exists sdc_in_delay]} {
  if {[info exists in_delay] && [string is double -strict $in_delay]} {
    set sdc_in_delay $in_delay
  } else { set sdc_in_delay 0.030 }
}
if {![info exists sdc_out_delay]} {
  if {[info exists out_delay] && [string is double -strict $out_delay]} {
    set sdc_out_delay $out_delay
  } else { set sdc_out_delay 0.040 }
}
# uncertainty 分拆（§2）。总和默认 50 ps setup，与 dc.tcl 内联的一刀切 0.05 同值
# ⇒ A/B 时 setup 口径不变，差异才能干净归因到 IO/false_path/规则约束。
if {![info exists sdc_unc_jitter]}  { set sdc_unc_jitter 0.015 }
if {![info exists sdc_unc_skew]}    { set sdc_unc_skew   0.025 }
if {![info exists sdc_unc_ocv]}     { set sdc_unc_ocv    0.010 }
if {![info exists sdc_unc_hold]}    { set sdc_unc_hold   0.030 }
# 总线时钟比（与 designs/sdc/openpif_core_signoff_0p4.sdc §0 同名同义）。
#   1 = 旁路模式（同源同相）：两域必须**互相计时**，不得设 asynchronous 组；
#   >1 = 整数比 + 异步 FIFO：跨域指针采样不能用周期判据 ⇒ 设 asynchronous 组。
#   ⚠ dc_synth 的 dc.tcl 用同一个 $PERIOD 建 sys_clk（`clk_sys_clk_i`）；ratio>1 时
#     周期不对，必须由 --extra-tcl 重写该时钟（本文件只负责 clock group 的判定）。
if {![info exists sdc_bus_ratio]}   { set sdc_bus_ratio   1 }
if {![info exists sdc_unc_inter]}   { set sdc_unc_inter   0.010 }
# 边界驱动/负载（2026-12-08 补）。见 signoff 文件 §5.13 的同名说明：
#   只有 delay 没有 transition/load 时，边界路径被系统性低估（输入理想沿、输出零负载）。
if {![info exists sdc_in_trans]}    { set sdc_in_trans   [expr {$sdc_period * 0.125}] }
if {![info exists sdc_out_load]}    { set sdc_out_load   0.010 }
if {![info exists sdc_in_cell]}     { set sdc_in_cell    "auto" }
if {![info exists sdc_sram_dont_touch]} { set sdc_sram_dont_touch 1 }
# 设计规则旋钮（§7）。0 = 不施加（只留库自带规则），便于 A/B 拆因。
if {![info exists sdc_max_transition]} { set sdc_max_transition 0.060 }
if {![info exists sdc_max_fanout]}     { set sdc_max_fanout     24 }
if {![info exists sdc_max_cap]}        { set sdc_max_cap        0.100 }
if {![info exists sdc_critical_range]} { set sdc_critical_range 0.030 }
# false path 类别开关（§6）。关掉某一类 = 该类回到"被计时"，用于证明它是否真 critical。
if {![info exists sdc_fp_reset]}   { set sdc_fp_reset   1 }
if {![info exists sdc_fp_config]}  { set sdc_fp_config  1 }
if {![info exists sdc_fp_debug]}   { set sdc_fp_debug   1 }
# multicycle 默认全关：本 SDC 覆盖的块（bpu/rename/st_fwd 等）没有语义允许的 MCP（§6.3）。
if {![info exists sdc_mcp_enable]} { set sdc_mcp_enable  0 }

set sdc_design [get_object_name [current_design]]
puts "INFO-SDC: openpif_block_0p4.sdc design=$sdc_design period=$sdc_period in=$sdc_in_delay out=$sdc_out_delay"

# 端口分类（按 spec/design/microarch/interface.md 的命名约定 `*_i`/`*_o`）。
set sdc_clk_names {clk_i clk sys_clk_i clk_sys_clk_i vclk}
# 复位：`rst_n` 异步置位、同步释放（interface.md §1）。
# 2026-12-08 修：块级 RTL 的复位端口名不止 `rst_n`——l2 是 `rst_n_i`（`rtl/l2/openpif_l2_top.sv:40`），
# 旧清单只列 `rst_n/rst_ni/reset_n/reset_ni` ⇒ l2 的 false_path **根本没生效**（recovery/removal
# 会留在报告里）。这里补 `rst_n_i/rst_n_in/rst_n_*`，并用 `*_rst_n` 收住 lsu 一类的反向命名。
set sdc_rst_pats {rst_n rst_ni reset_n reset_n_i reset_ni rst_n_* *_rst_n}
# 静态配置（§6.1 逐条给理由）：BPU 的模式位/无效化位，只由 CSR 在软件串行点改写。
set sdc_cfg_pats {
  i_mhcr_* i_mcor_* i_cfg_* cfg_*_i
}
# 可观测/调试（§6.2 逐条给理由）：性能计数器与调试打包总线，不进功能关键环。
set sdc_dbg_out_pats {o_dbg* o_pmu_evt* o_pmu* pmu_evt_o* pmu_* dbg_*_o*}
set sdc_dbg_in_pats  {i_dbg_* i_dm_* dm_*_i}

# ---- 1. 时钟 ----------------------------------------------------------------
# 复用 dc.tcl 已建的时钟；只有"一个时钟都没有"的纯组合块才建虚拟时钟
# （虚拟时钟只用于给 set_input_delay/set_output_delay 提供参考边沿，不驱动任何端口）。
# ⚠ collection 不能用 llength 数个数（llength 只数"字符串里的词"，collection 是一个句柄
# ⇒ 恒为 1）。2026-12-08 修：这处 bug 让 §3 的「多时钟」分支永远不成立（l2 的两域被当成
# 单时钟，`m_*` 输出也没重锚到总线时钟）。
if {[sizeof_collection [all_clocks]] == 0} {
  set _sdc_cp ""
  foreach _p {clk_i clk sys_clk_i} {
    if {[llength [get_ports -quiet $_p]] > 0} { set _sdc_cp $_p; break }
  }
  if {$_sdc_cp ne ""} {
    create_clock -name clk -period $sdc_period [get_ports $_sdc_cp]
    puts "INFO-SDC: no clock existed -> create_clock clk on $_sdc_cp ($sdc_period ns)"
    foreach _p {clk sys_clk_i} {
      if {$_p ne $_sdc_cp && [llength [get_ports -quiet $_p]] > 0} {
        set _sp [expr {$sdc_period * $sdc_bus_ratio}]
        create_clock -name clk_$_p -period $_sp [get_ports $_p]
        puts "INFO-SDC: create_clock clk_$_p on $_p ($_sp ns, ratio=$sdc_bus_ratio)"
      }
    }
  } else {
    create_clock -name vclk -period $sdc_period
    puts "INFO-SDC: no clock port in design -> virtual clock vclk ($sdc_period ns) for I/O budgeting"
  }
}
# 主时钟 = 名为 clk 的那个；否则取第一个。
set sdc_clk [get_clocks -quiet clk]
if {[sizeof_collection $sdc_clk] == 0} { set sdc_clk [index_collection [all_clocks] 0] }
set sdc_clk_name [get_object_name $sdc_clk]
if {![catch {set sdc_actual_period [get_attribute [get_clocks $sdc_clk_name] period]} _e]} {
  puts "INFO-SDC: primary clock=$sdc_clk_name period=$sdc_actual_period ns (baked by dc.tcl --period)"
} else {
  puts "INFO-SDC: primary clock=$sdc_clk_name (period query failed: $_e)"
}

# ---- 2. uncertainty 分拆（setup / hold × jitter / skew / OCV）---------------
# 依据（逐项，标注推定/引用）：
#   jitter 15 ps  = 3.75% UI。仓内没有 PLL/时钟源 spec（UNKNOWN）⇒ 按 2.5 GHz 高性能核
#                   常见 2–5% 取中上界；此值若日后拿到 PLL 手册须替换。
#   skew   25 ps  = pre-CTS 预估插入延迟差。timing_playbook.md 的 0.5 ns 档用
#                   uncertainty 50 ps（其中 skew ≈20–25），skew 不随 period 缩放 ⇒ 沿用。
#   OCV    10 ps  = 2.5% × 400 ps 的 on-chip variation 余量；本 SDC 不设 set_timing_derate，
#                   避免与 uncertainty 重复计入。
#   setup 合计 50 ps = 与 dc.tcl 内联 `set_clock_uncertainty 0.05 [all_clocks]` 同值
#                   ⇒ A/B 的 setup 口径不变（差异只来自 IO/false_path/规则约束）。
#   hold   30 ps  = skew 20 + jitter 5 + OCV 5；默认 0.05 的 hold 对 0.4 ns 块级过保守
#                   （hold 由短路径决定，与 period 无关）。
set sdc_unc_setup [expr {$sdc_unc_jitter + $sdc_unc_skew + $sdc_unc_ocv}]
if {$sdc_unc_setup > 0.0} {
  set_clock_uncertainty -setup $sdc_unc_setup [all_clocks]
}
if {$sdc_unc_hold > 0.0} {
  set_clock_uncertainty -hold $sdc_unc_hold [all_clocks]
}
puts "INFO-SDC: uncertainty setup=$sdc_unc_setup (jitter $sdc_unc_jitter + skew $sdc_unc_skew + ocv $sdc_unc_ocv) hold=$sdc_unc_hold"

# ---- 3. 异步时钟域 ----------------------------------------------------------
# 依据：interface.md §1「单时钟 clk；总线时钟比在 rtl/bus/** 内处理，core 内部不跨时钟域」，
#   以及 l2_bus.md §9.4 / bus_cdc.sv：SYS:CPU = 1:N 的整数比，N=1 时整桥 **generate 旁路**
#   （同源同相），N>1 才是五通道 gray 指针异步 FIFO。
# ⇒ 判定分两层（2026-12-08 修：旧版只要看到 >1 个时钟就设 -asynchronous，把 l2 块在
#    RATIO=1 下真实的 clk↔sys_clk 直连路径从时序分析里**删掉**了，与 signoff 文件矛盾）：
#   * 只有一个时钟：不适用；
#   * 多个时钟 + sdc_bus_ratio==1：**不设** clock groups，两域互相计时，残余 pad/树 skew
#     用 inter-clock uncertainty（sdc_unc_inter）承担；
#   * 多个时钟 + sdc_bus_ratio>1：设 -asynchronous（FIFO 指针采样不由周期判据决定）。
set sdc_nclk [sizeof_collection [all_clocks]]
if {$sdc_nclk <= 1} {
  puts "INFO-SDC: single-clock block ($sdc_clk_name) -> set_clock_groups NOT APPLICABLE"
} elseif {$sdc_bus_ratio == 1} {
  set _others {}
  foreach_in_collection _c [all_clocks] {
    set _n [get_object_name $_c]
    if {$sdc_unc_inter > 0.0} {
      if {$_n ne $sdc_clk_name} {
        catch {set_clock_uncertainty -setup $sdc_unc_inter -from [get_clocks $sdc_clk_name] -to [get_clocks $_n]}
        catch {set_clock_uncertainty -hold  $sdc_unc_inter -from [get_clocks $sdc_clk_name] -to [get_clocks $_n]}
        catch {set_clock_uncertainty -setup $sdc_unc_inter -from [get_clocks $_n] -to [get_clocks $sdc_clk_name]}
        catch {set_clock_uncertainty -hold  $sdc_unc_inter -from [get_clocks $_n] -to [get_clocks $sdc_clk_name]}
      }
    }
    lappend _others $_n
  }
  puts "INFO-SDC: $sdc_nclk clocks, BUS_RATIO=1 (bypass, same-source) -> NO clock groups; inter-clock uncertainty=$sdc_unc_inter ns; clocks=[join $_others ,]"
} else {
  set _groups {}
  foreach_in_collection _c [all_clocks] { lappend _groups -group [get_clocks [get_object_name $_c]] }
  if {[catch {eval set_clock_groups -asynchronous -name sdc_async $_groups} _e]} {
    puts "WARN-SDC: set_clock_groups failed: $_e"
  } else {
    puts "INFO-SDC: set_clock_groups -asynchronous over $sdc_nclk clocks (BUS_RATIO=$sdc_bus_ratio > 1: gray-pointer async FIFO)"
  }
}

# ---- 4. I/O 边界预算（按接口分类，而非全 0）---------------------------------
# 分类依据：
#   data    : 与相邻块的真实 uop/数据/握手（每拍变化） ⇒ in 30 ps / out 40 ps
#             （plan/ongoing/timing_budget_0p4.tsv 的块级统一口径；70 ps 之和 ≤ 表规定的 in+out 预算）
#   config  : 准静态模式位，与配置无关的组合逻辑不该为它让路（§6.1）
#   debug   : 观测/计数器（§6.2）
#   reset   : 异步复位（§6 首条）
# 未分类端口默认按 data 计时——**不允许**存在"既没延迟也没 false path"的裸端口，
# 那会让块级 CPL 变乐观（flat_io_table_20261127.md 记录的 io 盲区正是这么产生的）。
proc sdc_collect_ports {pats} {
  set _out {}
  foreach _p $pats {
    set _c [get_ports -quiet $_p]
    if {[sizeof_collection $_c] > 0} { set _out [add_to_collection $_out $_c] }
  }
  return $_out
}

set _all_in  [all_inputs]
set _all_out [all_outputs]
set _clk_in  [get_ports -quiet $sdc_clk_names]
set _rst_in  [sdc_collect_ports $sdc_rst_pats]
set _cfg_in  [sdc_collect_ports $sdc_cfg_pats]
set _dbg_in  [sdc_collect_ports $sdc_dbg_in_pats]
set _dbg_out [sdc_collect_ports $sdc_dbg_out_pats]

set _data_in [remove_from_collection $_all_in [add_to_collection [add_to_collection $_clk_in $_rst_in] [add_to_collection $_cfg_in $_dbg_in]]]
set _data_out [remove_from_collection $_all_out $_dbg_out]

# 4.1 数据输入/输出（max = 预算；min 单独给 = 1.25% period 的最早到达，见 signoff §0）
#   2026-12-08 修：旧版用 `set_input_delay -clock X 0.03`（没 -max/-min）⇒ **max 与 min 同时**
#   被设成 30/40 ps。min 越大 hold 越紧，等于凭空给 IO 加了一条 hold 约束；这里拆开。
if {![info exists sdc_in_delay_min]}  { set sdc_in_delay_min  [expr {$sdc_period * 0.0125}] }
if {![info exists sdc_out_delay_min]} { set sdc_out_delay_min [expr {$sdc_period * 0.0125}] }
if {$sdc_in_delay > 0.0 && [sizeof_collection $_data_in] > 0} {
  set_input_delay  -clock $sdc_clk_name -max $sdc_in_delay     $_data_in
  set_input_delay  -clock $sdc_clk_name -min $sdc_in_delay_min $_data_in
}
if {$sdc_out_delay > 0.0 && [sizeof_collection $_data_out] > 0} {
  set_output_delay -clock $sdc_clk_name -max $sdc_out_delay     $_data_out
  set_output_delay -clock $sdc_clk_name -min $sdc_out_delay_min $_data_out
}
# 4.1b 边界驱动/负载（checklist：delay 之外的 transition/load/driving cell）
#   与 signoff §5.13 同一实现：库已 bind ⇒ 用 N6 BUFFD4 作驱动源；否则 transition 近似。
#   时钟端口排除（与 §2 的 set_clock_transition 冲突）。
set _sdc_data_in_all [remove_from_collection [all_inputs] $_clk_in]
set _sdc_drv "none"
if {$sdc_in_cell ne "none" && [sizeof_collection $_sdc_data_in_all] > 0} {
  set _sdc_cands {}
  if {$sdc_in_cell eq "auto"} {
    set _sdc_cands {BUFFD4BWP240H8P57CPDSVT BUFFD2BWP240H8P57CPDSVT BUFFD1BWP240H8P57CPDSVT}
  } else {
    set _sdc_cands [list $sdc_in_cell]
  }
  foreach _c $_sdc_cands {
    if {[sizeof_collection [get_lib_cells -quiet "*/$_c"]] == 0} { continue }
    if {[catch {set_driving_cell -lib_cell $_c -pin Z $_sdc_data_in_all} _e]} {
      puts "WARN-SDC: set_driving_cell $_c failed: $_e"; continue
    }
    set _sdc_drv $_c
    break
  }
}
if {$_sdc_drv eq "none" && $sdc_in_trans > 0.0 && [sizeof_collection $_sdc_data_in_all] > 0} {
  set_input_transition $sdc_in_trans $_sdc_data_in_all
}
if {$sdc_out_load > 0.0 && [sizeof_collection $_all_out] > 0} {
  set_load $sdc_out_load $_all_out
}
puts "INFO-SDC: boundary drive: cell=$_sdc_drv in_trans=$sdc_in_trans out_load=$sdc_out_load"
# 4.2 被 false_path 掉的三类也各给一次**显式**延迟（可读性 + 关掉 false path 做对照实验时
#     它们仍然有预算而不是 0）。reset 给 0（异步，不参与周期预算）。
if {[sizeof_collection $_cfg_in] > 0}  {
  set_input_delay  -clock $sdc_clk_name -max $sdc_in_delay     $_cfg_in
  set_input_delay  -clock $sdc_clk_name -min $sdc_in_delay_min $_cfg_in
}
if {[sizeof_collection $_dbg_in] > 0}  {
  set_input_delay  -clock $sdc_clk_name -max $sdc_in_delay     $_dbg_in
  set_input_delay  -clock $sdc_clk_name -min $sdc_in_delay_min $_dbg_in
}
if {[sizeof_collection $_dbg_out] > 0} {
  set_output_delay -clock $sdc_clk_name -max $sdc_out_delay     $_dbg_out
  set_output_delay -clock $sdc_clk_name -min $sdc_out_delay_min $_dbg_out
}
if {[sizeof_collection $_rst_in] > 0}  { set_input_delay  -clock $sdc_clk_name -max 0.0 $_rst_in }

puts "INFO-SDC: IO data in=[sizeof_collection $_data_in] out=[sizeof_collection $_data_out] (in=$sdc_in_delay out=$sdc_out_delay); cfg_in=[sizeof_collection $_cfg_in] dbg_in=[sizeof_collection $_dbg_in] dbg_out=[sizeof_collection $_dbg_out] rst=[sizeof_collection $_rst_in]"

# 4.3 多时钟块的总线侧端口：按端口前缀归类到总线时钟（l2/bus 才命中）
if {$sdc_nclk > 1} {
  set _bus_clk {}
  foreach_in_collection _c [all_clocks] {
    if {[regexp {sys|bus} [get_object_name $_c]]} { set _bus_clk $_c; break }
  }
  if {[sizeof_collection $_bus_clk] > 0} {
    set _bus_out [sdc_collect_ports {m_* llp_* dcp_*}]
    if {[sizeof_collection $_bus_out] > 0} {
      # 只保留"既在总线端口集合、又是输出"的那些：_bus_out ∩ _data_out。
      # 2026-12-08 修：旧写法 `_bus_only = _bus_out − (_data_out − _bus_out)` 在集合代数上
      # **等于 _bus_out 本身**（差集里不含 _bus_out 的元素）⇒ 把总线**输入**也拿去
      # set_output_delay，DC 报 `Error: Invalid delay direction for port 'm_rid[3]' (UID-254)`。
      set _bus_only [remove_from_collection $_bus_out [remove_from_collection $_bus_out $_data_out]]
      if {$sdc_out_delay > 0.0 && [sizeof_collection $_bus_only] > 0} {
        # 先清掉 §4.1 已下的 "相对主时钟" 的 delay：SDC 的语义是"同一端口对不同时钟
        # 各记一条"，不清会把 m_* 同时挂在 clk 和总线时钟上（RATIO>1 时周期不同 ⇒ 多出
        # 一条更紧的错检查）。2026-12-08：这段此前因 §3 的 llength bug 从不执行，
        # 修好 bug 后必须一并处理这个潜在双约束。
        if {[info commands remove_output_delay] ne ""} {
          catch {remove_output_delay $_bus_only}
        }
        set_output_delay -clock [get_object_name $_bus_clk] -max $sdc_out_delay     $_bus_only
        set_output_delay -clock [get_object_name $_bus_clk] -min $sdc_out_delay_min $_bus_only
        puts "INFO-SDC: bus-domain outputs re-anchored to [get_object_name $_bus_clk]: [sizeof_collection $_bus_only]"
      }
    }
  }
}

# ---- 5. 边界检查：任何端口都不许留空 ----------------------------------------
# 依据：块级 CPL 只有在每个端口都被计时或显式 false path 时才有意义
#（flat_io_table_20261127.md：12 块中 5 块"报告里根本没有 io 路径"）。
# 做法：这里维护"已给预算的端口名"清单，逐一比对 all_inputs/all_outputs，
# 不用 get_attribute（dc_shell 的端口属性表里没有 input_delay 这类字段，会 CMD 报错）。
set _sdc_budgeted {}
foreach _c [list $_data_in $_cfg_in $_dbg_in $_rst_in] {
  foreach_in_collection _p $_c { lappend _sdc_budgeted [get_object_name $_p] }
}
set _sdc_budgeted_out {}
foreach _c [list $_data_out $_dbg_out] {
  foreach_in_collection _p $_c { lappend _sdc_budgeted_out [get_object_name $_p] }
}
set _sdc_clk_plist {}
foreach_in_collection _p $_clk_in { lappend _sdc_clk_plist [get_object_name $_p] }
set _unconstrained {}
foreach_in_collection _p [all_inputs] {
  set _n [get_object_name $_p]
  if {[lsearch -exact $_sdc_clk_plist $_n] >= 0} { continue }
  if {[lsearch -exact $_sdc_budgeted $_n] < 0} { lappend _unconstrained "in:$_n" }
}
foreach_in_collection _p [all_outputs] {
  set _n [get_object_name $_p]
  if {[lsearch -exact $_sdc_budgeted_out $_n] < 0} { lappend _unconstrained "out:$_n" }
}
if {[llength $_unconstrained] > 0} {
  puts "WARN-SDC: [llength $_unconstrained] port(s) have NO delay budget (first 8): [lrange $_unconstrained 0 7]"
} else {
  puts "INFO-SDC: every port has an I/O budget or an explicit false path"
}

# ---- 6. false path（逐条给理由；开关见 §0）---------------------------------
# 6.1 复位 rst_n
#   理由：interface.md §1 规定复位**异步置位、同步释放**；异步置位不是周期路径。
#   块内每个 always_ff 都是 `posedge clk or negedge rst_n`（无同步器）⇒ false_path 同时
#   移除 **recovery/removal** 检查（pre-CTS 没有复位树，这些检查只会报全局假红）。
#   集成层复位桥（同步器/wrapper）负责真正的释放时序；块级只判组合/数据路径。
#   与 dc.tcl 现有行为一致（`set_false_path -from [get_ports rst_n]`），这里只是显式化。
if {$sdc_fp_reset && [sizeof_collection $_rst_in] > 0} {
  set_false_path -from $_rst_in
  puts "INFO-SDC: false_path reset <- [sizeof_collection $_rst_in] port(s)"
}
# 6.2 静态配置：bpu 的 i_mhcr_*（BPE/BTB/RS/L0BTB 使能）与 i_mcor_*（BHT/BTB/RAS 无效化）
#   理由：这些是 CSR（mhcr/mcor）里的**模式位**，软件只在内核串行点（mret/fence 之后、
#   流水已排空）改写；它们的值在任意一条被测路径上有意义的整个窗口内保持不变。
#   对块级 CPL 判定没有意义（它们不构成每拍变化的 uop 数据）。
#   注意：i_fence_i / i_satp_wr 是**运行期脉冲**（会真的清表），不属于本类，保持计时。
if {$sdc_fp_config && [sizeof_collection $_cfg_in] > 0} {
  set_false_path -from $_cfg_in
  puts "INFO-SDC: false_path config(in) <- [sizeof_collection $_cfg_in] port(s)"
}
# 6.3 调试/可观测
#   理由：o_dbg*/o_pmu_evt*/pmu_*（含 fetch_top 前端 PMU 观测输出 pmu_fe_evt_valid_o /
#   pmu_fe_evt_id_o / pmu_fe_f2id_o / pmu_fe_stall_o，见 rtl/frontend/openpif_fetch_top.sv
#   §PMU 与 spec/design/microarch/perfmon.md）只供 PMU 计数与波形观测，不参与功能判决；
#   系统级也只做观测。给它们 40 ps 预算会挤压真数据路径。
if {$sdc_fp_debug} {
  if {[sizeof_collection $_dbg_out] > 0} {
    set_false_path -to $_dbg_out
    puts "INFO-SDC: false_path debug(out) -> [sizeof_collection $_dbg_out] port(s)"
  }
  if {[sizeof_collection $_dbg_in] > 0} {
    set_false_path -from $_dbg_in
    puts "INFO-SDC: false_path debug(in) <- [sizeof_collection $_dbg_in] port(s)"
  }
}

# ---- 7. multicycle（默认不施加；只列"允许的条件"）--------------------------
# 判据（三条同时满足才允许 set_multicycle_path，缺一不可）：
#   (1) 端点寄存器有 enable/stall 证明：数据在 N 拍内保持，且 capture 由非周期信号使能；
#   (2) RTL 里有对应的 done/valid 握手，或有显式迭代计数；
#   (3) 同时给出 -hold (N-1)，否则 hold 检查会跨到其它拍。
# 实测结论：本文件覆盖的块（bpu/rename/st_fwd）**全部不满足**——
#   bpu/rename 是每拍 valid/ready 的单周期流水；st_fwd 是纯组合块（无寄存器）。
# 已知唯一候选是 mdu 的迭代除法器（34 级 worst path 在 u_div），但它的握手是
# "启动→done"而非 MCP；要在块级设 MCP 必须有 RTL 侧的 enable 证明，本票不启用。
# ⇒ 这里不写任何 set_multicycle_path。模板（供日后有证明的块用）：
#   # set_multicycle_path 3 -setup -from [get_cells u_div/*_q_reg*] -to [get_cells u_div/*_q_reg*]
#   # set_multicycle_path 2 -hold  -from ... -to ...
if {$sdc_mcp_enable} {
  puts "WARN-SDC: sdc_mcp_enable=1 but this file defines no MCP (see §7 criteria); nothing applied"
}
puts "INFO-SDC: NO multicycle applied (bpu/rename single-cycle, st_fwd pure comb; mdu div needs RTL enable proof)"

# ---- 8. 设计规则（max_transition / fanout / capacitance）--------------------
# 依据：
#   max_transition 60 ps = 15% × 400 ps。2.5 GHz 下信号跳变必须远小于 period；
#      N6 SVT 库自带 pin 级 max_transition 规则（DC 自动执行），这里给的是**更紧的**
#      设计级锚点，让综合器不要用大驱动小负载的极端组合。
#      参考实测：0.4 ns 档曾用 0.04（更紧）+ fanout 24 + max_delay 0.33 合计只值 −10 ps、
#      cells +3.7%（utils/dc_extra_0p4.tcl 注释）⇒ 本档取 0.060，避免用规则约束换面积。
#   max_fanout 24 = 沿用 0.4 ns 档唯一有实测的取值（同上）；它压低 valid/ready/grant 广播的
#      单 net 负载，属综合 effort 旋钮，不是签核规则。
#   max_capacitance 0.100 pF = 库典型 max_cap 量级（N6 SVT 约 0.1–0.15 pF，UNKNOWN 具体值
#      未从 .db 读回）；DC 仍会执行库自带规则，取紧一档。
if {$sdc_max_transition > 0.0} {
  set_max_transition $sdc_max_transition [current_design]
  catch {set_max_transition -clock_path [expr {$sdc_max_transition * 0.75}] [all_clocks]}
}
if {$sdc_max_fanout > 0}     { set_max_fanout $sdc_max_fanout [current_design] }
if {$sdc_max_cap > 0.0}      { set_max_capacitance $sdc_max_cap [current_design] }
puts "INFO-SDC: rules max_transition=$sdc_max_transition max_fanout=$sdc_max_fanout max_cap=$sdc_max_cap"

# ---- 8.5 SRAM 宏（黑盒引脚 / dont_touch）------------------------------------
# 块级两种 SRAM 视图（utils/synth/gen_sram_blackbox.py --sram-view）：
#   blackbox：(* blackbox *) 阵列，**没有时序弧** ⇒ 读数据路径不计延迟（STA 里理想），
#             写侧也无 setup 检查 ⇒ 该视图的 CPL 只对逻辑锥有效，不能当含 SRAM 的结论；
#   flop    ：阵列 wrapper 展开成触发器 ⇒ 有真实 clk→Q/D 延迟，但不是真宏。
# 本段只保证"阵列不被综合器改写/插缓冲"，时序弧的真伪由视图决定（报告里必须标注）。
if {$sdc_sram_dont_touch} {
  set _sram [get_cells -hier -quiet -filter "ref_name =~ openpif_sram_*"]
  if {[sizeof_collection $_sram] > 0} {
    if {[catch {set_dont_touch $_sram true} _e]} {
      puts "WARN-SDC: set_dont_touch SRAM failed: $_e"
    } else {
      puts "INFO-SDC: SRAM arrays dont_touch=[sizeof_collection $_sram] (blackbox view has no timing arcs)"
    }
  }
}

# ---- 9. path group + effort 引导 -------------------------------------------
# 依据：默认所有路径都落在 **clk** 组里，`report_timing -max_paths 20` 会被 reg2reg 占满，
# 边界路径一条都不打印 ⇒ io 盲区（flat_io_table_20261127.md 表 A 的大量 n/a 就是这个原因）。
# 分组后：clk(reg2reg) / IN2REG / REG2OUT / IN2OUT 各自有 worst 报告，块级 CPL 才可判。
# set_critical_range：把"离违例 30 ps 以内"的路径一起优化（7.5% period），避免只救 worst 一条。
set _nreg [sizeof_collection [all_registers -data_pins]]
proc sdc_mk_group {name from_col to_col} {
  if {[sizeof_collection $from_col] == 0} { return }
  if {[sizeof_collection $to_col] == 0} { return }
  # 已存在就直接返回。**不能**用 `get_path_groups <name>` 探测：DC 在组不存在时
  # 直接报 `Error: Can't find path_group 'X'. (UID-109)`（该行会进 run.log，
  # 被 dc_qor 的错误判据计成真错）。改用"列全部再比对名字"。
  set _names {}
  if {![catch {set _all_pg [get_path_groups]} _e]} {
    foreach_in_collection _pg $_all_pg { lappend _names [get_object_name $_pg] }
  }
  if {[lsearch -exact $_names $name] >= 0} { return }
  if {[catch {group_path -name $name -from $from_col -to $to_col} _e]} {
    puts "WARN-SDC: group_path $name failed: $_e"
  }
}
if {$_nreg > 0} {
  set _reg_d [all_registers -data_pins]
  set _reg_c [all_registers -clock_pins]
  sdc_mk_group IN2REG  $_all_in  $_reg_d
  sdc_mk_group REG2OUT $_reg_c  $_all_out
  sdc_mk_group IN2OUT  $_all_in  $_all_out
  puts "INFO-SDC: path groups = clk(reg2reg) IN2REG REG2OUT IN2OUT"
} else {
  # 纯组合块：只有 IN2OUT 一条边界预算（in2out = period − in − out = 330 ps @0.4）
  sdc_mk_group IN2OUT $_all_in $_all_out
  puts "INFO-SDC: combinational block (no registers) -> only IN2OUT budget [expr {$sdc_period - $sdc_in_delay - $sdc_out_delay}] ns"
}
if {$sdc_critical_range > 0.0} { set_critical_range $sdc_critical_range [current_design] }
puts "INFO-SDC: critical_range=$sdc_critical_range"

# ---- 10. 自检 --------------------------------------------------------------
# check_timing 列出"未约束端点/未约束路径"，是"块级 CPL 是否可信"的直接证据。
# 注意 V-2023.12 的 dc_shell **没有** `-verbose`（CMD-010 unknown option），所以用裸命令。
if {[catch {redirect report/check_timing_sdc.rpt {check_timing}} _e]} {
  puts "WARN-SDC: check_timing failed: $_e"
} else {
  puts "INFO-SDC: check_timing -> report/check_timing_sdc.rpt"
}

# ---- 11. 每块覆盖 hook ------------------------------------------------------
# dc_synth 的 --sdc 会在通用档之后 source `utils/synth/sdc/<block>_0p4.sdc`；
# 为兼容 --extra-tcl 注入路径（此时文件被复制为 ./extra.tcl、没有 block 参数），
# 这里再按当前 design 名尝试几个位置，并用 `_sdc_block_sourced` 防重复。
if {![info exists _sdc_block_sourced]} {
  set _sdc_dirs [list [file dirname [file normalize [info script]]] ./ ../src/utils/synth/sdc ../../src/utils/synth/sdc]
  foreach _d $_sdc_dirs {
    set _f [file join $_d ${sdc_design}_0p4.sdc]
    if {[file exists $_f]} {
      puts "INFO-SDC: source block override $_f"
      set _sdc_block_sourced 1
      source $_f
      break
    }
  }
}

set SDC_APPLIED 1
puts "INFO-SDC: done design=$sdc_design (openpif_block_0p4.sdc)"
