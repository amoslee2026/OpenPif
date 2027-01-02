#!/usr/bin/env bash
# m3_vlsu_trap_atomic 构建脚本：.S → ELF → 32-bit hex（供 Verilator/VCS harness 装载），
# 并用 Go ISS（models/iss/cmd/openpifiss）生成 golden signature（expected.txt）。
#
# 与 m2_muldiv/build.sh 的差别：`-march=rv64gcv_zicsr -mabi=lp64d`（需要带 RVV 1.0
# 的汇编器；本机 xpack GCC 15.2 实测可用，riscv64-unknown-elf 亦同）。
#
# 用法：
#   ./build.sh              # 重新生成 m3_vlsu_trap_atomic.hex + expected.txt
#   ./build.sh --hex-only   # 只从 .S 重新生成 hex，不跑 ISS
#
# 工具链解析顺序：$RISCV_PREFIX（如
#   ${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1/bin/riscv-none-elf-）
#   → PATH 中的 riscv64-unknown-elf-*。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m3_vlsu_trap_atomic"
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
    echo "error: 未找到 riscv64-unknown-elf 工具链；可设置 RISCV_PREFIX 后重跑本脚本。" >&2
    exit 1
fi

# 工具链自带的 compat 库（若存在）需要显式 LD_LIBRARY_PATH
compat_lib="$(dirname "$prefix")/../../compat/mpfr-4.2.1/lib"
if [[ -d "$compat_lib" ]]; then
    export LD_LIBRARY_PATH="$compat_lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

assemble() {
    "${prefix}gcc" -march=rv64gcv_zicsr -mabi=lp64d -nostdlib -mno-relax \
        -Wl,--no-relax -T "$here/link.ld" -o "$elf" "$src"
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
# 避免超时/崩溃/回归中的 ISS 输出污染 golden。`go -C` 避免切目录。
iss_rc=0
iss_sig=0
run_iss() {
    local rc=0
    timeout 240 go -C "$root/models/iss" run ./cmd/openpifiss \
        --elf "$elf" --mem-base 0x80000000 --mem-size 0x100000 \
        --tohost 0x80001000 --sig-range 0x80002000:0x80002080 \
        --max-insn 100000 --sig "$sig.tmp" --quiet || rc=$?
    [[ -f "$sig.tmp" ]] && iss_sig=1
    return $rc
}

assemble
gen_hex

if [[ "${1:-}" == "--hex-only" ]]; then
    echo "built $hex (ISS skipped)"
    exit 0
fi

run_iss; iss_rc=$?
if (( iss_rc == 0 )) && (( iss_sig == 1 )); then
    mv -f "$sig.tmp" "$sig"
    echo "ISS: PASS"
    echo "built $hex, $sig"
    exit 0
fi

if (( iss_sig == 0 || iss_rc == 124 )) || [[ ! -f "$sig" ]]; then
    echo "warning: ISS 不可用或首个 golden 尚未生成；保留既有 expected.txt（若存在）" >&2
    echo "built $hex（未更新 expected.txt）"
    exit 0
fi

echo "warning: ISS 运行结果为 FAIL（可能是 ISS 回归，非用例问题）；保留既有 expected.txt" >&2
echo "built $hex（未更新 expected.txt）"
exit 1
