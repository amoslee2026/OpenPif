#!/usr/bin/env bash
# build.sh -- LLM-optimized CoreMark-PRO ELFs (EXPLORATORY, non-official caliber).
#
#   bash testbenchs/coremark-pro-llm/build.sh [variant]
#
# Variants (default: o3):
#   o2   -- identical to testbenchs/coremark-pro/port (baseline, -O2)
#   o3   -- LLM round 1: -O3 -funroll-all-loops -finline-limit=500 on every TU
#   asm  -- LLM round 2: o3 + hand-written sha256 block-compression asm
#           (sha256_asm.S, Zbb roriw/rev8, K table load instead of lui/addiw)
#
# Artifacts land in testbenchs/coremark-pro-llm/build-<variant>/:
#   sha-perf.elf lin-perf.elf par-perf.elf   per-workload -i1 -v0 (ITERS=1)
#   coremark-pro.elf                          merged 3-workload suite (same ITERS)
#   cflags.txt                                arch/opt/defs actually used
#
# The upstream source tree is never modified: the sha asm variant compiles a
# offline *copy* of sha256.c from $B/src (same trick as coremark-asm10).
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
ROOT=$(cd "$HERE/../../" && pwd)
. "$ROOT/utils/paths.sh"
export PATH="$QY_XPACK_TOOLCHAIN:$PATH"

VAR="${1:-o3}"
case "$VAR" in
  o2)  OPT="-O2 -std=gnu99" ;;
  o3)  OPT="-O3 -std=gnu99 -funroll-all-loops -finline-limit=500" ;;
  o2u) OPT="-O2 -std=gnu99 -funroll-all-loops -finline-limit=500" ;;
  asm) OPT="-O3 -std=gnu99 -funroll-all-loops -finline-limit=500" ;;
  # final = the per-workload combination the report scores: sha 用手写压缩轮（asm），
  # lin 只用展开（-O2 展开，因为 -O3 会让 linpack 的 accuracy 自检跌破 11 位），
  # par 用 -O3+全展开（整数 CRC 自检，不受浮点重排影响）。
  final) OPT="-O3 -std=gnu99 -funroll-all-loops -finline-limit=500" ;;
  *) echo "unknown variant: $VAR (o2|o2u|o3|asm|final)" >&2; exit 2 ;;
esac
OPT_LIN="-O2 -std=gnu99"   # 采信口径：linpack 必须与基线同一份浮点求值，任何展开都被 accuracy 自检否掉

CC=riscv64-unknown-elf-gcc
ARCH="-march=rv64gc_zba_zbb_zbc_zbs_zicsr_zifencei -mabi=lp64d -mcmodel=medany"
CFLAGS="$ARCH $OPT -ffunction-sections -fdata-sections -fno-common"
DEFS="-DHOST_EXAMPLE_CODE=1 -DEE_SIZEOF_PTR=8 -DEE_PTR_ALIGN=8 -DEE_SIZEOF_LONG=8 \
 -DEE_SIZEOF_INT=4 -DUSE_SINGLE_CONTEXT=1 -DHAVE_SYS_STAT_H=0 -DSTUB_STAT=1 \
 -DNO_ALIGNED_ALLOC=1 -DHAVE_DIRENT_H=0 -DGCC_INLINE_MACRO=1 \
 -DNO_RESTRICT_QUALIFIER=1 -DNDEBUG \
 -DHAVE_FILEIO=0 -DFAKE_FILEIO=1 -DHAVE_VSSCANF=0 -DHAVE_VFSCANF=0"

UP="$ROOT/testbenchs/coremark-pro/upstream"
PORT="$ROOT/testbenchs/coremark-pro/port"
B="$HERE/build-$VAR"
INC="-I$PORT -I$UP/mith/al/include -I$UP/mith/include"

mkdir -p "$B"
rm -rf "$B/o"; mkdir -p "$B/o"

