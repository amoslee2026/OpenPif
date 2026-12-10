#!/usr/bin/env bash
# build.sh — RVV 访存变体的构建入口（覆盖率语料与手工复跑共用）
#
# 为什么需要它：coverage_report.sh 的 directed 语料 = 用例目录下的 *.elf（先跑各例
# build.sh 刷新）。本用例原先只在 run.sh 里现编到 $OUT，覆盖率通道看不到它，
# 于是 `rtl/lsu/openpif_lsu_vec_mem.sv`（向量访存 FSM）与 `rtl/vector/*` 的
# 分支长期 0 覆盖。这里把 4 个变体编到用例目录（ELF 被 .gitignore 忽略）。
#
# 与 run.sh 的编译口径逐字一致：-march=rv64gcv_zicsr -mabi=lp64d -nostdlib
# -nostartfiles + 本目录 link.ld；ELF 的 tohost 约定仍是 0x8000_1000。
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh" 2>/dev/null || true
TC=${QY_TOOLCHAIN:-}
[ -n "$TC" ] || { echo "QY_TOOLCHAIN 未设置（source utils/paths.sh）" >&2; exit 3; }
GCC=$TC/bin/riscv64-unknown-elf-gcc
[ -x "$GCC" ] || { echo "toolchain not found: $GCC" >&2; exit 3; }

for c in rvv_strided rvv_indexed rvv_segment rvv_ffo; do
    [ -f "$here/$c.S" ] || continue
    "$GCC" -march=rv64gcv_zicsr -mabi=lp64d -nostdlib -nostartfiles \
        -T "$here/link.ld" -o "$here/$c.elf" "$here/$c.S"
    echo "built: $here/$c.elf"
done
