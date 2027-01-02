#!/usr/bin/env bash
# run.sh — PIC 单元 TB（openpif_pic_top：PLIC + CLINT + AXI4 从口）
#
# 用法:
#   bash verification/tb/unit/pic/run.sh            # 构建（增量）+ 跑
#   bash verification/tb/unit/pic/run.sh --rebuild  # 丢掉 obj 重编
#   OUT_DIR=/path bash verification/tb/unit/pic/run.sh
#
# 判据: stdout 出现 `RESULT tb_openpif_pic_top PASS` 且 `errors=0`。
# 本机 Verilator 只做免 license 快检；签核以 VCS 回归为准。
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
. "$ROOT/utils/paths.sh" 2>/dev/null || true
OUT=${OUT_DIR:-${QY_TMP:-/tmp/newtest}/openpif_pic_tb}
OBJ="$OUT/obj"
JOBS=${JOBS:-8}
REBUILD=0
for a in "$@"; do
  case "$a" in
    --rebuild) REBUILD=1 ;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg $a" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUT"
command -v verilator >/dev/null || { echo "verilator missing" >&2; exit 2; }

RTL="$ROOT/rtl/pic/openpif_pic_top.sv $ROOT/rtl/pic/openpif_pic_plic.sv $ROOT/rtl/pic/openpif_pic_clint.sv"
TB="$HERE/tb_openpif_pic_top.sv"
FP=$( { stat -c '%n %s' $RTL "$TB"; } | md5sum | cut -d' ' -f1 )
FPF="$OUT/.src_fp"

if [ "$REBUILD" -eq 1 ] && [ -d "$OBJ" ]; then mv "$OBJ" "$OBJ.bak.$(date +%s)"; fi
if [ "$REBUILD" -eq 1 ] || [ ! -x "$OBJ/pic_sim" ] || [ ! -f "$FPF" ] || [ "$(< "$FPF")" != "$FP" ]; then
  echo "[pic] verilator build (fp=$FP) ..."
  # shellcheck disable=SC2086
  verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
      -I"$HERE" --top-module tb_openpif_pic_top -j "$JOBS" \
      -Mdir "$OBJ" -o pic_sim $RTL "$TB" > "$OUT/build.log" 2>&1 || {
    echo "BUILD FAIL（见 $OUT/build.log）" >&2; tail -40 "$OUT/build.log" >&2; exit 1; }
  printf '%s\n' "$FP" > "$FPF"
else
  echo "[pic] reuse build (fp=$FP)"
fi

( builtin cd "$OUT" && "$OBJ/pic_sim" ) 2>&1 | tee "$OUT/sim.log"
rc=${PIPESTATUS[0]}
if grep -qF "RESULT tb_openpif_pic_top PASS" "$OUT/sim.log" && [ "$rc" -eq 0 ]; then
  echo "[pic] PASS"
  exit 0
fi
echo "[pic] FAIL (rc=$rc)" >&2
exit 1
