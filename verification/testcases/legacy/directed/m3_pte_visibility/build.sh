#!/usr/bin/env bash
# m3_pte_visibility 构建脚本：.S → ELF → 32-bit hex（供 harness 装载），
# 并用仓内 Go ISS（models/iss/cmd/openpifiss）生成 golden signature（expected.txt）。
#
# 用法：
#   ./build.sh              # 重新生成 .hex + expected.txt
#   ./build.sh --hex-only   # 只从 .S 重新生成 hex，不跑 ISS
#
# 工具链（xpack 15.2.0，本机固定路径；可用 $RISCV_TC 覆盖）；用例只用到
# RV64I + Zicsr + Zifencei（sfence.vma 属特权层，不需要额外扩展）。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name="m3_pte_visibility"
elf="$here/$name.elf"
bin="$here/$name.bin"
hex="$here/$name.hex"
sig="$here/expected.txt"
src="$here/$name.S"

tc="${RISCV_TC:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1}"
prefix="$tc/bin/riscv-none-elf-"
if [[ ! -x "${prefix}gcc" ]]; then
    echo "error: 未找到 xpack 工具链 ${prefix}gcc（可用 RISCV_TC 指定）" >&2
    echo "       仓内已提交 $name.hex/expected.txt，可直接跑仿真。" >&2
    exit 1
fi
# xpack 工具链的共享依赖（libmpfr/libmpc/libgmp 等）随包放在 lib/ 与 libexec/
export LD_LIBRARY_PATH="$tc/libexec:$tc/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

assemble() {
    "${prefix}gcc" -march=rv64i_zicsr_zifencei -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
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
else
    echo "error: ISS 运行失败（rc=$iss_rc）——先查用例/RTL 假设，不要用本次输出覆盖 golden" >&2
fi
exit 1
