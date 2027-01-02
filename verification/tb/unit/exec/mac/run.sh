#!/usr/bin/env bash
# run.sh — MAC 第三源前递（I-639）单元回归
#
# 用法: bash verification/tb/unit/exec/mac/run.sh [tb_name ...]
#   缺省跑本目录全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/。
#   退出码 0 仅当所有 TB 打印 "TB <name>: PASS n, FAIL 0"。
#
# 依赖: verilator (>= 5.0, 需 --binary 与 --timing)。全树文件表（包优先）。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../../" && pwd)
if [ -n "${WBS_LOG_ID:-}" ]; then ID_SUFFIX="-$WBS_LOG_ID"; else ID_SUFFIX=""; fi
BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX}"
JOBS=$(nproc 2>/dev/null || echo 2)

if [ "$#" -gt 0 ]; then
  TBS=("$@")
else
  TBS=()
  for f in "$HERE"/tb_*.sv; do TBS+=("$(basename "$f" .sv)"); done
fi

RTL_ALL=$( { find "$ROOT/rtl" -name '*_pkg.sv' | sort
             find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort; } | tr '\n' ' ')

mkdir -p "$BUILD"
pass=0; fail=0; total=0
for tb in "${TBS[@]}"; do
  src="$HERE/$tb.sv"
  [ -f "$src" ] || { echo "MISSING $tb"; fail=$((fail+1)); continue; }
  obj="$BUILD/$tb"; log="$BUILD/$tb.log"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  if ! verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-UNUSEDPARAM \
        -I"$ROOT" \
        -Wno-DECLFILENAME -Wno-TIMESCALEMOD -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
        -Wno-UNUSEDSIGNAL -Wno-PINMISSING --language 1800-2017 \
        --top-module "$tb" -Mdir "$obj" -o "$tb" \
        $RTL_ALL "$src" > "$log" 2>&1; then
    echo "BUILD-FAIL $tb (see $log)"; fail=$((fail+1)); continue
  fi
  if ! timeout 300 "$obj/$tb" >> "$log" 2>&1; then
    echo "RUN-FAIL $tb (see $log)"; fail=$((fail+1)); continue
  fi
  np=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\1/p' "$log" | tail -1)
  nf=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\2/p' "$log" | tail -1)
  if [ -z "$np" ] || [ -z "$nf" ]; then echo "NO-RESULT $tb (see $log)"; fail=$((fail+1)); continue; fi
  total=$((total + np + nf))
  if [ "$nf" -ne 0 ]; then echo "TB $tb: PASS $np, FAIL $nf"; fail=$((fail+1));
  else echo "TB $tb: PASS $np, FAIL $nf"; pass=$((pass+1)); fi
done
echo "mac unit: pass=$pass fail=$fail checks=$total"
[ "$fail" -eq 0 ] || { echo "RESULT: FAILURES"; exit 1; }
echo "RESULT: ALL PASS"
exit 0
