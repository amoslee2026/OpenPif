#!/usr/bin/env bash
# m5_coproc 构建脚本：.S → bin/hex/ELF → ISS 生成 expected.txt。
#
# 与同批 build.sh 的差别：本机无 riscv64-*-gcc（AGENTS.md「工具链与环境」），
# 因此走仓内**最小汇编器** `gen_hex.py`（支持 la/li/csrw/csrr/lw/lwu/sw/addi/
# ori/beq/bne/j/mret 与 `.word` 原始编码），一次产出：
#   m5_coproc.bin  原始镜像
#   m5_coproc.hex  Verilator harness 装载格式
#   m5_coproc.elf  最小 ELF64（ISS 装载）
#
# 用法：
#   ./build.sh            # 重新生成 bin/hex/elf + expected.txt（ISS golden）
#   ./build.sh --hex-only # 只重新汇编，不动 expected.txt
#
# expected.txt 由**仓内 ISS**生成（与其它 directed 用例同口径：RTL 逐字比对
# signature，`utils/regress.sh` 判 MATCH）。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m5_coproc"
elf="$here/$name.elf"
sig="$here/expected.txt"

python3 "$here/gen_hex.py" "$here/$name.S"

if [[ "${1:-}" == "--hex-only" ]]; then
    echo "built $here/$name.hex (ISS skipped)"
    exit 0
fi

tmp="$sig.tmp"
if timeout 240 go -C "$root/models/iss" run ./cmd/openpifiss \
    --elf "$elf" --mem-base 0x80000000 --mem-size 0x100000 \
    --tohost 0x80001000 --sig-range 0x80002000:0x80002080 \
    --max-insn 100000 --sig "$tmp" --quiet; then
    mv -f "$tmp" "$sig"
    echo "ISS: PASS"
    echo "built $here/$name.hex, $sig"
    exit 0
fi

echo "error: ISS 未通过（用例本身或 ISS 有回归）；保留既有 expected.txt" >&2
rm -f "$tmp"
exit 1
