# =============================================================================
# config/toolchain.sh — 每个流程环节"用哪个工具"的唯一选择点
#
#   依赖 config/eda_tools.sh（工具自身的 module / 可执行名 / 安装根），本文件只做**选择**，
#   不重复定义路径。消费方式：
#     source config/eda_tools.sh
#     source config/toolchain.sh
#     bin=$(pdtool_bin sta)          # → pt_shell
#     mod=$(pdtool_module sta)       # → prime/V-2023.12-SP5
#
#   默认工具链（用户指定 2026-11-10）：DC + Innovus + PrimeTime + StarRC + Calibre + RedHawk
#   （LEC=Formality、DFT=Tessent、Lint/CDC=SpyGlass 亦为选定值）
#
#   切换示例：FLOW_TOOL_IR=voltus bash scripts/pd/pdflow run pr --stages init
#
#   @spec-why 选择与路径分离：换签核工具（PT↔Tempus、RedHawk↔Voltus）不该改任何脚本，
#     只改本文件的一个变量；`pdtool_*` 负责把它翻译成 eda_tools 里的具体可执行名。
# =============================================================================

# ---- 环节 → 工具（候选见行尾注释；只有"已实现"的候选能在对应 skill 里直接跑）----
FLOW_TOOL_SYNTH=${FLOW_TOOL_SYNTH:-dc}                  # dc | genus
FLOW_TOOL_LEC=${FLOW_TOOL_LEC:-formality}               # formality（站点无 conformal）
FLOW_TOOL_PR=${FLOW_TOOL_PR:-innovus}                   # innovus
FLOW_TOOL_STA=${FLOW_TOOL_STA:-primetime}               # primetime | tempus
FLOW_TOOL_EXTRACTION=${FLOW_TOOL_EXTRACTION:-starrc}    # starrc（备选 quantus，未接）
FLOW_TOOL_PV=${FLOW_TOOL_PV:-calibre}                   # calibre（DRC + LVS）
FLOW_TOOL_IR=${FLOW_TOOL_IR:-redhawk}                   # redhawk | voltus
FLOW_TOOL_DFT=${FLOW_TOOL_DFT:-tessent}                 # tessent（站点另有 modus，未接）
FLOW_TOOL_LINT=${FLOW_TOOL_LINT:-spyglass}              # spyglass | none

export FLOW_TOOL_SYNTH FLOW_TOOL_LEC FLOW_TOOL_PR FLOW_TOOL_STA \
       FLOW_TOOL_EXTRACTION FLOW_TOOL_PV FLOW_TOOL_IR FLOW_TOOL_DFT FLOW_TOOL_LINT

# ---- 选择 → 可执行名 ---------------------------------------------------------
pdtool_bin() {
    case "$1" in
        synth)      case "$FLOW_TOOL_SYNTH" in dc) echo "$EDA_DC_BIN" ;; genus) echo "$EDA_GENUS_BIN" ;; *) return 1 ;; esac ;;
        lec)        case "$FLOW_TOOL_LEC" in formality) echo "$EDA_FM_BIN" ;; *) return 1 ;; esac ;;
        pr)         case "$FLOW_TOOL_PR" in innovus) echo "$EDA_INVS_BIN" ;; *) return 1 ;; esac ;;
        sta)        case "$FLOW_TOOL_STA" in primetime) echo "$EDA_PT_BIN" ;; tempus) echo "$EDA_TEMPUS_BIN" ;; *) return 1 ;; esac ;;
        extraction) case "$FLOW_TOOL_EXTRACTION" in starrc) echo "$EDA_STARRC_BIN" ;; *) return 1 ;; esac ;;
        pv)         case "$FLOW_TOOL_PV" in calibre) echo "$EDA_CALIBRE_BIN" ;; *) return 1 ;; esac ;;
        ir)         case "$FLOW_TOOL_IR" in redhawk) echo "$EDA_REDHAWK_BIN" ;; voltus) echo "$EDA_VOLTUS_BIN" ;; *) return 1 ;; esac ;;
        dft)        case "$FLOW_TOOL_DFT" in tessent) echo "$EDA_TESSENT_BIN" ;; modus) echo "$EDA_MODUS_BIN" ;; *) return 1 ;; esac ;;
        lint)       case "$FLOW_TOOL_LINT" in spyglass) echo "$EDA_SPYGLASS_BIN" ;; none) echo "" ;; *) return 1 ;; esac ;;
        *) return 1 ;;
    esac
}

