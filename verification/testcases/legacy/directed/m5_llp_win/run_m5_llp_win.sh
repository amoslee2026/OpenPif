#!/usr/bin/env bash
# run_m5_llp_win.sh —— m5_llp_win：LLP 分流窗口（F-23）定向用例
#
# 用法：
#   bash verification/testcases/directed/m5_llp_win/run_m5_llp_win.sh
#   bash verification/testcases/directed/m5_llp_win/run_m5_llp_win.sh --no-build   # 复用 verilator 产物
#
# 说明：LLP 分流窗口是**接线级**能力（`LLP_EN=1` 的 cluster 顶层 + 运行期窗口
# 端口），`utils/regress.sh` 的 harness 固定例化单核 `openpif_core`、没有 LLP pad，
# 无法表达。因此本用例的「执行体」是 cluster 顶层 unit TB：
#   `verification/tb/unit/tb_openpif_cluster_llp.sv`（N_HART=2, LLP_EN=1, 窗口 0x0800_0000+64 KiB）
#   由 `verification/tb/unit/run_cluster_llp.sh` 驱动。
#
# 判据（三层，任一不满足即 FAIL）：
#   1. 程序自检：窗口内 NC load/store 的**数据**来自 LLP pad、窗口外 NC 访问
#      仍走 L1D（回读 0）、两核共享设备口不串数据 ⇒ tohost=1；
#   2. TB 通路判据：`llp_pad_*` 上出现窗口内读+写、**没有**窗口外地址；
#      cluster 存储器通道上出现窗口外地址、**没有**窗口内地址；
#   3. 变异体检：`+NEG`（LLP 读数据取反）必红、`-GWIN_MISMATCH=1`
#      （运行期窗口 ≠ 参数）必红且打印 `WINDOW-MISMATCH`、pad 零事务。
#   另外 signature 必须与 `expected.txt` 逐字相同。
#
# 退出码：0 = PASS；1 = FAIL。
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../../" && pwd)"
name="m5_llp_win"
out="$root/logs/directed/$name"
mkdir -p "$out"
runlog="$out/run.log"
: >"$runlog"

args=()
[[ "${1:-}" == "--no-build" ]] && args+=(--no-build)

if ! bash "$root/verification/tb/unit/run_cluster_llp.sh" "${args[@]+"${args[@]}"}" >>"$runlog" 2>&1; then
    echo "[$name] FAILED (see $runlog)"
    echo "RESULT $name FAIL"
    exit 1
fi
if ! grep -q "RESULT tb_openpif_cluster_llp PASS" "$runlog"; then
    echo "[$name] FAILED: missing unit PASS marker (see $runlog)"
    echo "RESULT $name FAIL"
    exit 1
fi
if ! grep -q "signature MATCH" "$runlog"; then
    echo "[$name] FAILED: signature not matching expected.txt (see $runlog)"
    echo "RESULT $name FAIL"
    exit 1
fi
echo "[$name] PASS: 功能档 + 数据变异红 + 窗口守卫红 + signature MATCH"
echo "RESULT $name PASS"
exit 0
