#!/usr/bin/env bash
# m4_crcu8 构建脚本：.S → ELF → 32-bit hex（供 harness 装载），
# 并用 Go ISS（models/iss/cmd/openpifiss）生成 golden signature（expected.txt）。
#
# 用法：
#   ./build.sh              # 重新生成 m4_crcu8.hex + expected.txt
#   ./build.sh --hex-only   # 只从 .S 重新生成 hex，不跑 ISS
#
# 工具链解析顺序：$RISCV_PREFIX（如 .../bin/riscv64-unknown-elf-）
#   → PATH 中的 riscv64-unknown-elf-* → $HOME/thead/refs_tools 的 厂商 A V2.8.1。
#
# 说明：th.crcu8 是自研编码（spec/ip/isa.md §2.18），工具链没有助记符，
# 用例用 `.word` 写死编码，因此 -march 只需 rv64i_zicsr。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"    # m4_crcu8 → directed → legacy → testcases → 仓根
name="m4_crcu8"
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
    local cand="${HOME}/thead/refs_tools/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V2.8.1/bin/riscv64-unknown-elf-"
    if [[ -x "${cand}gcc" ]]; then
        echo "$cand"
        return
    fi
    echo ""
}

prefix="$(find_prefix)"
if [[ -z "$prefix" ]]; then
    echo "error: 未找到 riscv64-unknown-elf 工具链；仓内已提交 $name.hex/expected.txt，" >&2
    echo "       可设置 RISCV_PREFIX 后重跑本脚本。" >&2
    exit 1
fi

# 工具链自带的 compat 库（若存在）需要显式 LD_LIBRARY_PATH
compat_lib="$(dirname "$prefix")/../../compat/mpfr-4.2.1/lib"
if [[ -d "$compat_lib" ]]; then
    export LD_LIBRARY_PATH="$compat_lib${LD_LIBRARY_PATH:-}"
fi

assemble() {
    "${prefix}gcc" -march=rv64i_zicsr -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
        -T "$here/link.ld" -o "$elf" "$src"
}

gen_hex() {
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
}

# ISS 先写到临时文件：只有 ISS 正常结束时才用它覆盖 expected.txt，
# 避免用超时/崩溃的输出污染 golden。
run_iss() {
    local rc=0
    timeout 240 go -C "$root/models/iss" run ./cmd/openpifiss \
        --elf "$elf" --mem-base 0x80000000 --mem-size 0x100000 \
        --tohost 0x80001000 --sig-range 0x80002000:0x80002080 \
        --max-insn 100000 --sig "$sig.tmp" --quiet || rc=$?
    return $rc
}

assemble
gen_hex

if [[ "${1:-}" == "--hex-only" ]]; then
    echo "built $hex (ISS skipped)"
    exit 0
fi

if run_iss; then
    mv -f "$sig.tmp" "$sig"
    echo "ISS: PASS"
    echo "built $hex, $sig"
    exit 0
fi

echo "error: ISS 未通过（用例本身或 ISS 有回归）；保留既有 expected.txt" >&2
echo "built $hex（未更新 expected.txt）"
exit 1
