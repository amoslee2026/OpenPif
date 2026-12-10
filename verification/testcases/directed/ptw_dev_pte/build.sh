#!/usr/bin/env bash
# ptw_dev_pte 构建脚本：.S → ELF（无 hex/golden：本用例走 core harness 跑 ELF）
#
# 用法: ./build.sh              # 两档自检版 → ptw_dev_pte.elf（A/B 档都判 PASS）
#       ./build.sh --strict-b   # 严格 B 档 → ptw_dev_pte_strictb.elf（只认 cause 5；
#                               #   A 档按设计会红，B 档落地后当硬判回归用）
# 工具链：$RISCV_PREFIX 或 PATH 里的 riscv64-unknown-elf-gcc，或 utils/paths.sh 的 QY_TOOLCHAIN
#
# -march 固定 rv64ima（**不带 C**）：本用例是 PTW 走查口径的最小回归，代码布局
#   必须稳定 —— RVC 会把 32 bit 指令压到 2 B 边界，触发 TB 的 fetch-stream
#   检查器在 64 B 组尾的边界判定（与用例要验的 PTW 口径无关）。同 m1_boot 的口径。
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
patch_ld="$here/link.ld"
src="$here/ptw_dev_pte.S"
elf="$here/ptw_dev_pte.elf"
extra_cflags=""
case "${1:-}" in
    "")            ;;
    --strict-b)    elf="$here/ptw_dev_pte_strictb.elf"; extra_cflags="-DSTRICT_B" ;;
    *) echo "用法: $0 [--strict-b]" >&2; exit 2 ;;
esac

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
       $extra_cflags -T "$patch_ld" -o "$elf" "$src"
echo "built: $elf"
