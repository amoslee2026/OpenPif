#!/usr/bin/env bash
# m1_load_ext 构建脚本：.S → ELF → 32-bit hex（供 Verilator/VCS harness 装载），
# 并用 Go ISS（models/iss/cmd/openpifiss）生成 golden signature（expected.txt）。
#
# 用法：
#   ./build.sh              # 重新生成 m1_load_ext.hex + expected.txt（ISS 生成）
#   ./build.sh --hex-only   # 只从 .S 重新生成 hex，不跑 ISS
#
# golden 的**规范基准**写在下面的 SPEC_WORDS 里（RISC-V 规范手算），
# ISS 生成完会与之逐字比对：ISS 若与本用例的规范期望不一致，直接报错退出，
# 不把错误的 ISS 输出当 golden —— 这样 RTL/ISS 谁错都不会被“迁就”。
#
# 工具链解析顺序：$RISCV_PREFIX → PATH 中的 riscv64-unknown-elf-*
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
elf="$here/m1_load_ext.elf"
bin="$here/m1_load_ext.bin"
hex="$here/m1_load_ext.hex"
sig="$here/expected.txt"
src="$here/m1_load_ext.S"

# 6 个 64-bit 结果（规范值）按 32-bit 字展开，小端：低字在前。
SPEC_WORDS=(
    ffffff80 ffffffff      # w0 lb  = 0xffff_ffff_ffff_ff80
    00000080 00000000      # w1 lbu = 0x0000_0000_0000_0080
    ffff8000 ffffffff      # w2 lh  = 0xffff_ffff_ffff_8000
    00008000 00000000      # w3 lhu = 0x0000_0000_0000_8000
    80008000 ffffffff      # w4 lw  = 0xffff_ffff_8000_8000
    80008000 00000000      # w5 lwu = 0x0000_0000_8000_8000
)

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
    echo "error: 未找到 riscv64-unknown-elf 工具链；仓内已提交 m1_load_ext.hex/expected.txt，" >&2
    echo "       可设置 RISCV_PREFIX 后重跑本脚本。" >&2
    exit 1
fi

compat_lib="$(dirname "$prefix")/../../compat/mpfr-4.2.1/lib"
if [[ -d "$compat_lib" ]]; then
    export LD_LIBRARY_PATH="$compat_lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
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

# ISS 先写临时文件，校验通过后才覆盖 expected.txt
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

if (( iss_rc != 0 || iss_sig == 0 )); then
    rm -f "$sig.tmp"
    echo "error: ISS 运行失败（rc=$iss_rc）；不更新 expected.txt" >&2
    [[ -f "$sig" ]] && echo "       保留既有 $sig" >&2
    exit 1
fi

# ---- 规范基准校验：ISS 的前 12 个字必须等于 SPEC_WORDS ----
mapfile -t iss_words < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$sig.tmp" | grep -v '^$')
bad=0
for i in "${!SPEC_WORDS[@]}"; do
    if [[ "${iss_words[$i]:-MISSING}" != "${SPEC_WORDS[$i]}" ]]; then
        echo "error: ISS 第 $((i/2)) 个 64-bit 结果（字 $i）与规范值不符：" >&2
        echo "       iss=${iss_words[$i]:-MISSING}  spec=${SPEC_WORDS[$i]}" >&2
        bad=1
    fi
done
if (( bad )); then
    echo "error: ISS 与 RISC-V 规范不一致；expected.txt 未更新。" >&2
    head -12 "$sig.tmp" >&2
    exit 1
fi

mv -f "$sig.tmp" "$sig"
echo "ISS: PASS（6 个结果与规范值一致）"
echo "built $hex, $sig"
