#!/usr/bin/env bash
# m1_store_mix 构建脚本：.S → ELF → 32-bit hex（供 Verilator harness 装载）。
#
# 本用例**自带期望值**（.data 里的 exp_* 常量，由 harness 直接写入 RAM，不走核的
# store 路径），因此不依赖 Go ISS，也不生成 expected.txt：
# 判据是程序内逐字节比对 + tohost 退出码。
#
# 工具链解析顺序：$RISCV_PREFIX（如 .../bin/riscv64-unknown-elf-）
#   → PATH 中的 riscv64-unknown-elf-*。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
elf="$here/m1_store_mix.elf"
bin="$here/m1_store_mix.bin"
hex="$here/m1_store_mix.hex"
src="$here/m1_store_mix.S"

find_prefix() {
    if [[ -n "${RISCV_PREFIX:-}" ]]; then
        echo "$RISCV_PREFIX"
        return
    fi
    if command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
        echo "riscv64-unknown-elf-"
        return
    fi
    echo ""
}

prefix="$(find_prefix)"
if [[ -z "$prefix" ]]; then
    echo "error: 未找到 riscv64-unknown-elf 工具链（设置 RISCV_PREFIX 后重跑）" >&2
    exit 1
fi

compat_lib="$(dirname "$prefix")/../../compat/mpfr-4.2.1/lib"
if [[ -d "$compat_lib" ]]; then
    export LD_LIBRARY_PATH="$compat_lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

"${prefix}gcc" -march=rv64i -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
    -T "$here/link.ld" -o "$elf" "$src"
"${prefix}objcopy" -O binary "$elf" "$bin"
python3 - "$bin" "$hex" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
if len(data) % 4:
    data += b"\0" * (4 - len(data) % 4)
out = ["@80000000"]
for i in range(0, len(data), 4):
    out.append("%08x" % int.from_bytes(data[i:i + 4], "little"))
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY
echo "built $hex"
