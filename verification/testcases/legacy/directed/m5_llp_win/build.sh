#!/usr/bin/env bash
# m5_llp_win 构建脚本：.S → ELF → 32-bit hex。
#
# 本用例的 golden **不由 ISS 生成**：ISS 是单核模型，且 LLP 分流窗口是
# cluster 层的接线（`LLP_EN=1` + 运行期窗口端口），单核模型无法表达。
# 首版 signature 由 RTL 产物固化（`--golden`），判据本身是**程序内自检**
# （见 .S 文件头的 T1..T4）+ 固化 signature 的回归防变。
#
# 用法：
#   ./build.sh            # 只重新生成 hex
#   ./build.sh --golden   # 跑一次 m5_llp_win（cluster unit TB）固化 expected.txt
#
# 工具链解析顺序：$RISCV_PREFIX → PATH 中的 riscv64-unknown-elf-*
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m5_llp_win"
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

"${prefix}gcc" -march=rv64izicsr -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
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
    echo "== 跑 cluster unit TB（N_HART=2, LLP_EN=1）固化 signature =="
    out="$root/logs/unit/cluster_llp"
    mkdir -p "$out"
    bash "$root/verification/tb/unit/run_cluster_llp.sh" --hex "$hex" --sig-out "$out/signature.txt" \
        > "$out/golden.log" 2>&1 || { echo "error: RTL 跑失败，见 $out/golden.log" >&2; exit 1; }
    cp -f "$out/signature.txt" "$sig"
    echo "expected.txt 已由 RTL 产物固化（$sig）"
fi
