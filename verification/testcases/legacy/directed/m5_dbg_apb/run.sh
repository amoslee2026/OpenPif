#!/usr/bin/env bash
# run.sh — m5_dbg_apb：cluster 级 APB 调试总线端到端盘验（T5 / C-DBG-14/15/16）
#
# 用法：
#   verification/testcases/directed/m5_dbg_apb/run.sh
#
# 判据（见 tb_m5_dbg_apb.sv 头注释）：A1 空闲/nextdm、A2 dmcontrol 读写、
#   A3 dmstatus 版本域、A4 未对齐 pslverr、A5 SYSAPB 开关、A6 dmactive 清零。
#
# 退出码：0 = PASS；1 = FAIL/编译失败；2 = 环境问题（无 verilator）。
#
# @spec-ref: plan/ongoing/wiring/TrackD.md §2
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../../" && pwd)"
cd "$root" || exit 2

top=tb_m5_dbg_apb
obj="$root/logs/sim/m5_dbg_apb"

command -v verilator >/dev/null 2>&1 || { echo "[m5_dbg_apb] verilator not found" >&2; exit 2; }
mkdir -p "$obj"

if [[ -d "$obj/obj" ]]; then
    mkdir -p "$root/temp/deleted"
    mv "$obj/obj" "$root/temp/deleted/${top}_obj_$$" 2>/dev/null || true
fi

# 包文件必须排在所有使用者之前（Verilator 按命令行顺序解析）
mapfile -t rtl_files < <(
    find "$root/rtl" -type f \( -name '*.sv' -o -name '*.v' \) 2>/dev/null |
        sort |
        awk '/_pkg\.sv$/ { print; next } { rest[++n] = $0 }
             END { for (i = 1; i <= n; i++) print rest[i] }'
)

echo "[m5_dbg_apb] building $top (rtl files=${#rtl_files[@]})"
if ! verilator --binary --timing -Wno-fatal -Wno-MULTITOP -Wno-DECLFILENAME \
    -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-PINCONNECTEMPTY -Wno-UNUSEDSIGNAL \
    -Wno-UNDRIVEN -Wno-TIMESCALEMOD -Wno-ALWCOMBORDER -Wno-IMPLICIT \
    -I"$root/rtl/common" --top-module "$top" --Mdir "$obj/obj" -o "$top" \
    "${rtl_files[@]}" "$root/verification/testcases/legacy/directed/m5_dbg_apb/$top.sv" \
    >"$obj/build.log" 2>&1; then
    echo "[m5_dbg_apb] BUILD FAILED (see $obj/build.log)" >&2
    grep -E '^%(Error|Warning)' "$obj/build.log" | head -20 >&2
    exit 1
fi

"$obj/obj/$top" 2>&1 | tee "$obj/run.log" | grep -E '^RESULT |\[FAIL\]' || true
grep -q '^RESULT .* PASS' "$obj/run.log"
