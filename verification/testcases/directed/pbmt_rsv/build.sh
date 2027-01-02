#!/usr/bin/env bash
# pbmt_rsv 构建脚本：.S → ELF（无 hex/golden：本用例走 core harness 跑 ELF）
#
# 用法: ./build.sh
# 工具链：$RISCV_PREFIX 或 PATH 里的 riscv64-unknown-elf-gcc，或 utils/paths.sh 的 QY_TOOLCHAIN
#
# -march 固定 rv64ima（**不带 C**）：同 m1_boot / ptw_dev_pte 的口径，代码布局稳定，
# 不会触发 TB 的 fetch-stream 组尾检查。
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
src="$here/pbmt_rsv.S"
ld="$here/link.ld"
elf="$here/pbmt_rsv.elf"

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
       -T "$ld" -o "$elf" "$src"
echo "built: $elf"
