#!/usr/bin/env bash
# verification/tb/unit/pmu_evt/run.sh — PMU 事件汇聚单元回归（Verilator --binary，确定性）
#
# 用法: bash verification/tb/unit/pmu_evt/run.sh [tb_name ...]
#   缺省跑 verification/tb/unit/pmu_evt 下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/，
#   退出码 0 仅当所有 TB 打印 "PASS n, FAIL 0"。
#
# 依赖：verilator（>= 5.0，需 --binary 与 --timing）。
# 默认 build/log 目录在设 WBS_LOG_ID 时加 -<id> 后缀（并行 agent 互不覆盖）；BUILD_DIR 可显式覆盖。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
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
  "$RTL/core/openpif_pmu_evt_pkg.sv"
  "$RTL/core/openpif_pmu_evt.sv"
)
CSR_PKG="$RTL/csr/pkg/openpif_csr_pkg.sv"
DBG_CSR="$RTL/csr/openpif_dbg_csr.sv"
CSR="$RTL/csr/openpif_csr.sv"

tb_sources() {
  case "$1" in
    tb_openpif_pmu_evt)
      echo "${COMMON[*]}" ;;
    tb_pmu_gating|tb_pmu_overflow|tb_pmu_sview)
      echo "${COMMON[*]} ${CSR_PKG} ${DBG_CSR} ${CSR}" ;;
    *)  echo "" ;;
  esac
}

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
  extra=$(tb_sources "$tb")
  if [ ! -f "$src" ] || [ -z "$extra" ]; then
    echo "MISSING $tb"
    fail=$((fail + 1)); FAILED+=("$tb"); continue
  fi
  obj="$BUILD/$tb"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  if ! verilator --binary --timing -j 0 -Wno-fatal -Wno-UNUSEDPARAM \
        --top-module "$tb" -Mdir "$obj" \
        $extra "$src" >"$BUILD/$tb.build.log" 2>&1; then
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

echo "pmu_evt unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  printf 'failed: %s\n' "${FAILED[*]}"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
