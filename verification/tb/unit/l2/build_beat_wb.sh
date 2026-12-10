#!/usr/bin/env bash
# build_beat_wb.sh — 生成 I-86 复现 ELF（verification/tb/unit/l2/m3_l2_beat_wb.elf）
#
# 用法：RISCV_PREFIX=/path/to/riscv64-unknown-elf- ./build_beat_wb.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
prefix="${RISCV_PREFIX:-riscv64-unknown-elf-}"
out="$here/m3_l2_beat_wb.elf"
"${prefix}gcc" -march=rv64i_zicsr -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
    -T "$here/m3_l2_beat_wb.ld" -o "$out" "$here/m3_l2_beat_wb.S"
echo "$out"
