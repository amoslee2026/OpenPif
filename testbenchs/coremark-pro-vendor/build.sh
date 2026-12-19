#!/usr/bin/env bash
# build.sh — CoreMark-PRO 官方 9-workload 套件（EEMBC 源码 + CMP01 裸机 port glue）构建。
#
# 口径（VERIFIED，见 upstream/Makefile.mak / util/make/*.mak）:
#   * 上游**没有**「单一合并 suite 二进制」：每个 workload 目录各自 `IMAGE = $(DIR_IMG)/<name>`
#     （workloads/*/Makefile），一个 workload 一个 ELF；官方 `run-all` 逐个跑，
#     `certify-process` 逐个跑 1 次 -v1 + 3 次 -v0 取中位数，最后由
#     `util/perl/cert_mark.pl` 算 score = 1000 * geomean(ips_i / ref_i)。
#   * 因此本脚本按官方口径产出 **9 个官方源码 ELF**（每 workload 一支），不合并、不改 workload 主体。
#   * 编译器/宏/链接脚本与既有 `testbenchs/coremark-pro/port/` 完全一致（同一 port glue），
#     保证与 freeze `70e06f276` 的 per-workload 结果可逐拍比较。
#
# 用法:
#   bash testbenchs/coremark-pro-official/build.sh              # 全部 9 workload x {ver,perf}
#   bash testbenchs/coremark-pro-official/build.sh sha-test     # 单个 workload
#   MODES=perf bash ... build.sh                                    # 只建 perf 档
#   JOBS=16 bash ... build.sh
#
# 产物: <this dir>/build/<wld>-<mode>.elf  +  build/MANIFEST.txt（flags + sha256）
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../" && pwd)
. "$ROOT/utils/paths.sh"
export PATH="$QY_XPACK_TOOLCHAIN:$PATH"

UP=${CMP_UPSTREAM:-$ROOT/testbenchs/coremark-pro/upstream}
if [ ! -d "$UP/mith" ]; then
  # upstream/ 是 .gitignore 的 EEMBC 浅克隆，不会进 worktree；借用同一仓库主 checkout 的源码
  GCD=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)
  UP=$(cd "$GCD/.." && pwd)/testbenchs/coremark-pro/upstream
fi
[ -d "$UP/mith" ] || { echo "upstream sources not found (set CMP_UPSTREAM=)" >&2; exit 2; }
PORT=$ROOT/testbenchs/coremark-pro/port
OUT=$HERE/build
JOBS=${JOBS:-16}
MODES=${MODES:-"ver perf"}

CC=${CC:-riscv64-unknown-elf-gcc}
ARCH="-march=rv64gc_zba_zbb_zbc_zbs_zicsr_zifencei -mabi=lp64d -mcmodel=medany"
OPT="-O2 -std=gnu99 -ffunction-sections -fdata-sections -fno-common"
DEFS=" -DHOST_EXAMPLE_CODE=1 -DEE_SIZEOF_PTR=8 -DEE_PTR_ALIGN=8 -DEE_SIZEOF_LONG=8 \
 -DEE_SIZEOF_INT=4 -DUSE_SINGLE_CONTEXT=1 -DHAVE_SYS_STAT_H=0 -DSTUB_STAT=1 \
 -DNO_ALIGNED_ALLOC=1 -DHAVE_DIRENT_H=0 -DGCC_INLINE_MACRO=1 \
 -DNO_RESTRICT_QUALIFIER=1 -DNDEBUG \
 -DHAVE_FILEIO=0 -DFAKE_FILEIO=1 -DHAVE_VSSCANF=0 -DHAVE_VFSCANF=0 "
INC="-I$PORT -I$UP/mith/al/include -I$UP/mith/include"
# 强制 port 的 th_cfg.h 生效：upstream 的 mith/al/include/th_cfg.h 与 port 版同 guard(THCFG_H)
# 但因 `th_types.h` 就在同目录，裸 `#include "th_cfg.h"` 会命中 upstream 版（含 HAVE_FILEIO=0 的 #error）。
# -include 先占 guard ⇒ 全 TU 统一用 CMP01 裸机配置（与既有 port 8 支 ELF 同一份配置内容）。
CFG="-include $PORT/th_cfg.h"

MITH=" $UP/mith/src/md5.c $UP/mith/src/mith_lib.c $UP/mith/src/mith_workload.c \
 $UP/mith/src/th_bignum.c $UP/mith/src/th_encode.c $UP/mith/src/th_getopt.c \
 $UP/mith/src/th_lib.c $UP/mith/src/th_math.c $UP/mith/src/th_rand.c "
