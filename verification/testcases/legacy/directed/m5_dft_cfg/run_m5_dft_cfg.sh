#!/usr/bin/env bash
# run_m5_dft_cfg.sh — M5「DFT 集成 / 观测信号 / 地址属性端口化 / 可配置项」一键盘验
#
# 覆盖（每一项都是 plan/manual_gap_audit 里 part-C #13/#15/#16/#18 的判据）：
#   1) 参数覆盖编译（`-G`）：L1 32K/64K × PMP 16/64 四组，外加 L2 8M/延时 5–8/
#      PA48/SV48 一组 —— 每组 `tb_m5_cfg` 必须 PASS（几何、PMP 表项、阵列深度）。
#   2) 编译宏覆盖（跨 block 位宽/容量）：L1 64K、PMP 8/32/64、L2 512K/8M、SV48、
#      PA48、TEE —— 对几何消费方（l1i/l1d/l2/mmu/pmp + common）做 elaboration
#      lint，必须 0 error 且这些文件 0 warning。
#   3) 地址属性逐值等价：`tb_m5_pma` 对 `openpif_core_defs_pkg::openpif_pma_*()`
#      常量实现比对 1.44M 个地址（PA40 与 PA48 各一次）。
#   4) DFT 语义：`tb_m5_dft`（扫描旁路/复位选择/RAM hold/mcp_hold/mbist/能力开关）。
#   5) 观测信号：`tb_m5_obs`（retire0..2、mstatus 镜像、阈值、debug_port）。
#
# 用法：
#   verification/testcases/directed/m5_dft_cfg/run_m5_dft_cfg.sh            # 全跑（约 2–4 分钟）
#   verification/testcases/directed/m5_dft_cfg/run_m5_dft_cfg.sh --quick    # 跳过宏矩阵（只跑 -G + TB）
#   verification/testcases/directed/m5_dft_cfg/run_m5_dft_cfg.sh --full-lint
#       额外跑仓级 `utils/rtl_lint.sh`（会受其它 in-flight 文件影响，仅作参考）
#
# 退出码：0 = 全 PASS；1 = 有判据 FAIL；2 = 环境问题（无 verilator）。
#
# @spec-ref: spec/ip/params.md §2–§6
# @spec-ref: plan/wiring_req/dft_obs.md
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../../" && pwd)"
cd "$root" || exit 2

quick=0
full_lint=0
for a in "$@"; do
    case "$a" in
        --quick) quick=1 ;;
        --full-lint) full_lint=1 ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "unknown option: $a" >&2; exit 2 ;;
    esac
done

command -v verilator >/dev/null 2>&1 || { echo "[m5] verilator not found" >&2; exit 2; }

obj="$root/logs/sim/m5_dft_cfg"
mkdir -p "$obj"

VFLAGS=(-Wall -Wno-fatal -Wno-MULTITOP -Wno-DECLFILENAME -Wno-TIMESCALEMOD -Irtl/common)

# 本主题的 RTL 集合（与 block 无关的最小闭包）
rtl_new=(rtl/common/openpif_params_pkg.sv rtl/common/openpif_pma_cfg.sv
         rtl/common/openpif_dft.sv rtl/common/openpif_obs.sv
         rtl/common/openpif_sram_macro.sv rtl/common/openpif_sram_beh.sv
         rtl/common/openpif_ecc.sv rtl/common/openpif_parity.sv)

# 几何消费方（宏覆盖 elaboration lint 的对象）
rtl_geom=("${rtl_new[@]}" rtl/core/pkg/openpif_core_defs_pkg.sv
          rtl/mmu/openpif_pmp.sv rtl/mmu/openpif_mmu.sv
          rtl/cache/openpif_l1i.sv rtl/cache/openpif_l1d.sv rtl/l2/openpif_l2.sv)

rc=0
pass=0
fail=0
deps_ok=1
declare -a fails=()

note_pass() { pass=$((pass+1)); echo "[m5] PASS  $1"; }
note_fail() { fail=$((fail+1)); rc=1; fails+=("$1"); echo "[m5] FAIL  $1"; }

