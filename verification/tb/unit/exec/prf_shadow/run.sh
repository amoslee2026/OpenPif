#!/usr/bin/env bash
# verification/tb/unit/exec/prf_shadow/run.sh — I-633 回归：prf_shadow 的 g==3 例外与第三源口检查
#
# 期望：
#   case=0 (g=3 旧读者)          → 退出码 0（不报）
#   case=1 (g=0 真 stale)        → 非 0（报 BYPASS-MISMATCH）
#   case=2 (g=7 s1 前递新值)     → 退出码 0（不报）
#   case=3 (g=7 s1 旧值)         → 非 0（报）
#
# 用法: bash verification/tb/unit/exec/prf_shadow/run.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../../" && pwd)
RTL="$ROOT/rtl"
BUILD="${BUILD_DIR:-$HERE/build}"
JOBS=$(nproc 2>/dev/null || echo 2)
mkdir -p "$BUILD"

SRC=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
  "$RTL/exec/pkg/openpif_exec_pkg.sv"
  "$RTL/exec/openpif_prf_shadow.sv"
  "$HERE/tb_prf_shadow.sv"
)

fail=0
run_case() {
  local c=$1 expect=$2 name="c$1"
  local b="$BUILD/$name"
  mkdir -p "$b"
  verilator --binary --timing -j "$JOBS" -Wno-fatal \
    --top-module tb_prf_shadow --Mdir "$b" -o sim \
    -CFLAGS "-O1" "${SRC[@]}" >"$b/build.log" 2>&1 || {
      echo "TB prf_shadow case=$c: BUILD-FAIL（$b/build.log）"; return 1; }
  "$b/sim" "+case=$c" >"$b/run.log" 2>&1
  local rc=$?
  if [ "$expect" = 0 ]; then
    if [ "$rc" -eq 0 ]; then echo "TB prf_shadow case=$c: PASS(rc=0)";
    else echo "TB prf_shadow case=$c: FAIL(rc=$rc, expected 0)"; fail=1; fi
  else
    if [ "$rc" -ne 0 ] && grep -q "BYPASS-MISMATCH\|STALE-READ" "$b/run.log"; then
      echo "TB prf_shadow case=$c: PASS(rc=$rc, assertion fired)"
    else
      echo "TB prf_shadow case=$c: FAIL(rc=$rc, expected assertion)"; fail=1
    fi
  fi
}

run_case 0 0
run_case 1 1
run_case 2 0
run_case 3 1
[ "$fail" -eq 0 ] && echo "RESULT: ALL PASS" || echo "RESULT: FAIL"
exit "$fail"
