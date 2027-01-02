#!/usr/bin/env bash
# build.sh -- build the asm10 exploration ELF (CoreMark, 10 iterations).
#
#   bash testbenchs/coremark-asm10/build.sh [outdir]
#
# Defaults: outdir=$PWD/temp/asm10-coremark.  Requires COREMARK_SRC (an
# existing EEMBC coremark source tree) and a riscv64 GCC; both are picked the
# same way as the asm9 fixture.
#
# Differences vs testbenchs/coremark-asm9/build_variant.sh:
#   * the CoreMark sources are copied to $OUT/src and patch_extern.py #if-0s
#     the C bodies that asm10 provides (asm9's repro needed the same step but
#     only documented the flags, not the source surgery);
#   * state_dfa.c is compiled into the corpus;
#   * ROOT is derived from this script's location, so the build works from any
#     worktree instead of the hard-coded main checkout.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
. "$ROOT/utils/paths.sh"

OUT="${1:-$ROOT/temp/asm10-coremark}"
ITERS=10
PORT_DIR="$ROOT/models/model_v2/cmd/coremark/port"

RISCV_GCC="${RISCV_GCC:-}"
if [ -z "$RISCV_GCC" ]; then
    for c in \
        "$QY_XPACK_TOOLCHAIN/riscv64-unknown-elf-gcc" \
        "$QY_REFS/tools/toolchain/Xuantie-900-gcc-elf-newlib-x86_64-V3.0.1/bin/riscv64-unknown-elf-gcc" \
        "$QY_TOOLCHAIN/bin/riscv64-unknown-elf-gcc"; do
        [ -x "$c" ] && RISCV_GCC="$c" && break
    done
fi
[ -n "$RISCV_GCC" ] || { echo "no riscv gcc found (set RISCV_GCC)" >&2; exit 1; }
PREFIX=$(dirname "$RISCV_GCC")

case "$("$RISCV_GCC" -dumpversion)" in
    14.*) ;;  # the toolchain the asm9 baseline ELF came from
    *) echo "[build] warning: $(basename "$RISCV_GCC") reports $("$RISCV_GCC" -dumpfullversion); asm9 used 14.1.1" >&2 ;;
esac

ARCH="${ARCH:--march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany}"
OPT="${COREMARK_OPT:--O3 -static -funroll-all-loops -finline-limit=500 -fno-schedule-insns}"

: "${COREMARK_SRC:?set COREMARK_SRC to an EEMBC coremark source tree}"
SRC="$OUT/src"
rm -rf "$SRC"
mkdir -p "$OUT"
cp -a "$COREMARK_SRC"/. "$SRC"/
rm -rf "$SRC/.git"
SKIP_PATCH=()
if [ "${ASM10_STATE:-1}" = "0" ]; then SKIP_PATCH+=(core_state.c); fi
python3 "$HERE/patch_extern.py" "$SRC" "${SKIP_PATCH[@]}"

CFLAGS="$ARCH $OPT -ffreestanding -fno-common -fno-builtin \
 -nostdlib -nostartfiles -ffunction-sections -fdata-sections \
 -DITERATIONS=$ITERS -DPERFORMANCE_RUN=1 -DTOTAL_DATA_SIZE=2000 \
 -DHAS_FLOAT=0 -DHAS_TIME_H=0 -DUSE_CLOCK=0 -DHAS_STDIO=0 -DHAS_PRINTF=0 \
 -DMAIN_HAS_NOARGC=1 -DMAIN_HAS_NORETURN=0 -DMEM_METHOD=0 -DSEED_METHOD=2 \
 -I$PORT_DIR -I$SRC -I$HERE"

OBJ="$OUT/obj"
rm -rf "$OBJ"
mkdir -p "$OBJ"

for f in core_list_join core_main core_matrix core_state core_util; do
    "$RISCV_GCC" $CFLAGS -c "$SRC/$f.c" -o "$OBJ/$f.o"
