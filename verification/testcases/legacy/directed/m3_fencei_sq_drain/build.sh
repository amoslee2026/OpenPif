#!/usr/bin/env bash
# m3_fencei_sq_drain 构建脚本：.S → ELF → 32-bit hex（供 Verilator harness 装载），
# 并用 Go ISS（models/iss/cmd/openpifiss）生成 golden signature（expected.txt）。
#
# 用法：
#   ./build.sh              # 重新生成 .hex + expected.txt
#   ./build.sh --hex-only   # 只重新生成 hex，不跑 ISS
#
# 工具链解析顺序：$RISCV_PREFIX（如 .../bin/riscv64-unknown-elf-）
#   → PATH 中的 riscv64-unknown-elf-*。
# 本机无工具链时：仓内已提交 m3_fencei_sq_drain.hex / expected.txt，可直接跑仿真；
# 需要改 .S 时再到有工具链的机器上跑本脚本（与 m2_{issue,bpu,ooo,exc} 同口径）。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
elf="$here/m3_fencei_sq_drain.elf"
bin="$here/m3_fencei_sq_drain.bin"
hex="$here/m3_fencei_sq_drain.hex"
sig="$here/expected.txt"
src="$here/m3_fencei_sq_drain.S"

find_prefix() {
    if [[ -n "${RISCV_PREFIX:-}" ]]; then
        printf '%s' "$RISCV_PREFIX"
        return
    fi
    local p
    for p in riscv64-unknown-elf- riscv64-linux-gnu- riscv64-elf-; do
        if command -v "${p}gcc" >/dev/null 2>&1; then
            printf '%s' "$p"
            return
        fi
    done
}

prefix="$(find_prefix)"
if [[ -z "$prefix" ]]; then
    echo "error: 未找到 riscv64 工具链（设置 RISCV_PREFIX 后重跑）" >&2
    exit 1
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

assemble
gen_hex

if [[ "${1:-}" == "--hex-only" ]]; then
    echo "built $hex (ISS skipped)"
    exit 0
fi

# ISS 先写临时文件：只有正常退出才覆盖 expected.txt，避免用超时输出污染 golden。
sig_tmp="$sig.tmp"
rm -f "$sig_tmp"
rc=0
timeout 240 go -C "$root/models/iss" run ./cmd/openpifiss \
    --elf "$elf" --mem-base 0x80000000 --mem-size 0x100000 \
    --tohost 0x80001000 --sig-range 0x80002000:0x80002080 \
    --max-insn 100000 --sig "$sig_tmp" --quiet || rc=$?

if (( rc == 0 )) && [[ -s "$sig_tmp" ]]; then
    mv -f "$sig_tmp" "$sig"
    echo "ISS: PASS"
else
    echo "warning: ISS rc=$rc（未更新 expected.txt）" >&2
    rc=1
fi
echo "built $hex"
exit $rc
