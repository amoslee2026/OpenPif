#!/usr/bin/env bash
# m5_bpu 构建脚本：.S → ELF → 32-bit hex，并用 Go ISS（models/iss/cmd/openpifiss）
# 生成 golden signature（expected.txt）。
#
# 用法：
#   bash build.sh              # 重新生成 m5_bpu.hex + expected.txt
#   bash build.sh --hex-only   # 只从 .S 重新生成 hex（跳过 ISS）
#   bash build.sh --check      # 只校验：工具链汇编产物 == gen_hex.py 产物
#
# 双源一致性：`m5_bpu.hex` 以工具链汇编 `m5_bpu.S` 为准；`gen_hex.py`（手写
# 迷你汇编器，无工具链环境下的原始来源）用同一编码表独立生成一份，本脚本
# 每次都交叉校验，二者不一致即报错退出。
#
# 工具链解析：$RISCV_PREFIX（如 .../bin/riscv-none-elf-）→ PATH 中的
#   riscv-none-elf-gcc → riscv64-unknown-elf-gcc。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
work="$root/logs/tmp/m5_bpu"
elf="$here/m5_bpu.elf"
bin="$here/m5_bpu.bin"
hex="$here/m5_bpu.hex"
sig="$here/expected.txt"
src="$here/m5_bpu.S"
mkdir -p "$work"

find_prefix() {
    if [[ -n "${RISCV_PREFIX:-}" ]]; then
        echo "$RISCV_PREFIX"; return
    fi
    if command -v riscv-none-elf-gcc >/dev/null 2>&1; then
        echo "riscv-none-elf-"; return
    fi
    if command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
        echo "riscv64-unknown-elf-"; return
    fi
    echo ""
}

prefix="$(find_prefix)"
if [[ -z "$prefix" ]]; then
    echo "error: 未找到 RISC-V 工具链；仓内已提交 m5_bpu.hex/expected.txt，" >&2
    echo "       设置 RISCV_PREFIX 后重跑本脚本即可重新生成。" >&2
    exit 1
fi

# 工具链自带的 compat 库（若存在）需要显式 LD_LIBRARY_PATH
compat_lib="$(dirname "$prefix")/../compat/mpfr-4.2.1/lib"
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

# gen_hex.py 独立生成的同一份镜像，用于交叉校验（写临时文件，不覆盖 hex）。
cross_check() {
    local ref="$work/gen_hex.hex"
    python3 "$here/gen_hex.py" --out "$ref" >/dev/null
    if ! cmp -s "$ref" "$hex"; then
        echo "[m5_bpu] ERROR: 工具链汇编产物与 gen_hex.py 编码表不一致" >&2
        diff -u "$ref" "$hex" | head -20 >&2 || true
        exit 1
    fi
    echo "[m5_bpu] cross-check: 工具链 .S 汇编 == gen_hex.py 编码表"
}

assemble
gen_hex
cross_check

if [[ "${1:-}" == "--check" || "${1:-}" == "--hex-only" ]]; then
    echo "built $hex (${1}: ISS skipped)"
    exit 0
fi

# ISS 先写 .tmp，只有正常结束才覆盖 expected.txt（避免超时/崩溃污染 golden）。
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
