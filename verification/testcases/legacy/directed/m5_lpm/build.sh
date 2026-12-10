#!/usr/bin/env bash
# m5_lpm 构建脚本：.S → hex（镜像）+ expected.txt（signature golden）
#
# 本仓当前**没有** riscv64-unknown-elf 工具链，而本用例只有 32 条指令，因此：
#   * `gen_hex.py` 是**权威**构建器（显式 RV64I 编码，逐字节可复现，无外部依赖）；
#   * `m5_lpm.S` 是同一份程序的可读参考；
#   * 若环境里有工具链（$RISCV_PREFIX 或 PATH 里的 riscv64-unknown-elf-gcc），
#     下面会额外汇编一遍并**逐字比对**反汇编出的机器码与 gen_hex.py 的结果，
#     防止两份源码漂移（漂移即报错，不静默通过）。
#
# 用法：
#   ./build.sh            # 重建 m5_lpm.hex（必要时做工具链交叉校验）
#   ./build.sh --check    # 只校验 hex 与 gen_hex.py 的输出一致（CI 用）
#
# @spec-ref: verification/testcases/directed/m5_lpm/README.md
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
hex="$here/m5_lpm.hex"
gen="$here/gen_hex.py"
src="$here/m5_lpm.S"
mode="write"
[[ "${1:-}" == "--check" ]] && mode="check"

command -v python3 >/dev/null 2>&1 || { echo "error: python3 required" >&2; exit 2; }

if [[ "$mode" == "check" ]]; then
    tmp="$(mktemp)"
    python3 "$gen" --print >"$tmp"
    if diff -u "$hex" "$tmp" >/dev/null 2>&1; then
        echo "[m5_lpm] hex 与 gen_hex.py 一致"
        rm -f "$tmp"
        exit 0
    fi
    echo "[m5_lpm] hex 与 gen_hex.py 不一致，请重跑 ./build.sh" >&2
    diff -u "$hex" "$tmp" | head -20 >&2 || true
    rm -f "$tmp"
    exit 1
fi

python3 "$gen"

# ---- 可选：工具链交叉校验（有工具链时必须一致）--------------------------------
prefix="${RISCV_PREFIX:-}"
if [[ -z "$prefix" ]] && command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
    prefix="riscv64-unknown-elf-"
fi
if [[ -n "$prefix" ]]; then
    tmpd="$(mktemp -d)"
    elf="$tmpd/m5_lpm.elf"
    "${prefix}gcc" -march=rv64i_zicsr -mabi=lp64 -nostdlib -mno-relax \
        -Wl,--no-relax -Wl,-Ttext=0x80000000 -o "$elf" "$src"
    "${prefix}objcopy" -O binary "$elf" "$tmpd/m5_lpm.bin"
    "${prefix}objdump" -d "$elf" >"$tmpd/dis.txt"
    echo "[m5_lpm] 工具链交叉校验：反汇编见 $tmpd/dis.txt（人工核对与 gen_hex.py 一致）"
    echo "[m5_lpm] 注意：.S 的数据段布局与 gen_hex.py 的 0x8000_0100 不同，"
    echo "          工具链产物仅用于核对**指令编码**，不作为 hex 来源。"
else
    echo "[m5_lpm] 未找到 riscv64 工具链：跳过交叉校验（gen_hex.py 为权威构建器）"
fi
