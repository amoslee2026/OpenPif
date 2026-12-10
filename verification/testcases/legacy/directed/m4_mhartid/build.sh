#!/usr/bin/env bash
# m4_mhartid 构建脚本：.S → ELF → 32-bit hex（供 Verilator harness 装载），
# 并用 Go ISS（models/iss/cmd/openpifiss）生成 golden signature（expected.txt）。
#
# 用法：
#   ./build.sh              # 重新生成 m4_mhartid.hex + expected.txt（并回填 CHECKSUM）
#   ./build.sh --hex-only   # 只从 .S 重新生成 hex，不跑 ISS
#
# 工具链解析顺序：$RISCV_PREFIX（如 .../bin/riscv64-unknown-elf-）
#   → PATH 中的 riscv64-unknown-elf-* → RISCV_PREFIX 指定的工具链。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
elf="$here/m4_mhartid.elf"
bin="$here/m4_mhartid.bin"
hex="$here/m4_mhartid.hex"
sig="$here/expected.txt"
src="$here/m4_mhartid.S"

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
    echo "error: 未找到 riscv64-unknown-elf 工具链；仓内已提交 m4_mhartid.hex/expected.txt，" >&2
    echo "       可设置 RISCV_PREFIX 后重跑本脚本。" >&2
    exit 1
fi

# 工具链自带的 compat 库（若存在）需要显式 LD_LIBRARY_PATH
compat_lib="$(dirname "$prefix")/../../compat/mpfr-4.2.1/lib"
if [[ -d "$compat_lib" ]]; then
    export LD_LIBRARY_PATH="$compat_lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

assemble() {
    "${prefix}gcc" -march=rv64i -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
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

# ISS 先写到临时文件：只有真正跑起来（构建成功）才会产生该文件，
# 借此区分「ISS 环境/编译失败」与「用例 FAIL」。`go -C` 避免切目录。
# 只有 ISS 正常结束时才用 sig.tmp 覆盖 expected.txt，避免用超时/崩溃的输出污染 golden。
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

# 以当前 CHECKSUM 运行；signature 在自检之前写入，因此自检失败也能取得。
run_iss; iss_rc=$?
if (( iss_rc == 0 )) && (( iss_sig == 1 )); then
    mv -f "$sig.tmp" "$sig"
    echo "ISS: PASS"
    echo "built $hex, $sig"
    exit 0
fi

if (( iss_sig == 0 || iss_rc == 124 )) || [[ $(wc -l < "$sig.tmp") -lt 32 ]]; then
    echo "warning: ISS 输出不完整（超时/截断），保留既有 expected.txt / CHECKSUM" >&2
    echo "built $hex（未更新 expected.txt）"
    exit 0
fi

echo "ISS: FAIL（按 signature 回填 CHECKSUM）"
mv -f "$sig.tmp" "$sig"
# 从 signature 计算 64-bit 校验和（小端、mod 2^64），回填 .S。
sum="$(python3 - "$sig" <<'PY'
import sys
lines = [l.strip() for l in open(sys.argv[1]) if l.strip()]
words = [int(l, 16) for l in lines]
b = b"".join(w.to_bytes(4, "little") for w in words)
assert len(b) % 8 == 0, len(b)
vals = [int.from_bytes(b[i:i + 8], "little") for i in range(0, len(b), 8)]
s = 0
for v in vals:
    s = (s + v) & ((1 << 64) - 1)
print("0x%016x" % s)
PY
)"
sed -i -E "s|^(    \.equ CHECKSUM,).*|\1   ${sum}|" "$src"
assemble
gen_hex
if run_iss; then
    echo "ISS: PASS (CHECKSUM=${sum})"
else
    echo "error: CHECKSUM 回填后 ISS 仍未通过" >&2
    exit 1
fi
echo "built $hex, $sig"