AL=" $UP/mith/al/src/al_single.c $UP/mith/al/src/al_smp.c $UP/mith/al/src/al_file.c $PORT/th_al.c "

DEFS_V='-DBM_ARGV1="-v1"'
DEFS_P='-DBM_ARGV1="-i1" -DBM_ARGV2="-v0"'

export CC ARCH OPT DEFS INC CFG

k() { # k <dir> <names...> -> absolute .c list
  local d=$1; shift; local n; for n in "$@"; do printf '%s/%s.c ' "$d" "$n"; done
}

# ---- 每个 workload 的官方源码/宏（对照 upstream workloads/*/Makefile + benchmarks/*/Makefile）----
wl_sources() {
  case $1 in
    cjpeg-rose7-preset)
      echo "$UP/workloads/cjpeg-rose7-preset/cjpeg-rose7-preset.c"
      k "$UP/benchmarks/consumer_v2/cjpeg" bmark_lite bm_lib cdjpeg cjpeg filedata \
        jcapimin jcapistd jccoefct jccolor jcdctmgr jchuff jcinit jcmainct \
        jcmarker jcmaster jcomapi jcparam jcprepct jcsample jdatadst jerror \
        jfdctint jmemansi jmemmgr jutils rdbmp
      k "$UP/benchmarks/consumer_v2/cjpeg/data" Rose256_bmp goose_bmp ;;
    core)
      echo "$UP/workloads/core/core.c"
      k "$UP/benchmarks/core" core_mith core_matrix core_list_join core_state core_util core_portme ;;
    loops-all-mid-10k-sp)
      echo "$UP/workloads/loops-all-mid-10k-sp/loops-all-mid-10k-sp.c"
      k "$UP/benchmarks/fp/loops" loops
      k "$UP/benchmarks/fp/loops/ref-sp" 1k 10k 100k 1kdot 10kdot 100kdot 100 32 ;;
    nnet_test)
      echo "$UP/workloads/nnet_test/nnet_test.c"
      k "$UP/benchmarks/fp/nnet" nnet
      k "$UP/benchmarks/fp/nnet/ref" letters 1letter ;;
    parser-125k)
      echo "$UP/workloads/parser-125k/parser-125k.c"
      k "$UP/benchmarks/darkmark/parser" parser ezxml ;;
    radix2-big-64k)
      echo "$UP/workloads/radix2-big-64k/radix2-big-64k.c"
      k "$UP/benchmarks/fp/fft_radix2" fft_radix2
      k "$UP/benchmarks/fp/fft_radix2/ref" data3_big
      k "$UP/benchmarks/fp/preset" fake_3 ;;
    sha-test)
      echo "$UP/workloads/sha-test/sha-test.c"
      k "$UP/benchmarks/darkmark/sha" sha256 shabench ;;
    linear_alg-mid-100x100-sp)
      echo "$UP/workloads/linear_alg-mid-100x100-sp/linear_alg-mid-100x100-sp.c"
      k "$UP/benchmarks/fp/linpack" linpack
      k "$UP/benchmarks/fp/linpack/ref" inputs_f32 ;;
    zip-test)
      echo "$UP/workloads/zip-test/zip-test.c"
      k "$UP/benchmarks/darkmark/zip" zip_darkmark
      k "$UP/benchmarks/darkmark/zip/zlib-1.2.8" adler32 crc32 deflate infback inffast \
        inflate inftrees trees zutil compress uncompr gzclose gzlib ;;
    *) return 1 ;;
  esac
}

# workload 级附加宏/头路径（workloads/*/Makefile 的 WORKLOAD_DEFINES + benchmarks/*/preset.mak 的 KERNEL_DEFINES）
wl_defs() {
  case $1 in
    cjpeg-rose7-preset) echo "-DUSE_PRESET=1 -DSELECT_PRESET_ID=1 -I$UP/benchmarks/consumer_v2/cjpeg -I$UP/benchmarks/consumer_v2/cjpeg/data" ;;
    core)               echo "-DUSE_CRC_TABLE=1" ;;
    loops-all-mid-10k-sp) echo "-DUSE_FP32=1 -I$UP/benchmarks/fp/loops" ;;
    nnet_test)          echo "-I$UP/benchmarks/fp/nnet" ;;
    parser-125k)        echo "-I$UP/benchmarks/darkmark/parser -include stdio.h" ;;
    radix2-big-64k)     echo "-DSELECT_PRESET=1 -I$UP/benchmarks/fp/fft_radix2" ;;
    sha-test)           echo "-I$UP/benchmarks/darkmark/sha" ;;
    linear_alg-mid-100x100-sp) echo "-DUSE_FP32=1 -DSP=1 -I$UP/benchmarks/fp/linpack" ;;
    zip-test)           echo "-DMITH_MEMORY_ONLY_VERSION=1 -DZLIB_COMPAT_ALL -DZLIB_ANSI -I$UP/benchmarks/darkmark/zip/zlib-1.2.8 -Wno-error=implicit-function-declaration" ;;
    *) return 1 ;;
  esac
}

