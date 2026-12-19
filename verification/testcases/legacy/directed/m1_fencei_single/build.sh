#!/usr/bin/env bash
# =============================================================================
# m1_fencei_single 构建：`.S` → hex（+ 可选 ISS golden）
#
# 与其它 directed 用例的差别（**只此一处**）：本机可能没有 RISC-V 工具链。
#   本脚本的两条路径产出**同一串指令**：
#   1) 有 `riscv64-unknown-elf-gcc`（$RISCV_PREFIX 或 PATH）⇒ 正常汇编/objcopy；
#   2) 没有 ⇒ 用 `gen_hex.py`（本目录，逐条对应 `.S`）生成 hex，并显式提示。
#   两条路径都不改判据：`ooo_gate.sh` 只吃 hex，用例的判据在 `_start` 里自检。
#
# 用法:
#   ./build.sh              # 生成 m1_fencei_single.hex（必要时用 ISS 刷新 expected.txt）
#   ./build.sh --hex-only   # 只生成 hex
#
# @spec-ref: spec/ip/isa.md（FENCE.I）
# =============================================================================
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
src="$here/m1_fencei_single.S"
hex="$here/m1_fencei_single.hex"
elf="$here/m1_fencei_single.elf"
bin="$here/m1_fencei_single.bin"
hex_only=0
[[ "${1:-}" == "--hex-only" ]] && hex_only=1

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
    echo "[m1_fencei_single] 未找到 riscv64-unknown-elf 工具链 ⇒ 用 gen_hex.py 生成 hex"
    echo "[m1_fencei_single] （gen_hex.py 与本用例 .S 逐条对应；有工具链时会走 gcc 路径交叉验证）"
    python3 "$here/gen_hex.py" --out "$hex"
    exit 0
fi

"${prefix}gcc" -march=rv64ima_zicsr -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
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
echo "[m1_fencei_single] wrote $hex（gcc 路径）"

# gcc 路径下交叉校验：hex 必须与 gen_hex.py 的产物逐条相同（防 .S 与脚本漂移）
tmp="$(mktemp)"
python3 "$here/gen_hex.py" --out "$tmp" >/dev/null
if ! cmp -s "$tmp" "$hex"; then
    echo "[m1_fencei_single] error: gcc 产物与 gen_hex.py 不一致（.S 与脚本已漂移）" >&2
    diff -u "$tmp" "$hex" >&2 || true
    rm -f "$tmp"
    exit 1
fi
rm -f "$tmp"
echo "[m1_fencei_single] gcc 产物与 gen_hex.py 一致 ✓"

if (( ! hex_only )) && [[ -x "$root/models/iss/openpif_iss" ]]; then
    "$root/models/iss/openpif_iss" --elf "$elf" --sig-base 0x80002000 --sig-size 32 \
        --sig-out "$here/expected.txt" >/dev/null
    echo "[m1_fencei_single] expected.txt 已由 ISS 刷新"
fi
