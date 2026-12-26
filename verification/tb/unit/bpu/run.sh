#!/usr/bin/env bash
# verification/tb/unit/bpu/run.sh — BPU 单元回归（Verilator --binary，确定性）
#
# 用法: bash verification/tb/unit/bpu/run.sh [tb_name ...]
#   缺省跑 verification/tb/unit/bpu 下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/，
#   退出码 0 仅当所有 TB 打印 PASS 且 error 计数为 0。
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
RTL_MEM="$ROOT/rtl/mem"

SIM_SRC=(
  "$ROOT/rtl/common/openpif_params_pkg.sv"
  "$ROOT/rtl/bpu/openpif_bpu_pkg.sv"
  "$RTL_MEM/openpif_sram_model.sv"
  "$RTL_MEM/openpif_sram_bpu_tage.sv"
  "$RTL_MEM/openpif_sram_bpu_t0.sv"
  "$RTL_MEM/openpif_sram_bpu_btb.sv"
  "$RTL_MEM/openpif_sram_bpu_ubtb.sv"
  "$RTL_MEM/openpif_sram_bpu_ittage.sv"
  "$RTL_MEM/openpif_sram_bpu_aux_fastjump.sv"
  "$RTL_MEM/openpif_sram_bpu_aux_ras_stack.sv"
  "$RTL_MEM/openpif_sram_bpu_aux_ras_log.sv"
  "$RTL_MEM/openpif_sram_bpu_aux_btb_lru.sv"
  "$RTL_MEM/openpif_sram_bpu_aux_hist_chk.sv"
)
BPU_SRC=(
  "$ROOT/rtl/bpu/openpif_tage.sv"
  "$ROOT/rtl/bpu/openpif_btb.sv"
  "$ROOT/rtl/bpu/openpif_ubtb.sv"
  "$ROOT/rtl/bpu/openpif_ittage.sv"
  "$ROOT/rtl/bpu/openpif_ras.sv"
  "$ROOT/rtl/bpu/openpif_fastjump.sv"
  "$ROOT/rtl/bpu/openpif_hist.sv"
  "$ROOT/rtl/bpu/openpif_bpu_top.sv"
  "$ROOT/rtl/core/openpif_suq.sv"   # BPU 训练排序/过滤级（bpu.md §6，M-07）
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
  obj="$BUILD/$tb"
  rm -rf "$obj"
  if ! verilator --binary --timing -j 0 -Wno-fatal -Wno-UNUSEDPARAM \
        -I"$ROOT" \
        --top-module "$tb" -Mdir "$obj" \
        "${SIM_SRC[@]}" "${BPU_SRC[@]}" "$src" >"$BUILD/$tb.build.log" 2>&1; then
    echo "BUILD-FAIL $tb (see $BUILD/$tb.build.log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  out=$("$obj/V$tb" 2>&1)
  echo "$out" >"$BUILD/$tb.run.log"
  line=$(printf '%s\n' "$out" | grep -E '^TB ' | tail -1)
  if printf '%s\n' "$out" | grep -q "^PASS $tb$"; then
    pass=$((pass + 1))
    n=$(printf '%s' "$line" | sed -E 's/.*checks=([0-9]+).*/\1/')
    n=${n:-0}
    total_checks=$((total_checks + n))
    echo "PASS $tb ($line)"
  else
    fail=$((fail + 1))
    FAILED+=("$tb")
    echo "FAIL $tb ($line)"
  fi
done

echo "bpu unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  printf 'failed: %s\n' "${FAILED[*]}"
  exit 1
fi
exit 0
