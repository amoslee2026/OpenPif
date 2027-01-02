#!/usr/bin/env bash
# =============================================================================
# m5_coremark 构建脚本：CoreMark（Verilator 直跑档）
#
#   ./build.sh            # 编译 + 链接 + 生成 m5_coremark.hex
#   ./build.sh --hex-only # 只从已有 elf 重生成 hex
#
# 与官方 vendor_tb 的 coremark 差别（为什么不用它的产物）：
#   * 官方镜像链接在 0x0，靠 VCS TB 的 MMIO 收尾；Verilator harness 的 RAM 基址固定
#     0x8000_0000，且 newlib 预编库是 medlow ⇒ 搬到 0x8000_0000 必 `R_RISCV_HI20`
#     overflow。这里改用 **xpack GCC 15.2 + -mcmodel=medany** 重编，全部落在
#     0x8000_0000，链接期不再有溢出。
#   * 收尾：`sim_end()` 写 harness 的 tohost（0x80001000，写 1 = PASS）。
#   * 迭代数固定 `ITERATIONS`（默认 10），日志里可复核。
# =============================================================================
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
name=m5_coremark
src="$here/src"
obj="$here/obj"
elf="$here/$name.elf"
bin="$here/$name.bin"
hex="$here/$name.hex"
ITER="${ITERATIONS:-10}"

XP="${XPACK_PREFIX:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1/bin}"

gen_hex() {
    "${XP}/riscv-none-elf-objcopy" -O binary "$elf" "$bin"
    uv run --no-project python - "$bin" "$hex" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
if len(data) % 4:
    data += b"\0" * (4 - len(data) % 4)
out = ["@80000000"]
for i in range(0, len(data), 4):
    out.append("%08x" % int.from_bytes(data[i:i + 4], "little"))
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY
    echo "[cm] hex -> $hex ($(wc -l < "$hex") lines)"
}

if [[ "${1:-}" == "--hex-only" ]]; then
    gen_hex
    exit 0
fi

mkdir -p "$obj"
# @spec-why 软浮点：本核默认不含 F/D 扩展（CmVer2 实测：rv64imafdc 生成的 `fld/flw`
#   在本核与 ISS 都属非法指令 ⇒ 跳到 mtvec=0 ⇒ MEMERR dmem addr=0x0）。
#   可用 CM_MARCH/CM_MABI 覆盖。
MARCH=${CM_MARCH:-rv64imac_zicsr_zaamo_zalrsc}
MABI=${CM_MABI:-lp64}
CFLAGS=(-march=$MARCH -mabi=$MABI -mcmodel=medany -O2 -static
        -funroll-all-loops -finline-functions
        -DITERATIONS="$ITER" -DPERFORMANCE_RUN=1 -DPROFILE_RUN=0
        # @spec-why MEM_METHOD=MEM_STATIC（2026-11-16）：CoreMark 缺省是 MEM_STACK，
        #   而 core_main.c 的 MEM_STACK 分支在本仓未被实现（上游标注 NYI），
        #   实测表现为「dmem address out of RAM 0x0」——程序拿 0 指针当数据块。
        #   MEM_STATIC 用静态数组（TOTAL_DATA_SIZE=2000），1 MiB RAM 绰绰有余。
        -DMEM_METHOD=MEM_STATIC
        -include stdio.h -I"$src")

cfiles=(core_main.c core_list_join.c core_matrix.c core_state.c core_util.c core_portme.c portme_glue.c)
objs=()
for f in "${cfiles[@]}"; do
    o="$obj/${f%.c}.o"
    "${XP}/riscv-none-elf-gcc" "${CFLAGS[@]}" -c "$src/$f" -o "$o"
    objs+=("$o")
done
"${XP}/riscv-none-elf-gcc" -march=$MARCH -mabi=$MABI -mcmodel=medany -c "$src/crt0.S" -o "$obj/crt0.o"
objs+=("$obj/crt0.o")

"${XP}/riscv-none-elf-gcc" -march=$MARCH -mabi=$MABI -mcmodel=medany -nostartfiles \
    -T"$here/link.ld" -o "$elf" "${objs[@]}" -lc -lm -lgcc
echo "[cm] elf -> $elf"
gen_hex
