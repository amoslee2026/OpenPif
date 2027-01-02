# =============================================================================
# n6_corners.tcl — TSMC N6 base SVT/LVT/ULVT 8-track 8p57 CCS 库 → corner 映射
#
# 用途：PT / DC 签核脚本共用。**不落库副本**：路径直接指向 远端节点 站点 PDK。
# 依据：/pdk/vippdk/tsmc/TSMCN6/N6/tcbn06_bwph240l8p57cpd_base_{svt,lvt,ulvt}_100a
#       （2026-12-02 现查；文件名规则见下）
#
# corner 表（与 designs/sdc/openpif_core_signoff_0p4.sdc §0/§4 一一对应）：
#   tt      svttt_0p75v_25c_typical                        QoR 对照/常规
#   ss      ssgnp_0p675v_m40c_cworst                       setup 主签核（TSMC SSG 慢角）
#   ss_lv   ssgnp_0p585v_125c_cworst                       低压高温额外档（电压/温度最坏）
#   ff      ffgnp_0p825v_m40c_cbest                        hold 主签核（快角）
#   ff_hv   ffgnp_0p935v_0c_cbest                          最高压最快额外档（hold 最紧）
#
# 命名规则（现查）：<base>_<vt><family>_<volt>_<temp>_<rc>[_T]_ccs.db
#   family: tt→"tt"（vt 前缀后接 tt，如 svttt/lvttt/ulvttt）；ss→"ssgnp"；ff→"ffgnp"
#   T 后缀：SS/FF 有 `_T_`，TT 无。
# =============================================================================

set N6_BASE /pdk/vippdk/tsmc/TSMCN6/N6
set N6_REV  0F45001_20201215

proc n6_vt_dir {vt} {
  global N6_BASE N6_REV
  return "$N6_BASE/tcbn06_bwph240l8p57cpd_base_${vt}_100a/$N6_REV/tcbn06_bwph240l8p57cpd_base_${vt}_100a_ccs/TSMCHOME/digital/Front_End/timing_power_noise/CCS/tcbn06_bwph240l8p57cpd_base_${vt}_100a"
}

# corner → 文件名后缀（不含 vt 前缀）
proc n6_corner_suffix {corner} {
  switch -- $corner {
    tt    { return "tt_0p75v_25c_typical_ccs.db" }
    ss    { return "ssgnp_0p675v_m40c_cworst_CCworst_T_ccs.db" }
    ss_lv { return "ssgnp_0p585v_125c_cworst_CCworst_T_ccs.db" }
    ff    { return "ffgnp_0p825v_m40c_cbest_CCbest_T_ccs.db" }
    ff_hv { return "ffgnp_0p935v_0c_cbest_CCbest_T_ccs.db" }
    default { error "n6_corners: unknown corner '$corner' (tt|ss|ss_lv|ff|ff_hv)" }
  }
}

# 返回该 corner 的三个 Vt 库绝对路径（SVT/LVT/ULVT；缺失的跳过并告警）
proc n6_corner_libs {corner} {
  set sfx [n6_corner_suffix $corner]
  set libs {}
  foreach vt {svt lvt ulvt} {
    set f "[n6_vt_dir $vt]/tcbn06_bwph240l8p57cpd_base_${vt}${sfx}"
    if {[file exists $f]} {
      lappend libs $f
    } else {
      puts "WARN-n6_corners: missing lib: $f"
    }
  }
  if {[llength $libs] == 0} { error "n6_corners: no library found for corner $corner" }
  return $libs
}

# corner → SDC uncertainty 预设名（与 signoff SDC 的 switch 键一致，直接同名）
proc n6_corner_sdc_name {corner} { return $corner }
