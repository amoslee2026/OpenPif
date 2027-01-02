#!/usr/bin/env bash
# m4_fmaacc 构建脚本：.S → ELF（供 regress_legacy.sh 与手工复现）。
# 注意：`utils/regress_legacy.sh` 从本文件的 `-march=`/`-mabi=` 提取编译口径
# （FP 用例必须带 F/D；默认的 rv64imac 会汇编失败），所以 gcc 行要保持可见。
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m4_fmaacc"

if [ -n "${RISCV_PREFIX:-}" ]; then
    prefix="$RISCV_PREFIX"
elif command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
    prefix="riscv64-unknown-elf-"
else
    prefix="${QY_TOOLCHAIN:-$HOME/thead/refs_tools/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V2.8.1}/bin/riscv64-unknown-elf-"
fi

"${prefix}gcc" -march=rv64imafdc_zicsr -mabi=lp64 -nostdlib -nostartfiles -mno-relax \
    -Wl,--no-relax -T "$here/link.ld" -o "$here/$name.elf" "$here/$name.S"
echo "[build] $here/$name.elf"
