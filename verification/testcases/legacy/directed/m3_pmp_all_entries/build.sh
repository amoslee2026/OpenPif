#!/usr/bin/env bash
# m3_pmp_all_entries 构建脚本：.S → ELF → hex（Verilator/VCS harness 装载），
# 并用仓内 Go ISS（models/iss/cmd/openpifiss）生成 golden signature（expected.txt）。
#
# 用法：
#   ./build.sh              # 重新生成 .hex + expected.txt
#   ./build.sh --hex-only   # 只从 .S 重新生成 hex，不跑 ISS
#
# 工具链（**xpack 15.2.0**，本机固定路径；可用 $RISCV_TC 覆盖）：
#   TC=${RISCV_TC:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1}
#   export LD_LIBRARY_PATH=$TC/libexec:$TC/lib
#
# hex 格式与 verification/tb/harness/openpif_sim_main.cpp、verification/tb/vcs/tb_openpif_core.sv 的 load_hex 一致：
# `@地址` 切换地址，其余行是 32 bit 十六进制字，小端连续写。
# 本用例只有一个段（.text @0x8000_0000），因此 gen_hex 只处理 .text。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name=m3_pmp_all_entries
elf="$here/$name.elf"
hex="$here/$name.hex"
sig="$here/expected.txt"
src="$here/$name.S"

tc="${RISCV_TC:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1}"
prefix="$tc/bin/riscv-none-elf-"
if [[ ! -x "${prefix}gcc" ]]; then
    echo "error: 未找到 xpack 工具链 ${prefix}gcc（可用 RISCV_TC 指定）" >&2
    exit 1
fi
# xpack 工具链的共享依赖（libmpfr/libmpc/libgmp 等）随包放在 lib/ 与 libexec/
export LD_LIBRARY_PATH="$tc/libexec:$tc/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# PMP 用 csr 指令 → 需要 zicsr；无压缩（-march 不带 c）以保证 .balign 4 语义清晰
CFLAGS=(-march=rv64imac_zicsr_zifencei -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax
        -Wl,-T,"$here/link.ld" -o "$elf" "$src")

gen_hex() {
    local tmp
    tmp="$(mktemp)"
    "${prefix}objcopy" -O binary --only-section=.text "$elf" "$tmp"
    python3 - "$tmp" "$hex" 0x80000000 <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
if len(data) % 4:
    data += b"\0" * (4 - len(data) % 4)
with open(sys.argv[2], "w") as f:
    f.write("@%08x\n" % int(sys.argv[3], 16))
    for i in range(0, len(data), 4):
        f.write("%08x\n" % int.from_bytes(data[i:i + 4], "little"))
PY
    rm -f "$tmp"
}

run_iss() {
    local rc=0
    timeout 240 go -C "$root/models/iss" run ./cmd/openpifiss \
        --elf "$elf" --mem-base 0x80000000 --mem-size 0x100000 \
        --tohost 0x80001000 --sig-range 0x80002000:0x80002080 \
        --max-insn 100000 --sig "$sig.tmp" --quiet || rc=$?
    return $rc
}

"${prefix}gcc" "${CFLAGS[@]}"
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
else
    rc=$?
    echo "warning: ISS 运行失败（rc=$rc，可能是 ISS 回归/用例问题）；保留既有 expected.txt" >&2
    exit 1
fi
