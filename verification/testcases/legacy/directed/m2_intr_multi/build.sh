#!/usr/bin/env bash
# m2_intr_multi 构建脚本 —— PLIC 多源仲裁/阈值/抢占/mideleg-SEI 用例
#
# 本机没有 riscv64 工具链，`gen.py` 用 `../common/mini_asm.py` 直接出 `.hex`
# 与最小 ELF64。golden 由 **RTL 产物固化**（`--golden`），原因见 README
# 「golden 从哪来」：本仓 ISS 不建模 PLIC 的 MMIO 寄存器面，也没有 APB 主口，
# 无法执行本用例（第一次邮箱访问就会卡住）。
#
# 用法：
#   ./build.sh              # gen.py → hex/elf；expected.txt 缺失时自动固化一次
#   ./build.sh --golden     # 跑一次 RTL（top=openpif_core_pic）重固化 expected.txt
#   ./build.sh --hex-only   # 只生成 hex/elf，不碰 golden
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m2_intr_multi"
hex="$here/$name.hex"
elf="$here/$name.elf"
sig="$here/expected.txt"

gen() {
    if command -v uv >/dev/null 2>&1; then
        (cd "$root" && uv run --no-project python "$here/gen.py")
    else
        python3 "$here/gen.py"
    fi
}

gen

if [[ "${1:-}" == "--hex-only" ]]; then
    echo "built $hex , $elf (golden skipped)"
    exit 0
fi

if [[ "${1:-}" == "--golden" || ! -f "$sig" ]]; then
    echo "== 跑 RTL（top=openpif_core_pic，USE_RTL_PIC=1）固化 signature =="
    # 首次固化时 expected.txt 还不存在，rtl_sim.sh 会以「NO-EXPECTED-FAIL」退出 1；
    # 只要 RESULT 是 PASS 且 signature.txt 生成，就认为是正常的固化流程。
    bash "$root/utils/rtl_sim.sh" --case "$here" || true
    simlog="$root/logs/sim/$name/sim.log"
    runsig="$root/logs/sim/$name/signature.txt"
    if ! grep -q "^RESULT $name PASS " "$simlog" 2>/dev/null; then
        echo "error: RTL 运行没有 PASS，拒绝固化 golden（见 $simlog）" >&2
        exit 1
    fi
    if [[ ! -s "$runsig" ]]; then
        echo "error: 没有生成 $runsig" >&2
        exit 1
    fi
    cp -f "$runsig" "$sig"
    echo "expected.txt 已由 RTL 产物固化（$sig）"
else
    echo "built $hex , $elf , $sig（沿用既有 golden；--golden 可重固化）"
fi
