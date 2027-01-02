#!/usr/bin/env bash
# build.sh — XTheadVdot 用例的构建入口（覆盖率语料与 run.sh 共用）
#
# 为什么需要它：coverage_report.sh 的 directed 语料 = 用例目录下的 *.elf（先跑各例
# build.sh）。本用例原先只在 run.sh 里现编到 $OUT，覆盖率通道看不到；而
# `rtl/vector/*` 是当前未覆盖行最多的模块簇（vec_top/vec_fp/vu_exec 约 380 行）。
#
# 与 run.sh 的编译口径一致：-march=rv64gcv_zicsr -mabi=lp64d -nostdlib -nostartfiles
# + 本目录 link.ld；th.vmaqa* 用 `.word` 原始编码（汇编器不认助记符）。
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh" 2>/dev/null || true
TC=${QY_TOOLCHAIN:-}
[ -n "$TC" ] || { echo "QY_TOOLCHAIN 未设置（source utils/paths.sh）" >&2; exit 3; }
GCC=$TC/bin/riscv64-unknown-elf-gcc
[ -x "$GCC" ] || { echo "toolchain not found: $GCC" >&2; exit 3; }

"$GCC" -march=rv64gcv_zicsr -mabi=lp64d -nostdlib -nostartfiles \
    -T "$here/link.ld" -o "$here/vdot.elf" "$here/vdot.S"
echo "built: $here/vdot.elf"
