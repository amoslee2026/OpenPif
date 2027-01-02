#!/usr/bin/env bash
# m1_fencei_basic 构建脚本：.S → ELF → 32-bit hex。
#
# 与其它用例不同，本用例的 golden **不由 ISS 生成**：本仓 ISS 是单核模型，
# 无法表达「4 hart 屏障 + 8 路并发 refill」的执行序。首版 signature 由 RTL 产物
# 固化，判据本身是**程序内自检**（16 个字逐字比对 + done 标志）+ 固化 signature
# 的回归防变。
#
# 并发度判据（MLP）不在 signature 里：它由 RTL 的仿真探针打印
#   [busif][G1] MLP max = N (refill tags in flight)
# 见 README.md 的「判据」。
#
# 用法：
#   ./build.sh            # 只重新生成 hex
#   ./build.sh --golden   # 用 RTL 跑一次并把 signature 固化为 expected.txt
#
# 工具链解析顺序：$RISCV_PREFIX → PATH 中的 riscv64-unknown-elf-*
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m1_fencei_basic"
elf="$here/$name.elf"
bin="$here/$name.bin"
hex="$here/$name.hex"
sig="$here/expected.txt"
src="$here/$name.S"
# 对照构建（FENCEI_OFF=1）：把被测的那一条 `fence.i` 换成 `nop` 再编译，
#   同一用例只差这一条指令 —— 用来证明判据的判别力。
if [[ "${FENCEI_OFF:-0}" == "1" ]]; then
    src="$here/_ctl_no_fencei.S"
    sed 's/^    fence\.i.*/    nop                                # [CTL] fence.i 换成 nop/' \
        "$here/$name.S" > "$src"
    echo "[ctl] 对照构建：fence.i → nop（$src）"
fi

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

"${prefix}gcc" -march=rv64ia -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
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
    log="$(mktemp)"
    bash "$root/utils/rtl_sim.sh" --case "$here" --top openpif_cluster --clean 2>&1 | tee "$log"
    # 只在程序内自检 PASS（tohost=1）时固化：否则会把失败现场固化成「golden」
    if ! rg -q "RESULT $name PASS" "$log"; then
        echo "error: RTL 未 PASS（tohost != 1），拒绝固化 expected.txt（见上方 RESULT/REASON）" >&2
        exit 1
    fi
    cp -f "$root/logs/sim/$name/signature.txt" "$sig"
    echo "expected.txt 已由 RTL 产物固化（$sig）"
fi