# ---- 选择 → module 名（为空表示该工具不走 module，例如 offline Innovus launcher）----
pdtool_module() {
    case "$1" in
        synth)      case "$FLOW_TOOL_SYNTH" in dc) echo "$EDA_DC_MODULE" ;; genus) echo "$EDA_GENUS_MODULE" ;; *) return 1 ;; esac ;;
        lec)        case "$FLOW_TOOL_LEC" in formality) echo "$EDA_FM_MODULE" ;; *) return 1 ;; esac ;;
        pr)         case "$FLOW_TOOL_PR" in innovus) echo "$EDA_INVS_MODULE" ;; *) return 1 ;; esac ;;
        sta)        case "$FLOW_TOOL_STA" in primetime) echo "$EDA_PT_MODULE" ;; tempus) echo "" ;; *) return 1 ;; esac ;;
        extraction) case "$FLOW_TOOL_EXTRACTION" in starrc) echo "$EDA_STARRC_MODULE" ;; *) return 1 ;; esac ;;
        pv)         case "$FLOW_TOOL_PV" in calibre) echo "$EDA_CALIBRE_MODULE" ;; *) return 1 ;; esac ;;
        ir)         case "$FLOW_TOOL_IR" in redhawk) echo "" ;; voltus) echo "" ;; *) return 1 ;; esac ;;
        dft)        case "$FLOW_TOOL_DFT" in tessent) echo "$EDA_TESSENT_MODULE" ;; modus) echo "$EDA_MODUS_MODULE" ;; *) return 1 ;; esac ;;
        lint)       case "$FLOW_TOOL_LINT" in spyglass) echo "$EDA_SPYGLASS_MODULE" ;; none) echo "" ;; *) return 1 ;; esac ;;
        *) return 1 ;;
    esac
}

# ---- 就绪度：ok = 仓内有 stage 脚本；tool-only = 工具已装可启动但无 stage 脚本；
#              missing = 未安装；placeholder = 未定 ------------------------------------------------------------------
# @spec-why agent 必须能一眼看出"写着 RedHawk 但仓内还没有 IR 脚本"，否则会照默认去跑 IR 而空等；
#   与"装没装"分开报：装好了但没接脚本 ≠ 没装。
pdtool_status() {
    case "$1" in
        synth)      echo ok ;;            # DC 已接（submit_dc.sh）
        lec)        echo ok ;;            # Formality 已接（submit_fm.sh）
        pr)         echo ok ;;            # Innovus 已接（submit_pr.sh）
        pv)         echo ok ;;            # Calibre DRC 已接（run_calibre_drc.sh）
        sta)        echo tool-only ;;     # PT 已装（pt_shell）／Tempus 已装；无独立 STA stage 脚本
        extraction) echo tool-only ;;     # StarRC 已装（StarXtract）；无 SPEF 抽取 stage 脚本
        ir)         echo tool-only ;;     # RedHawk 已装（-version OK）；无 IR/EM stage 脚本
        dft)        echo tool-only ;;     # Tessent 已装；无 DFT stage 脚本
        lint)       echo tool-only ;;     # SpyGlass 已装；无 Lint stage 脚本
        *) echo unknown ;;
    esac
}

# ---- 全链一览（给人看 / 给 agent 判定用）--------------------------------------
pdtool_table() {
    local s
    local b
    for s in synth lec dft lint pr sta extraction pv ir; do
        b="$(pdtool_bin "$s" 2>/dev/null || echo '?')"
        [[ ${#b} -gt 20 ]] && b="$(basename "$b")"      # 绝对路径只显示可执行名，避免撑破表格
        printf '%-12s %-12s %-28s %-11s %s\n' "$s" "$b" \
            "$(pdtool_module "$s" 2>/dev/null || echo '-')" "$(pdtool_status "$s")" \
            "$(case "$s" in
                synth) echo "$FLOW_TOOL_SYNTH" ;; lec) echo "$FLOW_TOOL_LEC" ;;
                dft) echo "$FLOW_TOOL_DFT" ;; lint) echo "$FLOW_TOOL_LINT" ;;
                pr) echo "$FLOW_TOOL_PR" ;; sta) echo "$FLOW_TOOL_STA" ;;
                extraction) echo "$FLOW_TOOL_EXTRACTION" ;; pv) echo "$FLOW_TOOL_PV" ;;
                ir) echo "$FLOW_TOOL_IR" ;; esac)"
    done
}
