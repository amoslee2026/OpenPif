#!/usr/bin/env bash
# m3_pmp_napot_full 构建脚本：.S → ELF → hex（供 Verilator/VCS harness 装载），
# 并用仓内 Go ISS（models/iss/cmd/openpifiss）生成 golden signature（expected.txt）。
#
# 用法：
#   ./build.sh              # 重新生成 .hex + expected.txt
#   ./build.sh --hex-only   # 只从 .S 重新生成 hex，不跑 ISS
#
# 工具链（**xpack 15.2.0**，本机固定路径；可用 $RISCV_TC 覆盖）：
#   TC=${RISCV_TC:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1}
#   export LD_LIBRARY_PATH=$TC/libexec:$TC/lib
#   $TC/bin/riscv-none-elf-gcc -march=rv64imac_zicsr_zifencei -mabi=lp64 ...
#
# hex 格式（与 verification/tb/harness/openpif_sim_main.cpp、verification/tb/vcs/tb_openpif_core.sv 的
# load_hex 一致）：`@地址` 切换地址，其余行是 32 bit 十六进制字，小端连续写。
# 本用例有两个段（.text @0x8000_0000、.text.far @0x800F_F000），因此**按段**
# 生成 hex，避免 objcopy -O binary 在 0x8000_0000..0x800F_F000 之间补出 1 MiB 空洞。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
name=m3_pmp_napot_full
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

CFLAGS=(-march=rv64imac_zicsr_zifencei -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax
        -Wl,-T,"$here/link.ld" -o "$elf" "$src")

gen_hex() {
    local sec size vma tmp
    tmp="$(mktemp)"
    : > "$hex"
    # 只输出本用例的两个段（其余段为 DISCARD/non-alloc）；每段一个 `@vma` 头。
    while read -r sec size vma; do
        "${prefix}objcopy" -O binary --only-section="$sec" "$elf" "$tmp"
        python3 - "$tmp" "$hex" "$vma" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
if not data:
    sys.exit(0)
if len(data) % 4:
    data += b"\0" * (4 - len(data) % 4)
with open(sys.argv[2], "a") as f:
    f.write("@%08x\n" % int(sys.argv[3], 16))
    for i in range(0, len(data), 4):
        f.write("%08x\n" % int.from_bytes(data[i:i + 4], "little"))
PY
    done < <("${prefix}objdump" -h "$elf" | awk '$2 == ".text" || $2 == ".text.far" {print $2, $3, $4}')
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
