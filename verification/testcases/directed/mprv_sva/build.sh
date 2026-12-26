#!/usr/bin/env bash
# mprv_sva 构建脚本：mprv_sva.S → ELF（core harness 直接跑 ELF）
#
# 用法: ./build.sh
# 工具链：$RISCV_PREFIX 或 PATH 里的 riscv64-unknown-elf-gcc，或 utils/paths.sh 的 QY_TOOLCHAIN
#
# -march 固定 rv64ima（不带 C）：故障指令固定 4 B，trap 返回按 mepc+4 前进。
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"

if [[ -n "${RISCV_PREFIX:-}" ]]; then
    gcc="${RISCV_PREFIX}gcc"
elif command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
    gcc=riscv64-unknown-elf-gcc
else
    tc="${QY_TOOLCHAIN:-}"
    if [[ -z "$tc" ]]; then
        tc=$(bash -c '. "$0"/utils/paths.sh >/dev/null 2>&1; echo "${QY_TOOLCHAIN:-}"' "$root")
    fi
    gcc="${tc:+$tc/bin/riscv64-unknown-elf-gcc}"
fi
[[ -n "$gcc" && -x "$gcc" ]] || { echo "error: 未找到 riscv64-unknown-elf-gcc（设 RISCV_PREFIX）" >&2; exit 1; }

"$gcc" -march=rv64ima_zicsr_zifencei -mabi=lp64 \
       -nostdlib -nostartfiles -mno-relax -Wl,--no-relax \
       -T "$here/link.ld" -o "$here/mprv_sva.elf" "$here/mprv_sva.S"
echo "built: $here/mprv_sva.elf"
