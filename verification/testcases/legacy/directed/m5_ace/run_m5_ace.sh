#!/usr/bin/env bash
# run_m5_ace.sh —— m5_ace：ACE 事务族 / AC·CR·CD / DVM / AXI 增强 定向用例
#
# 用法：
#   bash verification/testcases/directed/m5_ace/run_m5_ace.sh
#
# 说明：ACE/DCP/LLP 是**总线内部**能力，架构状态不可见（没有软件入口），因此本用例
# 是**纯 RTL 定向仿真**（不依赖 RISC-V 工具链与 ISS），由两个单元 TB 组成：
#   1. tb_openpif_ace        —— ACE 主口 5 通道属性、exclusive、RACK/WACK、AC/CR/CD、
#                             DVM 收发、ACE_EN=0 关闭档（57 checks）
#   2. tb_openpif_dcp_llp_top —— DCP/LLP 集成外壳：EN=0 静默、EN=1 合法/非法读写、
#                             基址译码、LLP ID 编码与 exclusive（37 checks）
#   3. tb_openpif_axi_full   —— AXI 主口 INCR/WRAP4/exclusive/按 ID 乱序、DCP 合法性、
#                             LLP 单拍/非对齐/merge（74 checks，回归本 track 的基线）
#
# 判据：三个 TB 都打印 `PASS ... 0 errors`，脚本打印 `RESULT m5_ace PASS`、退出码 0。
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../../" && pwd)"
here="$root/verification/testcases/legacy/directed/m5_ace"
mkdir -p "$root/logs/directed/m5_ace"
runlog="$root/logs/directed/m5_ace/run.log"
: >"$runlog"

fail=0

run_one() {
    local name="$1" script="$2" marker="$3"
    echo "[m5_ace] === $name ===" | tee -a "$runlog"
    if ! bash "$script" >>"$runlog" 2>&1; then
        echo "[m5_ace] $name: FAILED (see $runlog)" | tee -a "$runlog"
        fail=1
        return
    fi
    if ! grep -q "$marker" "$runlog"; then
        echo "[m5_ace] $name: missing PASS marker '$marker'" | tee -a "$runlog"
        fail=1
        return
    fi
    echo "[m5_ace] $name: PASS" | tee -a "$runlog"
}

run_one "ace_unit"      "$root/verification/tb/unit/run_ace_unit.sh"           "\[ace-tb\] PASS"
run_one "dcp_llp_top"   "$root/verification/tb/unit/run_dcp_llp_top_unit.sh"   "\[top-tb\] PASS"
run_one "axi_full_unit" "$root/verification/tb/unit/run_axi_full_unit.sh"      "RESULT openpif_axi_full PASS"

if (( fail != 0 )); then
    echo "RESULT m5_ace FAIL"
    exit 1
fi
echo "RESULT m5_ace PASS"
exit 0
