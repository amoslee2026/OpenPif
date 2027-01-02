#!/usr/bin/env bash
# run_m5_bpu.sh —— m5 分支预测性能定向用例（命中率统计对照）
#
# 用法：
#   bash verification/testcases/directed/m5_bpu/run_m5_bpu.sh
#   KEEP_OBJ=1 bash verification/testcases/directed/m5_bpu/run_m5_bpu.sh   # 复用构建目录
#
# 说明：本用例是**纯 RTL 定向仿真**（不依赖 RISC-V 工具链与 ISS）：
#   BPU 对架构状态不可见，正确性由 m5 BPU 单元测试 + core 回归覆盖；
#   这里只量「命中率」，并对 3 份配置做同激励对照：
#      1024+FAST（默认） / 1024+无FAST / 2048+FAST
#
# 判据：打印 `RESULT PASS` 且退出码 0（阈值见 tb_m5_bpu_perf.sv 的 check）。
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../../" && pwd)"
here="$root/verification/testcases/legacy/directed/m5_bpu"
top="tb_m5_bpu_perf"
obj="$root/logs/directed/m5_bpu/obj"
log="$root/logs/directed/m5_bpu/build.log"
mkdir -p "$root/logs/directed/m5_bpu"

if ! command -v verilator >/dev/null 2>&1; then
    echo "[m5_bpu] error: verilator not found in PATH" >&2
    exit 2
fi

if [[ "${KEEP_OBJ:-0}" != "1" && -d "$obj" ]]; then
    mv "$obj" "$obj.old.$(date +%s)"
fi

files=(
    "$root/rtl/common/openpif_params_pkg.sv"
    "$root/rtl/core/pkg/openpif_core_defs_pkg.sv"
    "$root/rtl/core/openpif_bpu.sv"
    "$root/rtl/core/openpif_loopbuf.sv"
    "$here/$top.sv"
)

echo "[m5_bpu] building"
verilator --binary --timing --top-module "$top" --Mdir "$obj" \
    -j 0 --Wno-fatal --Wno-MULTITOP --Wno-DECLFILENAME --Wno-TIMESCALEMOD \
    "-I$root/rtl/common" "-I$root/rtl/core/pkg" "${files[@]}" >"$log" 2>&1
if (( $? != 0 )); then
    echo "[m5_bpu] BUILD FAILED (see $log)" >&2
    tail -20 "$log" >&2
    exit 1
fi

runlog="$root/logs/directed/m5_bpu/run.log"
"$obj/V$top" 2>&1 | tee "$runlog"
rc=${PIPESTATUS[0]}
if (( rc != 0 )); then
    echo "[m5_bpu] FAIL" >&2
    exit 1
fi
echo "[m5_bpu] PASS"
exit 0
