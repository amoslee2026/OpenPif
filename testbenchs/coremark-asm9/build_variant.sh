#!/usr/bin/env bash
# Build the CoreMark RV64 bare-metal ELF used by the OPENPIF cycle model.
#
#   ./build_coremark.sh [iterations] [outdir]
#
# Defaults: iterations=1, outdir=$QY_TMP/coremark
#
# Env knobs:
#   RISCV_GCC   explicit cross compiler (riscv64-unknown-elf-gcc style)
#   COREMARK_SRC existing coremark source tree (skips the clone)
#   HTTP_PROXY / HTTPS_PROXY proxy for the clone
#   QY_TMP / QY_REFS / QY_TOOLCHAIN  see utils/paths.sh
#
# Result: $OUT/coremark.elf (+ coremark.dump, coremark.map)
set -euo pipefail

_src="${BASH_SOURCE[0]}"; [ -f "$_src" ] || _src="$0"
ROOT=$(cd "$(dirname "$_src")/../../.." && pwd)
. "$ROOT/utils/paths.sh"

ITERS="${1:-1}"
OUT="${2:-$QY_TMP/coremark}"
# 宿主的包装环境可能把 BASH_SOURCE[0] 置为 "bash"，回退到 $0（否则 PORT_DIR 指错，
# core_portme.h 找不到 —— 会表现为 toolchain_check 假 FAIL）。
PORT_DIR="$ROOT/models/model_v2/cmd/coremark/port"

TOOLROOT="${TOOLROOT:-$QY_REFS/tools/toolchain}"
if [ -z "${RISCV_GCC:-}" ]; then
    # 用户 2026-12-01 决定：默认编译器换 xpack GCC 15.2（支持 12 个 xthead 扩展）。
    # 注意 xpack 的可执行名是 riscv-none-elf-gcc（非 riscv64-unknown-elf-gcc）。
    for c in \
        "$TOOLROOT/xpack-riscv-none-elf-gcc-15.2.0-1/bin/riscv-none-elf-gcc" \
        "$QY_TOOLCHAIN/bin/riscv64-unknown-elf-gcc"; do
        [ -x "$c" ] && RISCV_GCC="$c" && break
    done
fi
[ -n "${RISCV_GCC:-}" ] || { echo "no riscv gcc found (set RISCV_GCC)" >&2; exit 1; }
PREFIX="$(dirname "$RISCV_GCC")"

export HTTP_PROXY="${HTTP_PROXY:-http://${EDA_PROXY:-proxy.example.com}:7898}"
export HTTPS_PROXY="${HTTPS_PROXY:-http://${EDA_PROXY:-proxy.example.com}:7898}"
export PATH="$PREFIX:$PATH"

mkdir -p "$OUT"
SRC="${COREMARK_SRC:-$OUT/coremark-src}"
if [ ! -f "$SRC/core_main.c" ]; then
    rm -rf "$SRC"
    git clone --depth 1 https://github.com/eembc/coremark "$SRC"
fi

ARCH="${ARCH:--march=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64d -mcmodel=medany}"
# Optimisation flags MUST be identical for F-ELF and S-ELF so the only
# difference between the two builds is the ISA string.
# 默认 = 官方 CoreMark flag 集（厂商扩展 flag 由下方逐 flag 探测决定是否传入）；`-finline-limit` 是**阶梯**（400–1000 产出逐位相同 ELF，
# 见 `I-469`），500 是平台中点。历史 A 组口径用 `COREMARK_OPT="-O2 -funroll-all-loops -finline-functions"` 复现。
OPT="${COREMARK_OPT:--O3 -static -funroll-all-loops -finline-limit=500 -fgcse-sm -fno-schedule-insns \
--param max-rtl-if-conversion-unpredictable-cost=100 -msignedness-cmpiv -fno-code-hoisting \
-mno-thread-jumps1 -mno-iv-adjust-addr-cost -mno-expand-split-imm -mtune=c920}"

# `-mtune=c920` 是厂商 GCC 的扩展，别的工具链会直接报错，所以先探测再决定。
# 不支持时退回不含 `-mtune` 的同一集合（I-469：增益主要来自 -finline-limit=500，
# 单加 -mtune 在 i10 上反而多 6,933 拍）。预处理器探测不依赖任何输入文件。
# 逐 flag 探测：xpack GCC 没有厂商专有 flag（-mtune=c920 / -msignedness-cmpiv /
# -mno-thread-jumps1 / -mno-iv-adjust-addr-cost / -mno-expand-split-imm），直接传会报错。
# 厂商 A GCC 全部支持 ⇒ 探测后 OPT 与旧口径逐字相同（不改变 50f3828b 的复现性）。
_probe_flag() { printf '' | "$RISCV_GCC" "$1" -E -x c - >/dev/null 2>&1; }
for _f in -mtune=c920 -msignedness-cmpiv -mno-thread-jumps1 -mno-iv-adjust-addr-cost -mno-expand-split-imm; do
    if ! _probe_flag "$_f"; then
        OPT="${OPT//$_f/}"
        echo "[build_coremark] flag unsupported by $(basename "$RISCV_GCC"): $_f (dropped)" >&2
    fi
