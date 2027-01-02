#!/usr/bin/env bash
# =============================================================================
# m5_coremark 构建脚本：CoreMark（Verilator 直跑档）
#
#   ./build.sh            # 编译 + 链接 + 生成 m5_coremark.hex（xpack 档，默认）
#   ./build.sh --hex-only # 只从已有 elf 重生成 hex
#
#   CM_TOOLCHAIN=xpack       # 默认：xpack GCC 15.2 保守档（对照），产物 m5_coremark.hex
#   CM_TOOLCHAIN=xpack_xt    # **signoff 档**：xpack 15.2 + XThead 扩展，
#                            #   march=rv64imac_zicsr_zifencei_xtheadbb_xtheadmac_
#                            #         xtheadmemidx_xtheadcondmov，产物 m5_coremark_xt.hex
#   CM_TOOLCHAIN=xpack_xt_bb # 新核口径（暂定）：不含 memidx/mempair，产物 m5_coremark_xtbb.hex
#   CM_TOOLCHAIN=xuan        # 对照：厂商 gcc 10.4，无扩展代码生成，产物 m5_coremark_xuan.hex
#
# 与官方 vendor_tb 的 coremark 差别（为什么不用它的产物）：
#   * 官方镜像链接在 0x0，靠 VCS TB 的 MMIO 收尾；Verilator harness 的 RAM 基址固定
#     0x8000_0000，且 newlib 预编库是 medlow ⇒ 搬到 0x8000_0000 必 `R_RISCV_HI20`
#     overflow。这里改用 **-mcmodel=medany** 重编，全部落在 0x8000_0000，链接期不再有
#     溢出（2026-11-18 复核：厂商工具链 medlow libc 在 medany 下同样链接通过）。
#   * 收尾：`sim_end()` 写 harness 的 tohost（0x80001000，写 1 = PASS）。
#   * 迭代数固定 `ITERATIONS`（默认 10），日志里可复核。
#
# 计分口径（决策 1-03，2026-11-18）：**signoff 只认 `CM_TOOLCHAIN=xpack_xt` 档**；
#   `xuan` 仅作对照（无扩展代码生成）。理由：厂商 10.4 的 binutils 既不生成也不认
#   `th.*`，只有 xpack GCC 15.2 能对 C 自动生成。xpack 15.2 **没有 `-mtune=c920`**
#   （unknown cpu），故 xpack 两档的 `-mtune` 为空、不传。
#   最终 `-march/-mtune/-mabi` 串会 echo 到构建日志。
# =============================================================================
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
name=m5_coremark
src="$here/src"
obj="$here/obj"
ITER="${ITERATIONS:-10}"
CM_TOOLCHAIN="${CM_TOOLCHAIN:-xpack}"

# ---- 工具链档位 ------------------------------------------------------------
# @spec-why `-mabi` 随 `-march` 推导（含 d ⇒ lp64d / 含 f ⇒ lp64f，否则 lp64）：
#   两套工具链默认 march 不同，手写 mabi 容易与 march 失配。
derive_abi() {
    local base="${1%%_*}"          # 只看 base 段（rv64imac…），多字母扩展不影响 ABI
    case "$base" in
        *d*) echo lp64d ;;
        *f*) echo lp64f ;;
        *)   echo lp64 ;;
    esac
}

case "$CM_TOOLCHAIN" in
    xpack)
        # 默认档（历史基线口径）：产物与 md5 MUST 保持不变（hex md5 459f29a7）。
        XP="${XPACK_PREFIX:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1/bin}"
        TRIPLE=riscv-none-elf-
        # 保守档：本核不含 F/D（cmver2 实测 rv64imafdc 的 fld/flw 属非法指令）
        MARCH=${CM_MARCH:-rv64imac_zicsr_zaamo_zalrsc}
        MTUNE=${CM_MTUNE:-}            # xpack 不认识 openpif，保持工具链默认
        XFLAGS=()
        ISAEE=0
        suffix=""
        ;;
    xpack_xt)
        # 新签核口径（决策 1-03）：同一个 xpack 15.2，但打开 XThead 扩展
        # （gcc 15.2 认识 `xtheadbb/xtheadmac/xtheadmemidx/xtheadcondmov` 这组新名，
        #  并会对 C 自动生成 th.*；厂商 10.4 的 binutils 只认旧名且不自动生成）。
        XP="${XPACK_PREFIX:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1/bin}"
        TRIPLE=riscv-none-elf-
        MARCH=${CM_MARCH:-rv64imac_zicsr_zifencei_xtheadbb_xtheadmac_xtheadmemidx_xtheadcondmov}
        MTUNE=${CM_MTUNE:-}            # xpack 15.2 无 -mtune=c920（unknown cpu）
        # 注：2026-11-18 曾用 `-fno-if-conversion*` 规避 RTL 的 condmov 兜底缺陷；
        #   该缺陷已在 openpif_dec_ext.sv 修复（XT_ADDSL / XT_MVEQZ / XT_MVNEZ 的
        #   uses_rs2 与 xt_uses_rd 补齐），故这里不再加任何规避开关。
        XFLAGS=()
        ISAEE=1                        # crt0 置 MXSTATUS.CUSTISAEE，否则 th.* 非法
        suffix="_xt"
        ;;
    xpack_xt_bb)
        # 新核口径（暂定，新核阶段 2 前）：不含 xtheadmemidx/xtheadmempair ——
        #   新核 `th.l*bia/s*bia` 的基址回写与 `th.lwd/swd` 的双目的均为零实现，
        #   开了就是静默错值（不是变慢）。xtheadbb/mac/condmov 保留。
        XP="${XPACK_PREFIX:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1/bin}"
        TRIPLE=riscv-none-elf-
        MARCH=${CM_MARCH:-rv64imac_zicsr_zifencei_xtheadbb_xtheadmac_xtheadcondmov}
        MTUNE=${CM_MTUNE:-}
        XFLAGS=()
        ISAEE=1
        suffix="_xtbb"
        ;;
    xuan)
        # 对照档：厂商工具链 10.4，**不生成扩展指令**（只作工具链/代码质量对照）。
        XP="${XUAN_PREFIX:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V2.8.1/bin}"
        TRIPLE=riscv64-unknown-elf-
        MARCH=${CM_MARCH:-rv64imac_zicsr_zifencei}
        MTUNE=${CM_MTUNE:-openpif}        # OpenPif 手册推荐核型
        XFLAGS=()
        ISAEE=1
        suffix="_xuan"
        ;;
    *)
        echo "[cm] error: CM_TOOLCHAIN='$CM_TOOLCHAIN'（只支持 xpack | xpack_xt | xpack_xt_bb | xuan）" >&2
        exit 2
        ;;