compile_one() { # <src> <objdir> <extra defines>
  local f=$1 dir=$2 extra=$3 o
  o="$dir/$(basename "$f" .c).o"
  if [ -f "$o" ] && [ "$o" -nt "$f" ]; then return 0; fi
  # shellcheck disable=SC2086
  $CC $ARCH $OPT $DEFS $INC $CFG $extra -c -o "$o" "$f"
}
export -f compile_one

build_wl() { # <wld>: 对象只编一遍（ver/perf 仅 syscalls.o 的 argv 不同），两种模式各链接一次
  local wl=$1 dir="$OUT/$wl" mode argv_defs wdefs srcs o
  wdefs=$(wl_defs "$wl")
  srcs=$(wl_sources "$wl")
  mkdir -p "$dir"

  o="$dir/crt0.o"
  [ -f "$o" ] || $CC $ARCH -c -o "$o" "$PORT/crt0.S"

  # shellcheck disable=SC2086
  printf '%s\n' $MITH $AL $srcs | xargs -P "$JOBS" -I{} bash -c 'compile_one "$1" "$2" "$3"' _ {} "$dir" "$wdefs"

  for mode in $MODES; do
    [ "$mode" = ver ] && argv_defs=$DEFS_V || argv_defs=$DEFS_P
    # shellcheck disable=SC2086
    $CC $ARCH $OPT $DEFS $INC $CFG -DBM_PROGNAME=\"$wl\" $argv_defs -c -o "$dir/syscalls-$mode.o" "$PORT/syscalls.c"
    # shellcheck disable=SC2086
    $CC $ARCH -nostartfiles -T "$PORT/link.ld" -Wl,--gc-sections \
        -Wl,-Map,"$OUT/$wl-$mode.map" -o "$OUT/$wl-$mode.elf" \
        $(printf '%s ' "$dir"/*.o | sed -E "s|$dir/syscalls-[a-z]+\.o||g") "$dir/syscalls-$mode.o" -lc -lm -lgcc
    printf '%s %s %s\n' "$wl" "$mode" "$(sha256sum "$OUT/$wl-$mode.elf" | cut -d' ' -f1)" >> "$MAN"
    echo "[build] $wl-$mode.elf  $(du -h "$OUT/$wl-$mode.elf" | cut -f1)"
  done
}

ALL_WL="cjpeg-rose7-preset core loops-all-mid-10k-sp nnet_test parser-125k radix2-big-64k sha-test linear_alg-mid-100x100-sp zip-test"
SEL=${*:-$ALL_WL}

mkdir -p "$OUT"
MAN=$OUT/MANIFEST.txt
: > "$MAN"

for wl in $SEL; do
  wl_sources "$wl" >/dev/null || { echo "unknown workload: $wl" >&2; exit 2; }
  build_wl "$wl"
done

# 清单始终覆盖 build/ 下**全部** ELF（单 workload 增量构建不会吃掉已有条目）
: > "$MAN"
for e in "$OUT"/*.elf; do
  [ -f "$e" ] || continue
  b=$(basename "$e" .elf); mode=${b##*-}; wl=${b%-*}
  printf '%s %s %s\n' "$wl" "$mode" "$(sha256sum "$e" | cut -d' ' -f1)" >> "$MAN"
done
sort -k1,1 -k2,2 -o "$MAN" "$MAN"
{
  echo "# CoreMark-PRO official suite build manifest ($(date -Iseconds))"
  echo "# CC: $($CC --version | head -1)"
  echo "# ARCH: $ARCH"
  echo "# OPT: $OPT"
  echo "# DEFS:$DEFS"
  echo "# workload defs:"
  for w in $SEL; do printf '#   %-26s %s\n' "$w" "$(wl_defs "$w")"; done
  echo "# argv: ver=$DEFS_V ; perf=$DEFS_P"
  echo "# link: -nostartfiles -T $PORT/link.ld -Wl,--gc-sections -lc -lm -lgcc"
  echo "# <workload> <mode> <elf sha256>"
  cat "$MAN"
} > "$MAN.tmp" && mv "$MAN.tmp" "$MAN"
echo "[build] manifest: $MAN"
