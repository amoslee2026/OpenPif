#!/usr/bin/env bash
# m4_cmo_ring 构建脚本：.S → ELF → 32-bit hex。
#
# 与其它多核用例一致：golden **不由 ISS 生成**（本仓 ISS 是单核模型，无法表达
# 「2 hart 并发 + 一致性风暴」的执行序）。判据本身是**程序内自检**（位图 +
# tohost）+ 固化 signature 的回归防变；`[l2][INCL_TO]` 计数由 check.sh 判。
#
# 用法：
#   ./build.sh            # 只重新生成 hex
#   ./build.sh --golden   # 用 RTL 跑一次并把 signature 固化为 expected.txt
#
# 工具链解析顺序：$RISCV_PREFIX → PATH 中的 riscv64-unknown-elf-*
#
# -march 带 M：用例用 `mul` 累加旧值平方（iam 判据的二阶矩），与 `m2_muldiv` 的
# `rv64im_zicsr` 同源，只多 A 扩展（amoadd.w）。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m4_cmo_ring"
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

if [[ "${1:-}" == "--golden" ]]; then
    # RTL 固化：先跑一次（此时 expected.txt 可能不存在 ⇒ runner 会报
    # NO-EXPECTED-FAIL，那是正常的），只有 RESULT 行是 PASS 才写 golden。
    log=/tmp/${name}_golden.log
    bash "$root/utils/rtl_sim.sh" --case "$name" --jobs 2 >"$log" 2>&1 || true
    if grep -qE '^RESULT m4_cmo_ring PASS' "$log"; then
        cp -f "$root/logs/sim/$name/signature.txt" "$sig"
        echo "[build] golden 已固化：$sig"
    else
        echo "[build] error: RTL 未 PASS，拒绝固化 golden（见 $log）" >&2
        exit 1
    fi
fi