MITH_SRC="$UP/mith/src/md5.c $UP/mith/src/mith_lib.c $UP/mith/src/mith_workload.c
          $UP/mith/src/th_bignum.c $UP/mith/src/th_encode.c $UP/mith/src/th_getopt.c
          $UP/mith/src/th_lib.c $UP/mith/src/th_math.c $UP/mith/src/th_rand.c"
AL_SRC="$UP/mith/al/src/al_single.c $UP/mith/al/src/al_smp.c $UP/mith/al/src/al_file.c $PORT/th_al.c"

VP="$PORT $UP/mith/src $UP/mith/al/src \
   $UP/workloads/sha-test $UP/benchmarks/darkmark/sha \
   $UP/workloads/linear_alg-mid-100x100-sp $UP/benchmarks/fp/linpack $UP/benchmarks/fp/linpack/ref \
   $UP/workloads/parser-125k $UP/benchmarks/darkmark/parser"

# resolve a bare .c name through the vpath list (same order as the port Makefile)
vpfind() {
  local n=$1 d
  for d in $VP; do [ -f "$d/$n" ] && { echo "$d/$n"; return 0; }; done
  echo "cannot vpfind $n" >&2; return 1
}

# ---- sha asm variant: offline copy of sha256.c -----------------------------
SHA_SRC=""
if [ "$VAR" = "asm" ] || [ "$VAR" = "final" ]; then
  mkdir -p "$B/src"
  cp "$UP/benchmarks/darkmark/sha/sha256.c" "$B/src/sha256.c"
  python3 "$HERE/patch_sha_asm.py" "$B/src/sha256.c"
  SHA_SRC="$B/src/sha256.c"
  $CC ${ARCH%% -mcmodel*} -mcmodel=medany -c "$HERE/sha256_asm.S" -o "$B/o/sha256_asm.o"
fi

# ---- per-workload build ---------------------------------------------------
# $1 = out prefix, $2 = workload main .c, $3.. = extra kernel .c files
# env: WLDEFS (argv/defines for the workload main), EXTRA_INC
build_wl() {
  local out=$1 main_c=$2 prog=$3; shift 3
  local objs=() f o
  for f in $MITH_SRC $AL_SRC; do
    o="$B/o/$(basename "${f%.c}").o"
    [ -f "$o" ] || $CC $CFLAGS $DEFS $INC -c "$f" -o "$o"
    objs+=("$o")
  done
  # syscalls carries BM_PROGNAME/BM_ARGV*, so it is rebuilt per workload
  $CC $CFLAGS $DEFS $INC "${WLDS[@]}" -DBM_PROGNAME=\"$prog\" -c "$PORT/syscalls.c" -o "$B/o/syscalls-$out.o"
  objs+=("$B/o/syscalls-$out.o")
  [ -f "$B/o/crt0.o" ] || $CC $ARCH -c "$PORT/crt0.S" -o "$B/o/crt0.o"
  objs+=("$B/o/crt0.o")
  for f in "$main_c" "$@"; do
    local base src; base=$(basename "${f%.c}")
    o="$B/o/$out-$base.o"
    src=$f
    [ -f "$src" ] || src=$(vpfind "$f")
    if { [ "$VAR" = "asm" ] || [ "$VAR" = "final" ]; } && [ "$base" = "sha256" ]; then src=$SHA_SRC; fi
    $CC ${WL_CFLAGS:-$CFLAGS} $DEFS $INC $WLINC ${WLCDEFS:-} -c "$src" -o "$o"
    objs+=("$o")
  done
  $CC $ARCH -nostartfiles -T "$PORT/link.ld" -Wl,--gc-sections \
      -Wl,-Map,"$B/$out.map" -o "$B/$out.elf" "${objs[@]}" ${EXTRA_OBJS:-} -lc -lm -lgcc
  echo "  $B/$out.elf"
}

