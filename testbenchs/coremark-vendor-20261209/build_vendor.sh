#!/usr/bin/env bash
# build_vendor.sh — EEMBC CoreMark v1.0.1 官方口径 ELF 构建（未修改源 + port 层）。
#
# 合规依据（README.md §Run Rules，VERIFIED 2026-12-09）：
#   * NOT ALLOWED #1：除 core_portme* 外不得改源；`make check`（coremark.md5）验证。
#   * Required #2：两套 seed（0,0,0x66 / 0x3415,0x3415,0x66）、buffer=2000B。
#   * Required #4：所有源文件同一套 flags。
#   * Allowed：改迭代数、工具链/flags、seed 取得方式、core_portme 实现。
#
# 用法:
#   bash build_vendor.sh perf        # -DPERFORMANCE_RUN=1  (seed 0,0,0x66)
#   bash build_vendor.sh validation  # -DVALIDATION_RUN=1   (seed 0x3415,0x3415,0x66)
#   ITERS=10 bash build_vendor.sh perf
#
# 环境覆盖: COREMARK_SRC / RISCV_GCC / ITERS / ARCH / COREMARK_OPT / OUT
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
. "$ROOT/utils/paths.sh"

MODE=${1:-perf}
case "$MODE" in
  perf)       SEED_DEF=-DPERFORMANCE_RUN=1 ;;   # seed1/2=0x0, seed3=0x66
  validation) SEED_DEF=-DVALIDATION_RUN=1 ;;    # seed1/2=0x3415, seed3=0x66
  *) echo "usage: $0 perf|validation" >&2; exit 2 ;;
esac
ITERS=${ITERS:-10}
SRC=${COREMARK_SRC:-$HERE/src}
OUT=${OUT:-$HERE/elf}
PORT=$ROOT/models/model_v2/cmd/coremark/port
PIN_COMMIT=9d07b05523c16754a214a40224018a4ee908e091   # md5sum -c coremark.md5 全通过的上游提交

RISCV_GCC=${RISCV_GCC:-$QY_TOOLCHAIN/bin/riscv64-unknown-elf-gcc}
[ -x "$RISCV_GCC" ] || { echo "riscv gcc not found: $RISCV_GCC (set RISCV_GCC)" >&2; exit 1; }
PREFIX=$(dirname "$RISCV_GCC")

ARCH=${ARCH:--march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany}
# 与 asm9 判据 ELF 逐字同口径的优化集（厂商 GCC 专有 flag 先探测，不支持则剔除）。
OPT=${COREMARK_OPT:--O3 -static -funroll-all-loops -finline-limit=500 -fgcse-sm -fno-schedule-insns \
--param max-rtl-if-conversion-unpredictable-cost=100 -msignedness-cmpiv -fno-code-hoisting \
-mno-thread-jumps1 -mno-iv-adjust-addr-cost -mno-expand-split-imm -mtune=c920}
_probe() { printf '' | "$RISCV_GCC" "$@" -E -x c - >/dev/null 2>&1; }
KEPT=""
set -- $OPT
while [ $# -gt 0 ]; do
  if [ "$1" = "--param" ] && [ $# -ge 2 ]; then
    if _probe --param "$2"; then KEPT="$KEPT --param $2"; else echo "[official] drop unsupported flag --param $2" >&2; fi
    shift 2; continue
  fi
  case $1 in
    -*) if _probe "$1"; then KEPT="$KEPT $1"; else echo "[official] drop unsupported flag $1" >&2; fi ;;
    *)  KEPT="$KEPT $1" ;;
  esac
  shift
done
OPT=$(printf '%s' "$KEPT" | sed 's/^ *//; s/ *$//')
GCC_VER=$("$RISCV_GCC" -dumpfullversion 2>/dev/null || "$RISCV_GCC" -dumpversion)

mkdir -p "$OUT" "$HERE/logs"
# ---- 源完整性：必须在构建前通过（`make check` 的等价物）--------------------
if ! ( cd "$SRC" && md5sum -c coremark.md5 ) >"$HERE/logs/md5-$MODE.log" 2>&1; then
  echo "[official] REFUSE: 源树未通过 coremark.md5 校验（见 logs/md5-$MODE.log）" >&2
  exit 1
fi

FLAGS_STR="rv64imac $OPT"
CFLAGS="$ARCH $OPT -ffreestanding -fno-common -fno-builtin \
 -nostdlib -nostartfiles -ffunction-sections -fdata-sections \
 -DITERATIONS=$ITERS $SEED_DEF -DTOTAL_DATA_SIZE=2000 \
 -DHAS_FLOAT=0 -DHAS_TIME_H=0 -DUSE_CLOCK=0 -DHAS_STDIO=0 -DHAS_PRINTF=0 \
 -DMAIN_HAS_NOARGC=1 -DMAIN_HAS_NORETURN=0 -DMEM_METHOD=0 -DSEED_METHOD=2 \
  -I$PORT -I$SRC"
# FLAGS_STR 必须作为**单个 argv** 传入（含引号），否则 shell 按空格拆开、
# 末尾的引号会粘到 `-mtune=c920` 上（实测 cc1: unknown cpu 'c920"'）。
DFLAGS_STR="-DFLAGS_STR=\"$FLAGS_STR\""

OBJ=$OUT/obj-$MODE-$ITERS
[ -d "$OBJ" ] && mv "$OBJ" "$ROOT/temp/deleted/obj-$MODE-$(date +%s)" 2>/dev/null || true
mkdir -p "$OBJ"

# 同一套 CFLAGS 编所有源文件（Required #4）。
for f in core_list_join core_main core_matrix core_state core_util; do
  "$RISCV_GCC" $CFLAGS "$DFLAGS_STR" -c "$SRC/$f.c" -o "$OBJ/$f.o"
done
"$RISCV_GCC" $CFLAGS "$DFLAGS_STR" -c "$PORT/core_portme.c" -o "$OBJ/core_portme.o"
"$RISCV_GCC" $CFLAGS "$DFLAGS_STR" -c "$PORT/crt0.S" -o "$OBJ/crt0.o"

ELF=$OUT/coremark-$MODE-i$ITERS.elf
"$RISCV_GCC" $ARCH -nostdlib -nostartfiles -T "$PORT/link.ld" \
  -Wl,--gc-sections -Wl,--undefined=g_iterations \
  -Wl,-Map="$OUT/coremark-$MODE-i$ITERS.map" \
  -o "$ELF" "$OBJ"/*.o -lgcc

SHA=$(sha256sum "$ELF" | cut -d' ' -f1)
{
  printf 'mode=%s\n' "$MODE"
  printf 'iters=%s\n' "$ITERS"
  printf 'seed_def=%s\n' "$SEED_DEF"
  printf 'arch=%s\n' "$ARCH"
  printf 'opt=%s\n' "$OPT"
  printf 'cflags=%s\n' "$CFLAGS $DFLAGS_STR"
  printf 'gcc=%s\n' "$("$RISCV_GCC" --version | head -1)"
  printf 'gcc_path=%s\n' "$RISCV_GCC"
  printf 'source_pin=%s\n' "$PIN_COMMIT"
  printf 'elf=%s\n' "$(basename "$ELF")"
  printf 'sha256=%s\n' "$SHA"
  printf 'size_bytes=%s\n' "$(stat -c %s "$ELF")"
} >"$OUT/cflags-$MODE.txt"
sha256sum "$ELF" >"$ELF.sha256"
echo "[official] $MODE elf=$ELF sha256=$SHA gcc=$GCC_VER"
