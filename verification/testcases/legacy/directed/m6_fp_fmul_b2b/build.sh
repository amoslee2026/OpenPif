#!/usr/bin/env bash
# build.sh —— m6_* 定向用例的独立重建入口（.S → ELF）。
#
# 注意：`utils/regress_legacy.sh` 只从本文件解析 `-march`/`-mabi`（用例的真源），
# 不执行本脚本；ELF 由回归脚本自己用同一对 -march/-mabi 汇编。
#
# 用法：./build.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
name="$(basename "$here")"
CC="${RISCV_CC:-$(command -v riscv64-unknown-elf-gcc || true)}"
[ -n "$CC" ] || CC="$QY_TOOLCHAIN/bin/riscv64-unknown-elf-gcc"
"$CC" -march=rv64ifd_zfh_zicsr -mabi=lp64 -nostdlib -nostartfiles -mno-relax \
      -Wl,--no-relax -T "$here/link.ld" -o "$here/$name.elf" "$here/$name.S"
echo "built: $here/$name.elf"
