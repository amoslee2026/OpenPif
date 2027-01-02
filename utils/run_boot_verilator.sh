#!/usr/bin/env bash
# run_boot_verilator.sh — 在当前 main 的 RTL 上跑 Linux boot（OpenSBI -> kernel）smoke
#
# 用法:
#   utils/run_boot_verilator.sh                        # stage=opensbi, 12M 拍
#   utils/run_boot_verilator.sh --stage kernel --max-cycles 40000000
#   utils/run_boot_verilator.sh --rebuild --threads 8
#
# 组成: verification/tb/integration/boot/tb_boot.sv（openpif_soc + boot_axi_ram + DPI 装载）
#       boot_driver.cpp 负责拼镜像 / 串口阶段匹配
# 判据: stdout 出现 `RESULT boot PASS|FAIL <cycles>`；uart 落 <out>/uart.log
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
OUT=${BOOT_OUT:-/tmp/bootcur/run}
JOBS=${JOBS:-12}
THREADS=${THREADS:-4}
STAGE=opensbi
MAX_CYCLES=12000000
REBUILD=0
TRACE=${TRACE:-0}
IMG=${BOOT_IMG:-/tmp/PifSim/bootcur}

while [ $# -gt 0 ]; do
  case "$1" in
    --stage)      STAGE=$2; shift 2 ;;
    --max-cycles) MAX_CYCLES=$2; shift 2 ;;
    --jobs)       JOBS=$2; shift 2 ;;
    --threads)    THREADS=$2; shift 2 ;;
    --img)        IMG=$2; shift 2 ;;
    --out-dir)    OUT=$2; shift 2 ;;
    --rebuild)    REBUILD=1; shift ;;
    -h|--help)    sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
case "$STAGE" in
  opensbi) STAGE_NUM=1 ;;
  kernel)  STAGE_NUM=2 ;;
  init)    STAGE_NUM=3 ;;
  *) echo "--stage must be opensbi|kernel|init" >&2; exit 2 ;;
esac
mkdir -p "$OUT"

PKGS=$(find "$ROOT/rtl" -name '*_pkg.sv' | sort)
SRCS=$(find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort)
HDRS=$(find "$ROOT/rtl" -name '*.svh' | sort)   # 只进指纹，不作编译单元
TB_SRCS="$ROOT/verification/tb/integration/boot/tb_boot.sv $ROOT/verification/tb/integration/boot/boot_axi_ram.sv $ROOT/verification/tb/integration/boot/boot_driver.cpp $ROOT/verification/tb/integration/boot/boot_main.cpp"

obj="$OUT/obj"
fp=$( { for f in $PKGS $SRCS $TB_SRCS $HDRS; do printf '%s ' "$f"; md5sum "$f"; done; echo "th=$THREADS"; echo "trace=$TRACE"; } | md5sum | cut -d' ' -f1 )
fpfile="$OUT/.src_fp"
if [ "$REBUILD" -eq 1 ] && [ -d "$obj" ]; then mv "$obj" "$obj.bak.$(date +%s)"; fi
if [ "$REBUILD" -eq 1 ] || [ ! -x "$obj/boot_sim" ] || [ ! -f "$fpfile" ] || [ "$(< "$fpfile")" != "$fp" ]; then
  echo "[boot] verilator build threads=$THREADS jobs=$JOBS (fp=$fp) ..."
  t0=$SECONDS
  # shellcheck disable=SC2086
  verilator --cc --exe --build --no-timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
      -I"$ROOT" --top-module tb_boot -j "$JOBS" --threads "$THREADS" \
      --x-assign fast --x-initial fast -CFLAGS "-O3 -march=native" \
      $( [ "$TRACE" = "1" ] && echo "--trace" ) \
      -MAKEFLAGS "OPT_FAST=-O3 OPT_GLOBAL=-O3" \
      -Mdir "$obj" -o boot_sim \
      $TB_SRCS $PKGS $SRCS > "$OUT/build.log" 2>&1 || {
    echo "BUILD FAIL（见 $OUT/build.log）" >&2; tail -40 "$OUT/build.log" >&2; exit 1; }
  printf '%s\n' "$fp" > "$fpfile"
  echo "[boot] build_wall=$((SECONDS - t0))s"
else
  echo "[boot] reuse build (fp=$fp)"
fi

echo "[boot] run stage=$STAGE (num=$STAGE_NUM) max_cycles=$MAX_CYCLES threads=$THREADS"
t0=$(date +%s.%N)
"$obj/boot_sim" \
  +fw="$IMG/fw_dynamic.elf" +kernel="$IMG/Image" +dtb="$IMG/dtb.bin" \
  +stub="$IMG/stub.bin" +info="$IMG/info.bin" +initrd="$IMG/initramfs.cpio.gz" \
  +kernel_addr=0x80200000 +dtb_addr=0x80181000 +stub_addr=0x80100000 \
  +info_addr=0x80180000 +initrd_addr=0x82400000 \
  +stage_num="$STAGE_NUM" +max_cycles="$MAX_CYCLES" +uart_log="$OUT/uart.log" \
  2>&1 | tee "$OUT/sim.log"
rc=${PIPESTATUS[0]}
t1=$(date +%s.%N)
cyc=$(sed -n 's/^RESULT boot \(PASS\|FAIL\) \([0-9]*\)$/\2/p' "$OUT/sim.log" | tail -1)
awk -v a="$t0" -v b="$t1" -v c="${cyc:-0}" 'BEGIN{
  w=b-a; if (w<0.001) w=0.001;
  printf "[boot] perf wall=%.2fs cycles=%d cycles/s=%.0f\n", w, c, c/w;
}'
if grep -q "^RESULT boot PASS" "$OUT/sim.log"; then
  echo "BOOT $STAGE PASS ${cyc:-0}"
  exit 0
fi
echo "BOOT $STAGE FAIL ${cyc:-0}"
exit 1
