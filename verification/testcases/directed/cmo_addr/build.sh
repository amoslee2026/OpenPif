#!/usr/bin/env bash
# build.sh — 按行/单点 CMO 用例的构建入口（覆盖率语料与 run.sh 共用）
#
# 为什么需要它：coverage_report.sh 的 directed 语料 = 用例目录下的 *.elf（先跑
# 各例 build.sh）。本用例原先只在 run.sh 里现编到 $OUT，覆盖率通道看不到，
# 于是 `rtl/l1d/openpif_l1d_inval_all.sv` / `rtl/frontend/openpif_l1i_inval.sv`
# 的维护引擎 FSM 长期 0 覆盖。
#
# 与 run.sh 的编译口径一致：-march=rv64i_zicsr -mabi=lp64 -nostdlib -nostartfiles
# -mno-relax -Wl,--no-relax + 本目录 link.ld（自修改代码桩按 4 B 布局写死）。
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh" 2>/dev/null || true
TC=${QY_TOOLCHAIN:-}
[ -n "$TC" ] || { echo "QY_TOOLCHAIN 未设置（source utils/paths.sh）" >&2; exit 3; }
GCC=$TC/bin/riscv64-unknown-elf-gcc
[ -x "$GCC" ] || { echo "toolchain not found: $GCC" >&2; exit 3; }

for c in cmo_addr cmo_addr_nocsr; do
    [ -f "$here/$c.S" ] || continue
    "$GCC" -march=rv64i_zicsr -mabi=lp64 -nostdlib -nostartfiles -mno-relax \
        -Wl,--no-relax -T "$here/link.ld" -o "$here/$c.elf" "$here/$c.S"
    echo "built: $here/$c.elf"
done