PERF=(-DBM_ARGV1=\"-i1\" -DBM_ARGV2=\"-v0\")

WLDS=("${PERF[@]}"); WLINC="-I$UP/benchmarks/darkmark/sha"
EXTRA_OBJS=""
if [ "$VAR" = "asm" ] || [ "$VAR" = "final" ]; then EXTRA_OBJS="$B/o/sha256_asm.o"; fi
build_wl sha-perf "$(vpfind sha-test.c)" sha-test sha256.c shabench.c
EXTRA_OBJS=""

WLDS=("${PERF[@]}" -DUSE_FP32=1); WLINC="-I$UP/benchmarks/fp/linpack"
WL_CFLAGS=""
if [ "$VAR" = "final" ]; then WL_CFLAGS="$ARCH $OPT_LIN -ffunction-sections -fdata-sections -fno-common"; fi
build_wl lin-perf "$(vpfind linear_alg-mid-100x100-sp.c)" linear_alg-mid-100x100-sp \
    linpack.c inputs_f32.c
WL_CFLAGS=""

WLDS=("${PERF[@]}"); WLINC="-I$UP/benchmarks/darkmark/parser -include stdio.h"
build_wl par-perf "$(vpfind parser-125k.c)" parser-125k parser.c ezxml.c

# ---- reduced-size probe tags (fast A/B; NOT used for reported numbers) ----
# linpack: -n/-l are parsed out of the "-D=" dataset string; parser: -i selects
# the preset row.  Same source, same self-check, only a smaller data set.
if [ "${PROBE:-0}" = "1" ]; then
  WLDS=("${PERF[@]}" -DUSE_FP32=1 "-DBM_ARGV3=\"-D=-n${PROBE_LIN_N:-20}\"")
  WLINC="-I$UP/benchmarks/fp/linpack"
  build_wl probe-lin "$(vpfind linear_alg-mid-100x100-sp.c)" linear_alg-mid-100x100-sp \
      linpack.c inputs_f32.c
  # full-size matrix, 1 outer iteration: the accuracy self-check stays exactly
  # the n=100 one, only ~7x shorter than the scored run (3 solves vs 21)
  WLDS=("${PERF[@]}" -DUSE_FP32=1 "-DBM_ARGV3=\"-D=-l1\"")
  WLINC="-I$UP/benchmarks/fp/linpack"
  build_wl probe-linl "$(vpfind linear_alg-mid-100x100-sp.c)" linear_alg-mid-100x100-sp \
      linpack.c inputs_f32.c
  WLDS=("${PERF[@]}" "-DBM_ARGV3=\"-D=-i2\"")
  WLINC="-I$UP/benchmarks/darkmark/parser -include stdio.h"
  build_wl probe-par "$(vpfind parser-125k.c)" parser-125k parser.c ezxml.c
fi

# verification tag (-v1): prints the digest, which must equal the official
# preset's expected_digest (that byte compare is what t_run_test does too).
WLDS=(-DBM_ARGV1=\"-v1\"); WLINC="-I$UP/benchmarks/darkmark/sha"
EXTRA_OBJS=""
if [ "$VAR" = "asm" ] || [ "$VAR" = "final" ]; then EXTRA_OBJS="$B/o/sha256_asm.o"; fi
build_wl sha-ver "$(vpfind sha-test.c)" sha-test sha256.c shabench.c

# cycle micro-benchmark: sha2() over MB_NBLK blocks, reports rdcycle delta
WLDS=("${PERF[@]}"); WLINC="-I$UP/benchmarks/darkmark/sha"
WLCDEFS="-DMB_NBLK=${MB_NBLK:-512}"
build_wl mb-sha "$HERE/mb_sha.c" mb-sha sha256.c
WLCDEFS=""
EXTRA_OBJS=""

WLDS=("${PERF[@]}"); WLINC=""

# ---- merged suite ELF -----------------------------------------------------
# Each workload main is renamed (wl_<name>_main); suite_main.c calls them in the
# official "coremarkpro" workload order with the same argv the perf ELFs use.
SUITE_OBJS=()
for f in $MITH_SRC; do SUITE_OBJS+=("$B/o/$(basename "${f%.c}").o"); done
for f in $AL_SRC;    do SUITE_OBJS+=("$B/o/$(basename "${f%.c}").o"); done
SUITE_OBJS+=("$B/o/crt0.o")
$CC $CFLAGS $DEFS $INC -DBM_PROGNAME=\"coremark-pro\" -c "$PORT/syscalls.c" -o "$B/o/syscalls-suite.o"
SUITE_OBJS+=("$B/o/syscalls-suite.o")

suite_tu() { # $1 = out tag, $2 = source, rest = -D/-I extras
  local tag=$1 src=$2; shift 2
  $CC $CFLAGS $DEFS $INC -Dmain=wl_${tag}_main -DBM_ARGV1=\"-i1\" -DBM_ARGV2=\"-v0\" "$@" \
      -c "$src" -o "$B/o/suite-$tag.o"
  SUITE_OBJS+=("$B/o/suite-$tag.o")
}
suite_tu sha "$(vpfind sha-test.c)" -I"$UP/benchmarks/darkmark/sha"
suite_tu lin "$(vpfind linear_alg-mid-100x100-sp.c)" -DUSE_FP32=1 -I"$UP/benchmarks/fp/linpack"
suite_tu par "$(vpfind parser-125k.c)" -I"$UP/benchmarks/darkmark/parser" -include stdio.h
for k in sha256.c shabench.c linpack.c inputs_f32.c parser.c ezxml.c; do
  base=$(basename "${k%.c}")
  src=$(vpfind "$k")
  extra=""
  case $k in sha*) extra="-I$UP/benchmarks/darkmark/sha";; linpack*|inputs_f32*) extra="-DUSE_FP32=1 -I$UP/benchmarks/fp/linpack";; *) extra="-I$UP/benchmarks/darkmark/parser -include stdio.h";; esac
  if { [ "$VAR" = "asm" ] || [ "$VAR" = "final" ]; } && [ "$base" = "sha256" ]; then src=$SHA_SRC; fi
  sufc="$CFLAGS"
  if [ "$VAR" = "final" ] && { [ "$base" = "linpack" ] || [ "$base" = "inputs_f32" ]; }; then
    sufc="$ARCH $OPT_LIN -ffunction-sections -fdata-sections -fno-common"
  fi
  $CC $sufc $DEFS $INC $extra -c "$src" -o "$B/o/suite-$base.o"
  SUITE_OBJS+=("$B/o/suite-$base.o")
