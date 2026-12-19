#!/usr/bin/env bash
# run.sh — SoC 级 PIC 中断冒烟（core_top + pic_top + RAM，Verilator）
#
# 用法:
#   bash verification/tb/integration/soc_smoke/run.sh                 # 增量构建 + 跑
#   bash verification/tb/integration/soc_smoke/run.sh --rebuild       # 丢掉 obj 重编
#   bash verification/tb/integration/soc_smoke/run.sh --max-cycles N  # 周期上限（默认 400000）
#
# 产物: logs/soc_pic_smoke/{pic_smoke.elf,pic_smoke.hex,build.log,sim.log}
# 判据: `RESULT tb_soc_pic_smoke PASS`。
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
. "$ROOT/utils/paths.sh" 2>/dev/null || true
OUT="$ROOT/logs/soc_pic_smoke"
OBJ="$OUT/obj"
JOBS=${JOBS:-8}
MAX_CYCLES=400000
REBUILD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --rebuild)    REBUILD=1; shift ;;
    --max-cycles) MAX_CYCLES=$2; shift 2 ;;
    -h|--help)    sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUT"

TC=${QY_TOOLCHAIN:-}
[ -x "$TC/bin/riscv64-unknown-elf-gcc" ] || {
  echo "toolchain not found: $TC" >&2; exit 3; }

MARCH="-march=rv64imafdc_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64d -mcmodel=medany"
CFLAGS="$MARCH -O2 -nostdlib -nostartfiles -T$HERE/link.ld"

# ---- 1) 汇编 + 链接 + hex ------------------------------------------------
"$TC/bin/riscv64-unknown-elf-gcc" $CFLAGS -o "$OUT/pic_smoke.elf" "$HERE/pic_smoke.S" \
    > "$OUT/build_asm.log" 2>&1 || {
  echo "ASM FAIL（见 $OUT/build_asm.log）" >&2; tail -30 "$OUT/build_asm.log" >&2; exit 1; }
"$TC/bin/riscv64-unknown-elf-objdump" -d "$OUT/pic_smoke.elf" > "$OUT/pic_smoke.dis" 2>/dev/null
python3 "$ROOT/verification/tb/vendor/elf2hex.py" "$OUT/pic_smoke.elf" "$OUT/pic_smoke.hex" \
    --base 0x80000000 --json "$OUT/pic_smoke.json" >> "$OUT/build_asm.log" 2>&1 || {
  echo "ELF2HEX FAIL（见 $OUT/build_asm.log）" >&2; exit 1; }

# ---- 2) Verilator 构建 ----------------------------------------------------
PKGS=$(find "$ROOT/rtl" -name '*_pkg.sv' | sort)
SRCS=$(find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort)
TB_SRCS="$HERE/tb_soc_pic_smoke.sv $HERE/soc_pic_shim.sv $ROOT/verification/tb/integration/cluster/cluster_axi_ram.sv"
FP=$( { for f in $PKGS $SRCS $TB_SRCS; do stat -c '%n %s' "$f"; done; } | md5sum | cut -d' ' -f1 )
FPF="$OUT/.src_fp"

if [ "$REBUILD" -eq 1 ] && [ -d "$OBJ" ]; then mv "$OBJ" "$OBJ.bak.$(date +%s)"; fi
if [ "$REBUILD" -eq 1 ] || [ ! -x "$OBJ/soc_pic_sim" ] || [ ! -f "$FPF" ] || [ "$(< "$FPF")" != "$FP" ]; then
  echo "[soc_pic] verilator build (fp=$FP) ..."
  # shellcheck disable=SC2086
  verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
      -I"$ROOT" --top-module tb_soc_pic_smoke -j "$JOBS" \
      -Mdir "$OBJ" -o soc_pic_sim \
      $TB_SRCS $PKGS $SRCS > "$OUT/build.log" 2>&1 || {
    echo "BUILD FAIL（见 $OUT/build.log）" >&2; tail -40 "$OUT/build.log" >&2; exit 1; }
  printf '%s\n' "$FP" > "$FPF"
else
  echo "[soc_pic] reuse build (fp=$FP)"
fi

# ---- 3) 跑 ---------------------------------------------------------------
( builtin cd "$OUT" && "$OBJ/soc_pic_sim" +hex="$OUT/pic_smoke.hex" \
    +max_cycles="$MAX_CYCLES" ) 2>&1 | tee "$OUT/sim.log"
if rg -q "RESULT tb_soc_pic_smoke PASS" "$OUT/sim.log"; then
  echo "[soc_pic] PASS"
  exit 0
fi
echo "[soc_pic] FAIL" >&2
exit 1
