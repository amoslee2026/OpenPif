#!/usr/bin/env bash
# e1refill_poison 构建：单个 .S → ELF（core harness 直接跑 ELF）
# 用法: bash build.sh                     # 建 e1refill_poison.elf（含 PA=0 取指激励）
#       bash build.sh --no-oob            # 建 e1refill_poison_nooob.elf（去掉激励，对照）
# 说明：期望值由程序现算（写什么读什么），无需 ISS/参考模型；判据 tohost==1。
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

build() {
    local src=$1 out=$2
    "$gcc" -march=rv64ima_zicsr_zifencei -mabi=lp64 \
           -nostdlib -nostartfiles -mno-relax -Wl,--no-relax \
           -T "$here/link.ld" -o "$here/$out" "$src"
    echo "built: $here/$out"
}

if [[ "${1:-}" == "--no-oob" ]]; then
    sed 's/^    jalr    x0, 0(x0).*/    nop                     # 对照组：去掉 PA=0 取指激励/' \
        "$here/e1refill_poison.S" > "$here/e1refill_nooob.S"
    build "$here/e1refill_nooob.S" e1refill_nooob.elf
else
    build "$here/e1refill_poison.S" e1refill_poison.elf
fi