done
$CC $CFLAGS $DEFS $INC -c "$HERE/suite_main.c" -o "$B/o/suite_main.o"
SUITE_OBJS+=("$B/o/suite_main.o")
$CC $CFLAGS $DEFS $INC -DSUITE_PROBE=1 -c "$HERE/suite_main.c" -o "$B/o/suite_main_probe.o"
if [ "$VAR" = "asm" ] || [ "$VAR" = "final" ]; then SUITE_OBJS+=("$B/o/sha256_asm.o"); fi
$CC $ARCH -nostartfiles -T "$PORT/link.ld" -Wl,--gc-sections \
    -Wl,-Map,"$B/coremark-pro.map" -o "$B/coremark-pro.elf" "${SUITE_OBJS[@]}" -lc -lm -lgcc
echo "  $B/coremark-pro.elf"

# reduced-data twin of the suite: validates the merged binary end-to-end in a
# few million cycles (same main, same self-check, smaller data sets)
$CC $ARCH -nostartfiles -T "$PORT/link.ld" -Wl,--gc-sections \
    -Wl,-Map,"$B/coremark-pro-probe.map" -o "$B/coremark-pro-probe.elf" \
    ${SUITE_OBJS[@]/suite_main.o/suite_main_probe.o} -lc -lm -lgcc
echo "  $B/coremark-pro-probe.elf"

# ---- record ---------------------------------------------------------------
{
  echo "variant=$VAR"
  echo "gcc=$($CC -dumpfullversion)"
  echo "arch=$ARCH"
  echo "opt=$OPT"
  echo "opt_lin=$( [ "$VAR" = "final" ] && echo "$OPT_LIN" || echo "$OPT" )"
  echo "defs=$DEFS"
  echo "iters=1 (perf tags -i1 -v0)"
} > "$B/cflags.txt"
( cd "$B" && sha256sum ./*.elf > sha256sum.txt && cat sha256sum.txt )
