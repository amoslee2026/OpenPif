#!/usr/bin/env bash
# verification/tb/unit/core/retire/run.sh — core 退休/flush 语义层单元回归（Verilator --binary，确定性）
#
# 用法: bash verification/tb/unit/core/retire/run.sh [tb_name ...]
#   缺省跑本目录下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/，
#   退出码 0 仅当所有 TB 打印 "PASS n, FAIL 0"。
#
# 依赖：verilator（>= 5.0，需 --binary 与 --timing）。
# 默认 build/log 目录在设 WBS_LOG_ID 时加 -<id> 后缀（并行 agent 互不覆盖）；BUILD_DIR 可显式覆盖。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../../" && pwd)
if [ -n "${WBS_LOG_ID:-}" ]; then
  ID_SUFFIX="-$(printf '%s' "$WBS_LOG_ID" | tr -c 'A-Za-z0-9._-' '-')"
else
  ID_SUFFIX=""
fi
BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX}"
RTL="$ROOT/rtl"

COMMON=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
)
CORE_SRC=(
  "$RTL/core/openpif_retire.sv"
  "$RTL/core/openpif_flush_ctrl.sv"
)

if [ "$#" -gt 0 ]; then
  TBS=("$@")
else
  TBS=()
  for f in "$HERE"/tb_*.sv; do
    TBS+=("$(basename "$f" .sv)")
  done
fi

mkdir -p "$BUILD"
pass=0; fail=0; total_checks=0
declare -a FAILED

for tb in "${TBS[@]}"; do
  src="$HERE/$tb.sv"
  if [ ! -f "$src" ]; then
    echo "MISSING $tb"
    fail=$((fail + 1)); FAILED+=("$tb"); continue
  fi
  obj="$BUILD/$tb"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  # -DSIM：打开 RTL 内的仿真断言（CSR 单口 / pending 溢出 / <redacted>），
  # 让单元回归同时充当契约检查（断言失败 = $error = 非 0 退出）。
  if ! verilator --binary --timing -j 0 -Wno-fatal -Wno-UNUSEDPARAM -DSIM \
        --top-module "$tb" -Mdir "$obj" \
        "${COMMON[@]}" "${CORE_SRC[@]}" "$src" >"$BUILD/$tb.build.log" 2>&1; then
    echo "BUILD-FAIL $tb (see $BUILD/$tb.build.log)"
    fail=$((fail + 1)); FAILED+=("$tb"); continue
  fi
  out=$("$obj/V$tb" 2>&1)
  echo "$out" >"$BUILD/$tb.run.log"
  line=$(printf '%s\n' "$out" | grep -E '^PASS [0-9]+, FAIL [0-9]+' | tail -1)
  n=$(printf '%s' "$line" | sed -E 's/^PASS ([0-9]+), FAIL ([0-9]+)/\1/')
  m=$(printf '%s' "$line" | sed -E 's/^PASS ([0-9]+), FAIL ([0-9]+)/\2/')
  n=${n:-0}; m=${m:-1}
  total_checks=$((total_checks + n))
  if [ "$m" -eq 0 ] && [ "$n" -gt 0 ]; then
    pass=$((pass + 1))
    echo "TB $tb: PASS $n, FAIL $m"
  else
    fail=$((fail + 1)); FAILED+=("$tb")
    echo "TB $tb: PASS $n, FAIL $m"
  fi
done

echo "core/retire unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  printf 'failed: %s\n' "${FAILED[*]}"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
