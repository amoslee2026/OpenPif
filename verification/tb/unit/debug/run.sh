#!/usr/bin/env bash
# verification/tb/unit/debug/run.sh — JTAG/DTM/DM 单元回归（Verilator --binary，确定性）
#
# 用法:
#   bash verification/tb/unit/debug/run.sh                 # 全部 TB（debug / dmi_apb / dmi_cdc_10k）
#   bash verification/tb/unit/debug/run.sh tb_openpif_debug  # 指定 TB
#   bash verification/tb/unit/debug/run.sh --negative      # 负向自检：把 DTMCS.version 期望改成 2，
#                                             # 必须 FAIL（证明判据不是恒真）
#
# 退出码 0 = 所有 TB 打印 "PASS n, FAIL 0"（负向模式反之）。
# BUILD_DIR 可显式覆盖构建目录；设 WBS_LOG_ID 时自动加 -<id> 后缀（并行 agent 互不覆盖）。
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
DBG="$RTL/debug"

NEG=0
TBS=()
for a in "$@"; do
  case "$a" in
    --negative) NEG=1 ;;
    *) TBS+=("$a") ;;
  esac
done
[ "${#TBS[@]}" -eq 0 ] && TBS=(tb_openpif_debug tb_openpif_dmi_apb tb_openpif_dmi_cdc_10k)

COMMON=(
  "$DBG/openpif_dm_pkg.sv"
  "$DBG/openpif_dtm.sv"
  "$DBG/openpif_dtm_dmi_cdc.sv"
  "$DBG/openpif_dm.sv"
  "$DBG/openpif_dmi_apb.sv"
  "$DBG/openpif_dbg_top.sv"
  "$HERE/openpif_dbg_hart_model.sv"
)

mkdir -p "$BUILD"
pass=0; fail=0; total_checks=0
FAILED=()

for tb in "${TBS[@]}"; do
  src="$HERE/$tb.sv"
  if [ ! -f "$src" ]; then
    echo "MISSING $tb"; fail=$((fail + 1)); FAILED+=("$tb"); continue
  fi
  obj="$BUILD/$tb"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  if ! verilator --binary --timing -j 0 -Wno-fatal -Wno-UNUSEDPARAM \
        --top-module "$tb" -Mdir "$obj" \
        "${COMMON[@]}" "$src" >"$BUILD/$tb.build.log" 2>&1; then
    echo "BUILD-FAIL $tb (see $BUILD/$tb.build.log)"
    fail=$((fail + 1)); FAILED+=("$tb"); continue
  fi
  if [ "$NEG" -eq 1 ]; then
    out=$("$obj/V$tb" +negative 2>&1)
  else
    out=$("$obj/V$tb" 2>&1)
  fi
  echo "$out" >"$BUILD/$tb.run.log"
  line=$(printf '%s\n' "$out" | grep -E '^PASS [0-9]+, FAIL [0-9]+' | tail -1)
  n=$(printf '%s' "$line" | sed -E 's/^PASS ([0-9]+), FAIL ([0-9]+)/\1/')
  m=$(printf '%s' "$line" | sed -E 's/^PASS ([0-9]+), FAIL ([0-9]+)/\2/')
  n=${n:-0}; m=${m:-1}
  total_checks=$((total_checks + n))
  if [ "$NEG" -eq 1 ]; then
    # 负向：必须至少 1 条 FAIL，否则说明判据是恒真（无效）
    if [ "$m" -ge 1 ]; then
      pass=$((pass + 1))
      echo "TB $tb (negative): PASS $n, FAIL $m  -> negative self-check OK"
    else
      fail=$((fail + 1)); FAILED+=("$tb")
      echo "TB $tb (negative): PASS $n, FAIL $m  -> negative self-check FAILED（判据恒真）"
    fi
  else
    if [ "$m" -eq 0 ] && [ "$n" -gt 0 ]; then
      pass=$((pass + 1))
      echo "TB $tb: PASS $n, FAIL $m"
    else
      fail=$((fail + 1)); FAILED+=("$tb")
      echo "TB $tb: PASS $n, FAIL $m"
    fi
  fi
done

echo "debug unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  printf 'failed: %s\n' "${FAILED[*]}"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
