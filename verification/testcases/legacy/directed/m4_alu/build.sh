#!/usr/bin/env bash
# m4_alu 构建脚本：.S → ELF（供 run_core_rtl.sh --elf 装载）。
#
# S1（2026-12-02）核级定向：vset 族 + 向量 CSR + 数据类 V 非法判据。
# 与 m5_rvv/build.sh 同构；工具链解析顺序：
#   $RISCV_PREFIX → PATH 的 riscv64-unknown-elf-gcc →
#   refs_tools 的 厂商 A-900 V3.0.1（实测支持 -march=rv64gcv）。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
name="m4_alu"
elf="$here/$name.elf"

find_gcc() {
    if [[ -n "${RISCV_GCC:-}" ]]; then echo "$RISCV_GCC"; return; fi
    if command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
        command -v riscv64-unknown-elf-gcc; return
    fi
    for c in \
        ${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V3.0.1/bin/riscv64-unknown-elf-gcc \
        ${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1/bin/riscv-none-elf-gcc; do
        [[ -x "$c" ]] && { echo "$c"; return; }
    done
    echo ""
}

gcc="$(find_gcc)"
[[ -n "$gcc" ]] || { echo "error: 未找到 riscv64 工具链（可设 RISCV_GCC=...）" >&2; exit 1; }

# -mno-relax：.word 直接嵌数据类编码，避免链接器 relaxation 改写机器码布局
# S4：追加 _xtheadvdot（vmaqa* 助记符；厂商 A V3.0.1 实测支持）
"$gcc" -march=rv64gcv_zicsr_xtheadvdot -mabi=lp64d -nostdlib -nostartfiles \
    -mno-relax -O2 -T "$here/link.ld" -o "$elf" "$here/$name.S"
echo "built: $elf"
