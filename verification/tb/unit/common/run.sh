#!/usr/bin/env bash
# verification/tb/unit/common/run.sh — common RTL 单元回归（Verilator --binary，确定性）
#
# 用法:
#   bash verification/tb/unit/common/run.sh
#   bash verification/tb/unit/common/run.sh tb_openpif_rst_sync
#   OUT_DIR=/tmp/qy_common bash verification/tb/unit/common/run.sh
#
# 退出码 0 = 所有 TB 打印 "PASS n, FAIL 0"（n>0）。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
if [ -n "${WBS_LOG_ID:-}" ]; then
  ID_SUFFIX="-$(printf '%s' "$WBS_LOG_ID" | tr -c 'A-Za-z0-9._-' '-')"
else
  ID_SUFFIX=""
fi
OUT=${OUT_DIR:-$HERE/build$ID_SUFFIX}
RTL="$ROOT/rtl"

TBS=("$@")
[ "${#TBS[@]}" -eq 0 ] && TBS=(tb_openpif_rst_sync)

mkdir -p "$OUT"
fail=0
for tb in "${TBS[@]}"; do
  src="$HERE/$tb.sv"
  if [ ! -f "$src" ]; then
    echo "MISSING $tb"; fail=1; continue
  fi
  case "$tb" in
    tb_openpif_rst_sync) SRC=("$RTL/common/openpif_rst_sync.sv") ;;
    *) echo "SKIP $tb (未登记源文件)"; fail=1; continue ;;
  esac
  obj="$OUT/$tb"
  rm -rf "$obj"
  if ! verilator --binary --timing -j 0 -Wno-fatal -Wno-UNUSEDPARAM \
        --top-module "$tb" -Mdir "$obj" "${SRC[@]}" "$src" \
        >"$OUT/$tb.build.log" 2>&1; then
    echo "TB $tb: BUILD FAIL ($OUT/$tb.build.log)"
    fail=1
    continue
  fi
  if ! timeout 120 "$obj/V$tb" >"$OUT/$tb.run.log" 2>&1; then
    echo "TB $tb: RUN FAIL ($OUT/$tb.run.log)"
    fail=1
    continue
  fi
  line=$(grep -E '^PASS [0-9]+, FAIL [0-9]+' "$OUT/$tb.run.log" | tail -1)
  n=$(printf '%s' "$line" | sed -E 's/^PASS ([0-9]+), FAIL ([0-9]+)/\1/')
  m=$(printf '%s' "$line" | sed -E 's/^PASS ([0-9]+), FAIL ([0-9]+)/\2/')
  n=${n:-0}; m=${m:-1}
  echo "TB $tb: PASS $n, FAIL $m"
  if [ "$m" -ne 0 ] || [ "$n" -eq 0 ]; then
    fail=1
    grep -E '^FAIL:' "$OUT/$tb.run.log" | head -20
  fi
done

if [ "$fail" -ne 0 ]; then
  echo "RESULT: FAILURES"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
