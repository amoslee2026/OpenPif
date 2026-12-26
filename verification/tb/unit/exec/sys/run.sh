#!/usr/bin/env bash
# verification/tb/unit/exec/sys/run.sh — CSR/SYS 执行单元（openpif_ex_sys）单元回归
#
# 用法: bash verification/tb/unit/exec/sys/run.sh [tb_name ...]
#   缺省跑本目录下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/。
#   退出码 0 仅当所有 TB 打印 "TB <name>: PASS n, FAIL 0"。
#
# 依赖：verilator（>= 5.0，需 --binary 与 --timing）。
# 默认 build/log 目录在设 WBS_LOG_ID 时加 -<id> 后缀（并行 agent 互不覆盖）；
# BUILD_DIR 可显式覆盖。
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
JOBS=$(nproc 2>/dev/null || echo 2)

COMMON=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
  "$RTL/csr/pkg/openpif_csr_pkg.sv"
  "$RTL/decode/openpif_decode_pkg.sv"
)
EXEC_PKG="$RTL/exec/pkg/openpif_exec_pkg.sv"
MEM=(
  "$RTL/mem/openpif_sram_model.sv"
  "$RTL/mem/openpif_sram_prf_int.sv"
  "$RTL/mem/openpif_sram_prf_fp.sv"
)

if [ "$#" -gt 0 ]; then
  TBS=("$@")
else
  TBS=()
  for f in "$HERE"/tb_*.sv; do
    TBS+=("$(basename "$f" .sv)")
  done
fi

tb_sources() {
  case "$1" in
    tb_ex_sys)
      echo "${COMMON[*]} $EXEC_PKG $RTL/exec/openpif_ex_sys.sv" ;;
    tb_exec_top_sys)
      echo "${COMMON[*]} $EXEC_PKG ${MEM[*]} $RTL/exec/openpif_pfx_add.sv \
            $RTL/exec/openpif_alu.sv \
            $RTL/exec/openpif_branch.sv $RTL/exec/openpif_agu.sv \
            $RTL/exec/openpif_ex_sys.sv $RTL/exec/openpif_prf.sv \
            $RTL/exec/openpif_prf_shadow.sv \
            $RTL/exec/openpif_exec_top.sv $RTL/exec/openpif_pfx_add.sv" ;;
    *) echo "" ;;
  esac
}

mkdir -p "$BUILD"

pass=0
fail=0
total_checks=0
declare -a FAILED

for tb in "${TBS[@]}"; do
  src="$HERE/$tb.sv"
  if [ ! -f "$src" ]; then
    echo "MISSING $tb"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  srcs=$(tb_sources "$tb")
  if [ -z "$srcs" ]; then
    echo "SKIP $tb (unknown TB)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  obj="$BUILD/$tb"
  log="$BUILD/$tb.log"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  if ! verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-UNUSEDPARAM \
        -Wno-DECLFILENAME -Wno-TIMESCALEMOD -Wno-PINMISSING --language 1800-2017 \
        --top-module "$tb" -Mdir "$obj" -o "$tb" \
        $srcs "$src" > "$log" 2>&1; then
    echo "BUILD-FAIL $tb (see $log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  if ! timeout 300 "$obj/$tb" >> "$log" 2>&1; then
    echo "RUN-FAIL $tb (see $log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  np=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\1/p' "$log" | tail -1)
  nf=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\2/p' "$log" | tail -1)
  if [ -z "$np" ] || [ -z "$nf" ]; then
    echo "NO-RESULT $tb (see $log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  total_checks=$((total_checks + np + nf))
  if [ "$nf" -ne 0 ]; then
    echo "TB $tb: PASS $np, FAIL $nf"
    fail=$((fail + 1))
    FAILED+=("$tb")
  else
    echo "TB $tb: PASS $np, FAIL $nf"
    pass=$((pass + 1))
  fi
done

echo "exec/sys unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  printf 'FAILED: %s\n' "${FAILED[*]}"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