# ---------------------------------------------------------------------------
# 0. 新 RTL 的独立 lint（0 warning / 0 error）
# ---------------------------------------------------------------------------
lint_new() {
    local log="$obj/lint_new.log"
    if ! verilator --lint-only "${VFLAGS[@]}" --top-module openpif_pma_cfg \
            "${rtl_new[@]}" >"$log" 2>&1; then
        note_fail "0a 新 RTL lint（pma_cfg）"; grep -E '^%' "$log" | head -5; return 1
    fi
    local nw; nw=$(grep -cE '^%Warning' "$log" || true); nw=${nw:-0}
    if (( nw > 0 )); then note_fail "0a 新 RTL lint（$nw warnings）"; grep -E '^%Warning' "$log" | head -5; return 1; fi
    note_pass "0a 新 RTL lint（pma_cfg/dft/obs/sram_macro：0 warning / 0 error）"

    local t
    for t in openpif_dft openpif_obs openpif_sram_macro openpif_ct_spsram openpif_sram_cs_hold; do
        log="$obj/lint_$t.log"
        if ! verilator --lint-only "${VFLAGS[@]}" --top-module "$t" "${rtl_new[@]}" \
                >"$log" 2>&1; then
            note_fail "0b 新 RTL lint（$t）"; grep -E '^%' "$log" | head -5
        else
            nw=$(grep -cE '^%Warning' "$log" || true); nw=${nw:-0}
            if (( nw > 0 )); then note_fail "0b 新 RTL lint（$t：$nw warnings）"
            else note_pass "0b 新 RTL lint（$t：0/0）"; fi
        fi
    done
}

# ---------------------------------------------------------------------------
# 0c. 依赖可编译性预检：`rtl/core/pkg/openpif_core_defs_pkg.sv` 归 `CoreWiring`，
#     该文件被别人在改时（语法错误/半成品）会让 2/2b/3 步骤全红——那不是本主题
#     的回归。这里先单独判一次，红了就把依赖它的步骤标 SKIP 并给出原因。
# ---------------------------------------------------------------------------
dep_preflight() {
    local log="$obj/lint_dep.log"
    if ! verilator --lint-only "${VFLAGS[@]}" --top-module openpif_pma_cfg \
            rtl/common/openpif_params_pkg.sv rtl/core/pkg/openpif_core_defs_pkg.sv \
            rtl/common/openpif_pma_cfg.sv >"$log" 2>&1; then
        deps_ok=0
        note_fail "0c 依赖 lint（rtl/core/pkg/openpif_core_defs_pkg.sv 不可编译 → 2/2b/3 将 SKIP）"
        grep -E '^%Error' "$log" | head -3
    else
        note_pass "0c 依赖 lint（params_pkg + core_defs_pkg 可编译）"
    fi
}

# ---------------------------------------------------------------------------
# 1. -G 覆盖编译矩阵
# ---------------------------------------------------------------------------
run_cfg_group() {
    local tag="$1"; shift
    local gflags=("$@")
    local dir="$obj/cfg_$tag"
    local log="$dir/build.log"
    rm -rf "$dir"; mkdir -p "$dir"
    if ! verilator --binary --timing "${VFLAGS[@]}" "${gflags[@]}" \
            --top-module tb_m5_cfg --Mdir "$dir" -o tb_m5_cfg \
            rtl/common/openpif_params_pkg.sv rtl/mmu/openpif_pmp.sv \
            rtl/common/openpif_sram_beh.sv rtl/common/openpif_ecc.sv \
            rtl/common/openpif_parity.sv rtl/common/openpif_sram_macro.sv \
            rtl/common/openpif_pma_cfg.sv \
            verification/testcases/directed/m5_dft_cfg/cfg/m5_cfg_top.sv \
            verification/testcases/directed/m5_dft_cfg/tb_m5_cfg.sv >"$log" 2>&1; then
        note_fail "1 -G[$tag] 编译"; grep -E '^%' "$log" | head -5; return 1
    fi
    local out; out="$("$dir/tb_m5_cfg" 2>&1)"
    echo "$out" > "$dir/run.log"
    if echo "$out" | grep -qE '^RESULT .* PASS'; then
        note_pass "1 -G[$tag] ${gflags[*]:-（默认）} → $(echo "$out" | grep -oE 'RESULT.*')"
    else
        note_fail "1 -G[$tag] ${gflags[*]}"
        echo "$out" | grep -E 'FAIL|MISMATCH' | head -8
    fi
}