esac

MABI="${CM_MABI:-$(derive_abi "$MARCH")}"
GCC="${XP}/${TRIPLE}gcc"
OBJCOPY="${XP}/${TRIPLE}objcopy"
[[ -x "$GCC" ]] || { echo "[cm] error: gcc not found: $GCC" >&2; exit 2; }

out="$name$suffix"
elf="$here/$out.elf"
bin="$here/$out.bin"
hex="$here/$out.hex"

gen_hex() {
    "$OBJCOPY" -O binary "$elf" "$bin"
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
CFLAGS=(-march=$MARCH -mabi=$MABI -mcmodel=medany -O2 -static
        -funroll-all-loops -finline-functions
        -DITERATIONS="$ITER" -DPERFORMANCE_RUN=1 -DPROFILE_RUN=0
        # @spec-why MEM_METHOD=MEM_STATIC（2026-11-16）：CoreMark 缺省是 MEM_STACK，
        #   而 core_main.c 的 MEM_STACK 分支在本仓未被实现（上游标注 NYI），
        #   实测表现为「dmem address out of RAM 0x0」——程序拿 0 指针当数据块。
        #   MEM_STATIC 用静态数组（TOTAL_DATA_SIZE=2000），1 MiB RAM 绰绰有余。
        -DMEM_METHOD=MEM_STATIC
        -include stdio.h -I"$src")
[[ -n "$MTUNE" ]] && CFLAGS+=(-mtune="$MTUNE")
(( ${#XFLAGS[@]} )) && CFLAGS+=("${XFLAGS[@]}")

ASFLAGS=(-march=$MARCH -mabi=$MABI -mcmodel=medany)
[[ -n "$MTUNE" ]] && ASFLAGS+=(-mtune="$MTUNE")
# @spec-why 只有 xpack_xt / xuan 档定义 XUAN_ISAEE：crt0.S 据此置
#   MXSTATUS.CUSTISAEE（th.* 的 EX 级门控位，RTL 复位为 0）。
#   默认档（xpack）MUST 保持 hex 字节与历史基线（md5 459f29a7）一致。
(( ISAEE )) && ASFLAGS+=(-DXUAN_ISAEE)

echo "[cm] toolchain=$CM_TOOLCHAIN gcc=$("$GCC" -dumpversion) march=$MARCH mabi=$MABI mtune=${MTUNE:-<toolchain-default>} mcmodel=medany O2 ITERATIONS=$ITER MEM_METHOD=MEM_STATIC static xflags=${XFLAGS[*]:-none} xuan_isaee=$ISAEE"
echo "[cm] out=$out.{elf,bin,hex}"

cfiles=(core_main.c core_list_join.c core_matrix.c core_state.c core_util.c core_portme.c portme_glue.c)
objs=()
for f in "${cfiles[@]}"; do
    o="$obj/${f%.c}.o"
    "$GCC" "${CFLAGS[@]}" -c "$src/$f" -o "$o"
    objs+=("$o")
done
"$GCC" "${ASFLAGS[@]}" -c "$src/crt0.S" -o "$obj/crt0.o"
objs+=("$obj/crt0.o")

"$GCC" -march=$MARCH -mabi=$MABI -mcmodel=medany ${MTUNE:+-mtune=$MTUNE} \
    -nostartfiles -T"$here/link.ld" -o "$elf" "${objs[@]}" -lc -lm -lgcc
echo "[cm] elf -> $elf"
gen_hex
