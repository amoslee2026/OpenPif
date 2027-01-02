#!/usr/bin/env bash
# m3_pic_core 构建脚本：.S → ELF → 32-bit hex（+ 可选固化 signature）。
#
# 用法：
#   ./build.sh            # 只重新生成 hex
#   ./build.sh --golden   # 跑一次 RTL（Verilator，top=openpif_core_pic）固化 expected.txt
#
# golden 说明：本仓 ISS 不建模 PLIC/CLINT 的 MMIO 寄存器面（也没有 APB 主），
# 无法生成该用例的 golden；判据是**程序内协议自检**（claim id、mcause、MEIP
# 回落等），expected.txt 由 RTL 产物固化，只用于回归防变。
#
# 工具链解析顺序：$RISCV_PREFIX → PATH 中的 riscv64-unknown-elf-*
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m3_pic_core"
elf="$here/$name.elf"
bin="$here/$name.bin"
hex="$here/$name.hex"
sig="$here/expected.txt"
src="$here/$name.S"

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
    echo "error: 未找到 riscv64-unknown-elf 工具链；仓内已提交 $name.hex，可设置 RISCV_PREFIX 后重跑" >&2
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

if [[ "${1:-}" == "--golden" ]]; then
    echo "== 跑 RTL（top=openpif_core_pic，USE_RTL_PIC=1）固化 signature =="
    bash "$root/utils/rtl_sim.sh" --case "$here" --clean
    cp -f "$root/logs/sim/$name/signature.txt" "$sig"
    echo "expected.txt 已由 RTL 产物固化（$sig）"
fi
