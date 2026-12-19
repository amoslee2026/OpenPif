#!/usr/bin/env bash
# verification/tb/unit/exec/run.sh — exec（ALU 侧执行块）单元回归（Verilator --binary --timing，确定性）
#
# 用法: bash verification/tb/unit/exec/run.sh [tb_name ...]
#   缺省跑 verification/tb/unit/exec 下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/。
#   退出码 0 仅当所有 TB 打印 "TB <name>: PASS n, FAIL 0"。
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
JOBS=$(nproc 2>/dev/null || echo 2)

COMMON=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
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

# IQ + exec + PRF + 影子阵列（issue↔exec 联调类 TB 共用）
LINK_SRCS="${COMMON[*]} $EXEC_PKG $RTL/issue/pkg/openpif_issue_pkg.sv \
            $RTL/csr/pkg/openpif_csr_pkg.sv \
            $RTL/decode/openpif_decode_pkg.sv \
            $RTL/mem/openpif_sram_model.sv $RTL/mem/openpif_sram_prf_int.sv \
            $RTL/mem/openpif_sram_prf_fp.sv $RTL/mem/openpif_sram_iq_alu.sv \
            $RTL/mem/openpif_sram_iq_muldiv.sv $RTL/mem/openpif_sram_iq_br.sv \
            $RTL/mem/openpif_sram_iq_fp.sv $RTL/mem/openpif_sram_iq_mem.sv \
            $RTL/exec/openpif_pfx_add.sv \
            $RTL/exec/openpif_alu.sv $RTL/exec/openpif_branch.sv \
            $RTL/exec/openpif_agu.sv $RTL/exec/openpif_ex_sys.sv \
            $RTL/exec/openpif_prf.sv $RTL/exec/openpif_prf_shadow.sv \
            $RTL/exec/openpif_exec_top.sv \
            $RTL/issue/openpif_issue_mem.sv $RTL/issue/openpif_iq.sv \
            $RTL/issue/openpif_replay_ctl.sv \
            $RTL/issue/openpif_issue_top.sv"

tb_sources() {
  case "$1" in
    tb_alu)      echo "${COMMON[*]} $EXEC_PKG $RTL/exec/openpif_pfx_add.sv \
                       $RTL/exec/openpif_alu.sv" ;;
    # 自研 th.crcu8（custom-3 0x7B）：ALU_CRCU8 语义 vs 独立查表参考
    tb_crcu8)    echo "${COMMON[*]} $EXEC_PKG $RTL/exec/openpif_pfx_add.sv \
                       $RTL/exec/openpif_alu.sv" ;;
    tb_branch)   echo "${COMMON[*]} $EXEC_PKG $RTL/exec/openpif_branch.sv" ;;
    # I-206：Sv39 canonical 目标判定 + EXC_INST_PAGE_FAULT 注入
    tb_branch_canon) echo "${COMMON[*]} $EXEC_PKG $RTL/exec/openpif_branch.sv" ;;
    tb_agu)      echo "${COMMON[*]} $EXEC_PKG $RTL/exec/openpif_agu.sv" ;;
    tb_prf)      echo "${COMMON[*]} $EXEC_PKG ${MEM[*]} $RTL/exec/openpif_prf.sv" ;;
    tb_exec_top) echo "${COMMON[*]} $EXEC_PKG $RTL/csr/pkg/openpif_csr_pkg.sv $RTL/decode/openpif_decode_pkg.sv ${MEM[*]} $RTL/exec/openpif_pfx_add.sv \
                       $RTL/exec/openpif_alu.sv \
                       $RTL/exec/openpif_branch.sv $RTL/exec/openpif_agu.sv \
                       $RTL/exec/openpif_ex_sys.sv \
                       $RTL/exec/openpif_prf.sv $RTL/exec/openpif_prf_shadow.sv \
                       $RTL/exec/openpif_exec_top.sv" ;;
    # 生产者 → jalr/ret 的"源不陈旧"定向回归（I-55）
    tb_prod_cons_link) echo "$LINK_SRCS" ;;
    # load-use 同拍前递 / 同拍唤醒定向回归（I-7 + EARLY_WAKE，on/off 双份后端）
    tb_load_use_bypass) echo "$LINK_SRCS" ;;
    *)           echo "" ;;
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
        -Wno-DECLFILENAME -Wno-TIMESCALEMOD --language 1800-2017 \
        ${QY_RTL_DEFINES:-} \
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

echo "exec unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  printf 'failed: %s\n' "${FAILED[*]}"
  echo "RESULT: FAILURES"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
