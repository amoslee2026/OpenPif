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

ROOT=$(cd "$(dirname "$0")/../../../../.." && pwd)
. "$ROOT/utils/paths.sh"

ITERS="${1:-1}"
OUT="${2:-$QY_TMP/coremark}"
PORT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/port"

TOOLROOT="${TOOLROOT:-$QY_REFS/tools/toolchain}"
if [ -z "${RISCV_GCC:-}" ]; then
    for c in \
        "$QY_TOOLCHAIN/bin/riscv64-unknown-elf-gcc" \
        "$TOOLROOT/xpack-riscv-none-elf-gcc-15.2.0-1/bin/riscv-none-elf-gcc"; do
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

ARCH="${ARCH:--march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany}"
# Optimisation flags MUST be identical for F-ELF and S-ELF so the only
# difference between the two builds is the ISA string.
OPT="${COREMARK_OPT:--O2 -funroll-all-loops -finline-functions}"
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
"$RISCV_GCC" $CFLAGS -c "$PORT_DIR/core_portme.c" -o "$OBJ/core_portme.o"
"$RISCV_GCC" ${ARCH%% -mcmodel*} -mcmodel=medany -c "$PORT_DIR/crt0.S" -o "$OBJ/crt0.o"

"$RISCV_GCC" $ARCH -nostdlib -nostartfiles -T "$PORT_DIR/link.ld" \
    -Wl,--gc-sections -Wl,--undefined=g_iterations \
    -Wl,-Map="$OUT/coremark-$ITERS.map" \
    -o "$OUT/coremark-$ITERS.elf" "$OBJ"/*.o -lgcc

ln -sf "$OUT/coremark-$ITERS.elf" "$OUT/coremark.elf"
"${PREFIX}/riscv64-unknown-elf-objdump" -d "$OUT/coremark-$ITERS.elf" \
    > "$OUT/coremark-$ITERS.dump" 2>/dev/null || \
"${PREFIX}/riscv-none-elf-objdump" -d "$OUT/coremark-$ITERS.elf" \
    > "$OUT/coremark-$ITERS.dump"

echo "ELF   : $OUT/coremark.elf"
echo "sizes : $(stat -c %s "$OUT/coremark-$ITERS.elf") bytes"
echo "sha256: $(sha256sum "$OUT/coremark-$ITERS.elf" | cut -d' ' -f1)"
echo "iters : $ITERS"
