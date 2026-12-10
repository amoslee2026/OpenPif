#!/usr/bin/env bash
# m4_amo_coh 构建脚本：.S → ELF → 32-bit hex。
#
# 与其它用例不同，本用例的 golden **不由 ISS 生成**：本仓 ISS 是单核模型，
# 无法表达「4 hart 并发 AMO」的执行序。signature 只放**不变量**（终值、旧值总和、
# 回读、平方和），由判据值手工推出（见 README.md「signature 布局」）。
# **不要**用 `--golden` 固化：那会把当时的 RTL 行为（可能含缺陷）写进 golden。
# C2 引入多核 ISS 模型后改由 ISS 生成。
#
# -march 带 M：用例用 `mul` 累加旧值平方（4C 判据的二阶矩）；
# 与 `m2_muldiv` 的 `rv64im_zicsr` 同源，只多 A 扩展（amoadd.w）。
#
# 用法：
#   ./build.sh            # 只重新生成 hex
#   ./build.sh --golden   # 用 RTL 跑一次并把 signature 固化为 expected.txt
#
# 工具链解析顺序：$RISCV_PREFIX → PATH 中的 riscv64-unknown-elf-*
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m4_amo_coh"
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

"${prefix}gcc" -march=rv64ima -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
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
    echo "== 跑 RTL（openpif_cluster）固化 signature =="
    bash "$root/utils/rtl_sim.sh" --case "$here" --top openpif_cluster --clean
    cp -f "$root/logs/sim/$name/signature.txt" "$sig"
    echo "expected.txt 已由 RTL 产物固化（$sig）"
fi
