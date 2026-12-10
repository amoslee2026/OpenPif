#!/usr/bin/env bash
# verification/tb/unit/exec/mdu/run.sh — MUL/DIV 执行单元回归（Verilator --binary --timing，确定性）
#
# 用法: bash verification/tb/unit/exec/mdu/run.sh [tb_name ...]
#   缺省跑 verification/tb/unit/exec/mdu 下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/。
#   退出码 0 仅当所有 TB 打印 "TB <name>: PASS n, FAIL 0"。
#
# 依赖：verilator（>= 5.0，需 --binary 与 --timing）。
# 覆盖：tb_mul（乘法器 5 条指令）、tb_div（除法 8 条指令 + busy/flush）、
#       tb_mdu_top（13 条指令混合发射 + 单一 w4 写回 + flush 回绕）、
#       tb_mac（XTheadMac 6 条 + XTheadCondMov 2 条，I-129/I-132）、
#       tb_mac_acc（累加数相关性 1 周期，I-584 / G-ISA-XA-2）。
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
JOBS=$(nproc 2>/dev/null || echo 2)

COMMON=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
)
EXEC_PKG="$RTL/exec/pkg/openpif_exec_pkg.sv"   # rob_younger/rob_older（wrap-safe 年龄比较）
MDU_PKG="$RTL/exec/mdu/openpif_mdu_pkg.sv"
GEN_DIV="$RTL/gen/Pif_div_seq/w64/Pif_div_seq_64_64_33_0_1_1_0.sv"
MDU_ALL=(
  "$RTL/exec/mdu/openpif_clmul.sv"
  "$RTL/exec/mdu/openpif_mul.sv"
  "$RTL/exec/mdu/openpif_div.sv"
  "$RTL/exec/mdu/openpif_mdu_top.sv"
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
    tb_clmul)   echo "${COMMON[*]} $RTL/exec/mdu/openpif_clmul.sv" ;;
    tb_mul)     echo "${COMMON[*]} $EXEC_PKG $MDU_PKG $RTL/exec/mdu/openpif_clmul.sv $RTL/exec/mdu/openpif_mul.sv" ;;
    tb_div)     echo "${COMMON[*]} $EXEC_PKG $MDU_PKG $GEN_DIV $RTL/exec/mdu/openpif_div.sv" ;;
    tb_mdu_top) echo "${COMMON[*]} $EXEC_PKG $MDU_PKG $GEN_DIV ${MDU_ALL[*]}" ;;
    tb_mac)     echo "${COMMON[*]} $EXEC_PKG $MDU_PKG $GEN_DIV ${MDU_ALL[*]}" ;;
    tb_mac_acc) echo "${COMMON[*]} $EXEC_PKG $MDU_PKG $RTL/exec/mdu/openpif_clmul.sv $RTL/exec/mdu/openpif_mul.sv" ;;
    *)          echo "" ;;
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
        -Wno-DECLFILENAME -Wno-TIMESCALEMOD -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
        -Wno-UNUSEDSIGNAL --language 1800-2017 \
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

echo "mdu unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  printf 'failed: %s\n' "${FAILED[*]}"
  echo "RESULT: FAILURES"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
