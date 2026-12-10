#!/usr/bin/env bash
# access_fault 构建脚本：两个 .S → ELF（core harness 直接跑 ELF）
#
# 用法: ./build.sh
# 工具链：$RISCV_PREFIX 或 PATH 里的 riscv64-unknown-elf-gcc，或 utils/paths.sh 的 QY_TOOLCHAIN
#
# -march 固定 rv64ima（不带 C）：故障指令固定 4 B，trap 返回按 mepc+4 前进；
# 同时避免 RVC 把代码压到 2 B 边界干扰取指组尾判定。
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

for t in access_fault_load access_fault_store; do
    "$gcc" -march=rv64ima_zicsr_zifencei -mabi=lp64 \
           -nostdlib -nostartfiles -mno-relax -Wl,--no-relax \
           -T "$here/link.ld" -o "$here/$t.elf" "$here/$t.S"
    echo "built: $here/$t.elf"
done
