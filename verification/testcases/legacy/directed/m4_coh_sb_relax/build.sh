#!/usr/bin/env bash
# m4_coh_sb_relax 构建脚本：.S → ELF → 32-bit hex。
#
# 与其它用例不同，本用例的 golden **不是竞态快照**：签名只固定「RVWMO 禁止项
# (0,0) 是否出现」这一个确定性字（`sig[0] = 1`），因此**手工固定**、与具体 RTL
# 的竞态取值无关（本仓 ISS 是单核模型，也无法表达 4 hart 执行序）。
# 判据本体是程序内自检 `!(res0 == 0 && res1 == 0)`（见 README.md）。
#
# 用法：
#   ./build.sh            # 只重新生成 hex（expected.txt 不随之变化）
#   ./build.sh --golden   # 用 RTL 跑一次把 signature 写回 expected.txt（仅在
#                         #   确认签名仍为确定性的 sig[0]=1 之后才用）
#
# 工具链解析顺序：$RISCV_PREFIX → PATH 中的 riscv64-unknown-elf-*
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m4_coh_sb_relax"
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
    echo "== 跑 RTL（openpif_cluster）固化 signature =="
    bash "$root/utils/rtl_sim.sh" --case "$here" --top openpif_cluster --clean
    cp -f "$root/logs/sim/$name/signature.txt" "$sig"
    echo "expected.txt 已由 RTL 产物固化（$sig）"
fi