# ---------------------------------------------------------------------------
# 2. 编译宏覆盖（elaboration lint：0 error，且几何消费方 0 warning）
# ---------------------------------------------------------------------------
macro_group() {
    if (( ! deps_ok )); then
        echo "[m5] SKIP  2 宏[$1]（依赖 rtl/core/pkg/openpif_core_defs_pkg.sv 不可编译）"
        return 0
    fi
    local tag="$1"; shift
    local log="$obj/macro_$tag.log"
    local t
    for t in openpif_l1i openpif_l1d openpif_l2 openpif_mmu; do
        if ! verilator --lint-only "${VFLAGS[@]}" "$@" --top-module "$t" \
                "${rtl_geom[@]}" >"${log}_$t" 2>&1; then
            note_fail "2 宏[$tag/$t] elaboration"; grep -E '^%' "${log}_$t" | head -5; return 1
        fi
        # core_defs_pkg 的 UNUSEDPARAM 是窄 top 下的既有现象（仓级 lint 以 core 为
        # top 时不出现），不计入本判据；其余文件必须 0 warning。
        local nw; nw=$(grep -E '^%Warning' "${log}_$t" | grep -v 'core_defs_pkg' | wc -l || true)
        nw=${nw//[^0-9]/}; nw=${nw:-0}
        if (( nw > 0 )); then
            note_fail "2 宏[$tag/$t] $nw warnings"
            grep -E '^%Warning' "${log}_$t" | grep -v 'core_defs_pkg' | head -5
            return 1
        fi
    done
    note_pass "2 宏[$tag] ${*:-（默认）} 几何消费方 elaboration 0 error / 0 warning"
}

# ---------------------------------------------------------------------------
# 2b. L1 32K/64K **功能**回归（复用 rtl/cache 的单元 TB，同一份 RTL 换宏）
#     —— 证明「容量可配」不只是能编译：l1i 的整表失效块号/扫描计数位宽、
#     l1d 的复位 invalidate 拍数都随 SETS 推导（本轮已把它们参数化）。
# ---------------------------------------------------------------------------
l1_unit() {
    if (( ! deps_ok )); then
        echo "[m5] SKIP  2b L1[$1]（依赖 rtl/core/pkg/openpif_core_defs_pkg.sv 不可编译）"
        return 0
    fi
    local tag="$1"; shift
    local objdir="$obj/l1_$tag"
    rm -rf "$objdir"; mkdir -p "$objdir"
    local tb
    for tb in tb_openpif_l1i tb_openpif_l1d; do
        if ! verilator --binary --timing "${VFLAGS[@]}" --Wno-WIDTH "$@" \
                --top-module "$tb" --Mdir "$objdir/$tb" -o "$tb" -Irtl/common \
                rtl/common/openpif_params_pkg.sv rtl/core/pkg/openpif_core_defs_pkg.sv \
                rtl/common/openpif_sram_beh.sv rtl/common/openpif_ecc.sv \
                rtl/common/openpif_parity.sv rtl/common/openpif_sram_macro.sv \
                rtl/cache/openpif_l1i.sv rtl/cache/openpif_l1d.sv \
                "verification/tb/unit/$tb.sv" >"$objdir/$tb.build.log" 2>&1; then
            note_fail "2b L1[$tag/$tb] 编译"; grep -E '^%' "$objdir/$tb.build.log" | head -5; continue
        fi
        local out; out="$("$objdir/$tb/$tb" 2>&1)"
        echo "$out" > "$objdir/$tb.run.log"
        if echo "$out" | grep -qE '^RESULT.*PASS'; then
            note_pass "2b L1[$tag/$tb] $(echo "$out" | grep -oE 'RESULT.*')"
        else
            note_fail "2b L1[$tag/$tb]"
            echo "$out" | grep -E 'FAIL' | head -6
        fi
    done
}

# ---------------------------------------------------------------------------
# 3. 地址属性改口等价（PA40 / PA48）
# ---------------------------------------------------------------------------
run_pma() {
    if (( ! deps_ok )); then
        echo "[m5] SKIP  3 PMA 等价[$1]（依赖 rtl/core/pkg/openpif_core_defs_pkg.sv 不可编译）"
        return 0
    fi
    local tag="$1"; shift
    local dir="$obj/pma_$tag"
    rm -rf "$dir"; mkdir -p "$dir"
    if ! verilator --binary --timing "${VFLAGS[@]}" "$@" --top-module tb_m5_pma \
            --Mdir "$dir" -o tb_m5_pma \
            rtl/common/openpif_params_pkg.sv rtl/core/pkg/openpif_core_defs_pkg.sv \
            rtl/common/openpif_pma_cfg.sv \
            verification/testcases/directed/m5_dft_cfg/tb_m5_pma.sv >"$dir/build.log" 2>&1; then
        note_fail "3 PMA 等价[$tag] 编译"; grep -E '^%' "$dir/build.log" | head -5; return 1
    fi
    local out; out="$("$dir/tb_m5_pma" 2>&1)"
    echo "$out" > "$dir/run.log"
    if echo "$out" | grep -qE '^RESULT .* PASS'; then
        note_pass "3 PMA 等价[$tag] $(echo "$out" | grep -oE '[0-9]+ 点比对')"
    else
        note_fail "3 PMA 等价[$tag]"
        echo "$out" | grep -E 'MISMATCH|FAIL' | head -8
    fi
}

# ---------------------------------------------------------------------------
# 4/5. DFT 与观测信号 TB
# ---------------------------------------------------------------------------
run_tb() {
    local tb="$1" deps="$2"
    local dir="$obj/$tb"
    rm -rf "$dir"; mkdir -p "$dir"
    if ! verilator --binary --timing "${VFLAGS[@]}" --top-module "$tb" \
            --Mdir "$dir" -o "$tb" $deps "verification/testcases/directed/m5_dft_cfg/$tb.sv" \
            >"$dir/build.log" 2>&1; then
        note_fail "$tb 编译"; grep -E '^%' "$dir/build.log" | head -5; return 1
    fi
    local out; out="$("$dir/$tb" 2>&1)"
    echo "$out" > "$dir/run.log"
    if echo "$out" | grep -qE '^RESULT .* PASS'; then
        note_pass "$tb $(echo "$out" | grep -oE 'RESULT.*')"
    else
        note_fail "$tb"
        echo "$out" | grep -E 'FAIL' | head -8
    fi
}

echo "=============================================================="
echo "[m5] DFT/观测/地址属性/可配置项 盘验（root=$root）"
echo "=============================================================="

lint_new
dep_preflight

# 1) -G 矩阵：L1 32K/64K × PMP 16/64（验收点）+ L2/位宽组合
run_cfg_group "l1_32_pmp16"
run_cfg_group "l1_64_pmp16"  -GL1_KB=64
run_cfg_group "l1_32_pmp64"  -GPMP_ENTRIES=64
run_cfg_group "l1_64_pmp64"  -GL1_KB=64 -GPMP_ENTRIES=64
run_cfg_group "l2_8m_lat"    -GL2_KB=8192 -GL2_TAG_LAT=5 -GL2_DATA_LAT=8 \
                             -GPAW=48 -GSV48=1 -GECC_L2=0 -GTEE=1

# 2) 编译宏矩阵
if (( ! quick )); then
    macro_group "base"
    macro_group "l1_64k"     -DOPENPIF_L1_64K
    macro_group "l1i_64k"    -DOPENPIF_L1I_64K
    macro_group "l1d_64k"    -DOPENPIF_L1D_64K
    macro_group "pmp_8"      -DOPENPIF_PMP_8
    macro_group "pmp_64"     -DOPENPIF_PMP_64
    macro_group "l2_512k"    -DOPENPIF_L2_512K
    macro_group "l2_8m"      -DOPENPIF_L2_8M
    macro_group "sv48_pa48"  -DOPENPIF_SV48 -DOPENPIF_PA48
    macro_group "tee_eccoff" -DOPENPIF_TEE_EN -DOPENPIF_ECC_L2_OFF
else
    echo "[m5] SKIP  2 宏矩阵（--quick）"
fi

# 2b) L1 容量功能回归（32K 基线 + 64K）
l1_unit "32k"
l1_unit "64k" -DOPENPIF_L1_64K

# 3) 地址属性等价（两种位宽）
run_pma "pa40"
run_pma "pa48" -DOPENPIF_PA48

# 4/5. DFT / 观测
run_tb "tb_m5_dft" "rtl/common/openpif_params_pkg.sv rtl/common/openpif_dft.sv"
run_tb "tb_m5_obs" "rtl/common/openpif_params_pkg.sv rtl/common/openpif_obs.sv"

# 6) 可选：仓级 lint（受其它 in-flight 文件影响，仅参考）
if (( full_lint )); then
    echo "[m5] 仓级 lint（参考）"
    if utils/rtl_lint.sh --strict >"$obj/rtl_lint.log" 2>&1; then
        note_pass "6 仓级 rtl_lint.sh --strict（0/0）"
    else
        note_fail "6 仓级 rtl_lint.sh --strict（见 logs/lint/）"
        tail -12 "$obj/rtl_lint.log"
    fi
fi

echo "=============================================================="
echo "[m5] 汇总: PASS=$pass FAIL=$fail"
if (( fail > 0 )); then
    printf '[m5] 失败项: %s\n' "${fails[*]}"
fi
echo "[m5] 日志目录: logs/sim/m5_dft_cfg/"
echo "=============================================================="
exit $rc