done
OPT="$(printf '%s' "$OPT" | tr -s ' ' | sed 's/^ *//; s/ *$//')"
GCC_VER="$("$RISCV_GCC" -dumpfullversion 2>/dev/null || "$RISCV_GCC" -dumpversion)"

CFLAGS="$ARCH $OPT -ffreestanding -fno-common -fno-builtin \
 -nostdlib -nostartfiles -ffunction-sections -fdata-sections \
 -DITERATIONS=$ITERS -DPERFORMANCE_RUN=1 -DTOTAL_DATA_SIZE=2000 \
 -DHAS_FLOAT=0 -DHAS_TIME_H=0 -DUSE_CLOCK=0 -DHAS_STDIO=0 -DHAS_PRINTF=0 \
 -DMAIN_HAS_NOARGC=1 -DMAIN_HAS_NORETURN=0 -DMEM_METHOD=0 -DSEED_METHOD=2 \
 -I$PORT_DIR -I$SRC"

OBJ="$OUT/obj-$ITERS"
rm -rf "$OBJ"; mkdir -p "$OBJ"

for f in core_list_join core_main core_matrix core_state core_util; do
    "$RISCV_GCC" $CFLAGS -c "$SRC/$f.c" -o "$OBJ/$f.o"
done
if [ "${ASM_VARIANT:-0}" = "1" ]; then
  for _a in ${ASM_SRC:-$ROOT/testbenchs/coremark-asm9/matrix_asm3.S}; do
    _o="$OBJ/$(basename "${_a%.S}").o"
    "$RISCV_GCC" ${ARCH%% -mcmodel*} -mcmodel=medany -c "$_a" -o "$_o" || exit 1
  done
fi
"$RISCV_GCC" $CFLAGS -c "$PORT_DIR/core_portme.c" -o "$OBJ/core_portme.o"
# crt0 的 XIE 门控：`-march` 含 `xthead*` 时置 MXSTATUS.CUSTISAEE（RTL/ISS
# 复位该位为 0，不开则第一条 `th.*` 就 cause 2）。默认档不含 xthead ⇒ 不定义，
# S-ELF 字节与 sha 不变（50f3828b… 由 2026-12-01 复测锁住）。
AS_GATE=""
case "$ARCH" in
    *xthead*) AS_GATE="-DXUAN_ISAEE" ;;
esac
"$RISCV_GCC" ${ARCH%% -mcmodel*} -mcmodel=medany $AS_GATE -c "$PORT_DIR/crt0.S" -o "$OBJ/crt0.o"

"$RISCV_GCC" $ARCH -nostdlib -nostartfiles -T "$PORT_DIR/link.ld" \
    -Wl,--gc-sections -Wl,--undefined=g_iterations \
    -Wl,-Map="$OUT/coremark-$ITERS.map" \
    -o "$OUT/coremark-$ITERS.elf" "$OBJ"/*.o -lgcc

ln -sf "$OUT/coremark-$ITERS.elf" "$OUT/coremark.elf"
# 实际使用口径落盘，供 utils/run_coremark.sh 写 JSON / 下游取证（不要从 ELF 猜）。
# 放在成功链接之后：构建失败时不会让旧 ELF 配上新 flags。
printf 'arch=%s\nopt=%s\ngcc_version=%s\n' "$ARCH" "$OPT" "$GCC_VER" > "$OUT/cflags.txt"
echo "[coremark] arch=$ARCH opt=$OPT gcc=$GCC_VER"
"${PREFIX}/riscv64-unknown-elf-objdump" -d "$OUT/coremark-$ITERS.elf" \
    > "$OUT/coremark-$ITERS.dump" 2>/dev/null || \
"${PREFIX}/riscv-none-elf-objdump" -d "$OUT/coremark-$ITERS.elf" \
    > "$OUT/coremark-$ITERS.dump"

echo "ELF   : $OUT/coremark.elf"
echo "sizes : $(stat -c %s "$OUT/coremark-$ITERS.elf") bytes"
echo "sha256: $(sha256sum "$OUT/coremark-$ITERS.elf" | cut -d' ' -f1)"
echo "iters : $ITERS"