done
if [ "${ASM10_STATE:-1}" = "1" ]; then
    # -fno-jump-tables: the switch on `state` must stay a compare chain; an
    # indirect jump per byte costs ~1 extra load + mispredicts on this core
    # (measured, see reports/experiment/asm10-20261204.md).
    "$RISCV_GCC" $CFLAGS -fno-jump-tables -c "$HERE/state_dfa.c" -o "$OBJ/state_dfa.o"
fi
"$RISCV_GCC" $CFLAGS -c "$PORT_DIR/core_portme.c" -o "$OBJ/core_portme.o"
# ASM10_MATRIX=asm10 (default) | asm3: chooses the C=A*B kernel pair under test.
MATRIX_MUL="$HERE/matrix_mul_mat_asm10.S"
[ "${ASM10_MATRIX:-asm10}" = "asm3" ] && MATRIX_MUL="$HERE/matrix_mul_mat_asm3.S"
"$RISCV_GCC" ${ARCH%% -mcmodel*} -mcmodel=medany -c "$MATRIX_MUL" -o "$OBJ/$(basename "${MATRIX_MUL%.S}").o"
"$RISCV_GCC" ${ARCH%% -mcmodel*} -mcmodel=medany -c "$HERE/matrix_small_asm10.S" -o "$OBJ/matrix_small_asm10.o"
"$RISCV_GCC" ${ARCH%% -mcmodel*} -mcmodel=medany -DASM10_HEAD_PAD_BYTES=${ASM10_HEAD_PAD:-0} \
    -c "$HERE/core_padzz.S" -o "$OBJ/core_padzz.o"
"$RISCV_GCC" ${ARCH%% -mcmodel*} -mcmodel=medany -DASM10_TEXT_PAD_BYTES=${ASM10_TEXT_PAD:-0} \
    -c "$HERE/crc_asm10.S" -o "$OBJ/crc_asm10.o"
# ASM10_HEAD_PAD / ASM10_TEXT_PAD: two pads that add up to a constant keep
# .data/.bss pinned while moving the code after core_matrix.o.  Use
#   ASM10_HEAD_PAD=16 ASM10_TEXT_PAD=240
# to slide core_bench_state +16 B and still land .bss on the asm9 address.
# (The tail .space lives inside crc_asm10.S's kept section: a standalone padding
# section is dropped by --gc-sections.)
"$RISCV_GCC" ${ARCH%% -mcmodel*} -mcmodel=medany -c "$PORT_DIR/crt0.S" -o "$OBJ/crt0.o"

"$RISCV_GCC" $ARCH -nostdlib -nostartfiles -T "$PORT_DIR/link.ld" \
    -Wl,--gc-sections -Wl,--undefined=g_iterations \
    -Wl,-Map="$OUT/coremark-$ITERS.map" \
    -o "$OUT/coremark-$ITERS.elf" "$OBJ"/*.o -lgcc
ln -sf "$OUT/coremark-$ITERS.elf" "$OUT/coremark.elf"

printf 'arch=%s\nopt=%s\ngcc_version=%s\nhead_pad=%s\ntext_pad=%s\nasm10_state=%s\nasm10_matrix=%s\n' \
    "$ARCH" "$OPT" "$("$RISCV_GCC" -dumpfullversion)" "${ASM10_HEAD_PAD:-0}" "${ASM10_TEXT_PAD:-0}" \
    "${ASM10_STATE:-1}" "${ASM10_MATRIX:-asm10}" > "$OUT/cflags.txt"
"$PREFIX"/riscv64-unknown-elf-objdump -d "$OUT/coremark-$ITERS.elf" > "$OUT/coremark-$ITERS.dump"
echo "ELF   : $OUT/coremark-$ITERS.elf"
echo "sha256: $(sha256sum "$OUT/coremark-$ITERS.elf" | cut -d' ' -f1)"
