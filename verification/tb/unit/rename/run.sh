#!/usr/bin/env bash
# verification/tb/unit/rename/run.sh — rename 单元回归（Verilator --binary，确定性）
#
# 用法: bash verification/tb/unit/rename/run.sh [tb_name ...]
#   缺省跑 verification/tb/unit/rename 下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/，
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
RTL="${RTL_OVERRIDE:-$ROOT/rtl}"
MEM="$RTL/mem"

COMMON=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
  "$RTL/rename/pkg/openpif_rename_pkg.sv"
  # I-173：dispatch 的分区归属改用 IQ 的 `fu_to_part`（单一真源），故需要 issue_pkg
  "$RTL/issue/pkg/openpif_issue_pkg.sv"
)
MEM_SRC=(
  "$MEM/openpif_sram_model.sv"
  "$MEM/openpif_sram_rat_int.sv"
  "$MEM/openpif_sram_rat_fp.sv"
  "$MEM/openpif_sram_rat_ckpt.sv"
  "$MEM/openpif_sram_fl_int.sv"
  "$MEM/openpif_sram_fl_fp.sv"
  "$MEM/openpif_sram_rob.sv"
)
RENAME_SRC=(
  "$RTL/rename/openpif_rename_mem.sv"
  "$RTL/rename/openpif_freelist.sv"
  "$RTL/rename/openpif_rat.sv"
  "$RTL/rename/openpif_rename.sv"
  "$RTL/rename/openpif_dispatch.sv"
  "$RTL/rename/openpif_rob.sv"
  "$RTL/rename/openpif_rename_top.sv"
)

tb_sources() {
  case "$1" in
    tb_openpif_freelist)
      echo "$MEM/openpif_sram_model.sv $MEM/openpif_sram_fl_int.sv $MEM/openpif_sram_fl_fp.sv \
            $RTL/rename/openpif_rename_mem.sv $RTL/rename/openpif_freelist.sv" ;;
    tb_openpif_rat)
      echo "$MEM/openpif_sram_model.sv $MEM/openpif_sram_rat_int.sv $MEM/openpif_sram_rat_fp.sv \
            $MEM/openpif_sram_rat_ckpt.sv $RTL/rename/openpif_rename_mem.sv $RTL/rename/openpif_rat.sv" ;;
    tb_openpif_rob)
      echo "$MEM/openpif_sram_model.sv $MEM/openpif_sram_rob.sv \
            $RTL/rename/openpif_rename_mem.sv $RTL/rename/openpif_rob.sv" ;;
    tb_openpif_rename_top)
      echo "${MEM_SRC[*]} ${RENAME_SRC[*]}" ;;
    tb_openpif_dispatch_sqidx)
      # I-185：只需 dispatch 自身（+ 它 import 的包），组合 DUT，无存储模型
      echo "$RTL/rename/openpif_dispatch.sv" ;;
    tb_openpif_rsv_consume)
      # I-575 ①分句反证：整块 rename_top（同 tb_openpif_rename_top 的源集合）
      echo "${MEM_SRC[*]} ${RENAME_SRC[*]}" ;;
    tb_r6_credit)
      # R6：信用下界的专用用例（需时钟 + 断言常开，故**不**定义 R6_TB_FREEFORM）
      echo "$RTL/rename/openpif_dispatch.sv" ;;
    tb_openpif_sq_fifo)
      # I-631（F1）：SQ 空闲索引程序序 FIFO（自包含，仅依赖 rename 侧模块）
      echo "$RTL/rename/openpif_sq_fifo.sv" ;;
    tb_openpif_lqidx)
      # I-LQ-RSV-400：TIMING 档 LQ 索引（队头窗口 + 可用性过滤）+ 集成不变式
      echo "$RTL/rename/openpif_dispatch.sv $RTL/lsu/openpif_lq_fifo.sv" ;;
    tb_dispatch_tag_block)
      # I-643：tag 复用门（dispatch 自身 + 包，组合 DUT）
      echo "$RTL/rename/openpif_dispatch.sv" ;;
    tb_ftq_kill)
      # I-151：FTQ 作废集合（单一真源 kill mask）与同拍归还的一致性；只需 FTQ 自身
      echo "$COMMON $RTL/core/openpif_ftq.sv" ;;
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
  TB_DEFS="-DR6_TB_FREEFORM"
  { [ "$tb" = "tb_r6_credit" ] || [ "$tb" = "tb_dispatch_tag_block" ]; } && TB_DEFS=""   # 这些用例要断言常开
  [ "$tb" = "tb_openpif_lqidx" ] && TB_DEFS="$TB_DEFS -DOPENPIF_CFG_TIMING"   # I-LQ-RSV-400
  # I-151：交付态帧（FTQ_FLOW_REG=1）+ SIM 断言常开（作废集合/归还互斥）
  [ "$tb" = "tb_ftq_kill" ] && TB_DEFS="-DFTQ_FLOW_REG=1 -DSIM"
  if ! verilator --binary --timing -j 0 -Wno-fatal -Wno-UNUSEDPARAM $TB_DEFS \
        --top-module "$tb" -Mdir "$obj" \
        "${COMMON[@]}" $extra "$src" >"$BUILD/$tb.build.log" 2>&1; then
    echo "BUILD-FAIL $tb (see $BUILD/$tb.build.log)"
    fail=$((fail + 1)); FAILED+=("$tb"); continue
  fi
  out=$("$obj/V$tb" 2>&1)
  echo "$out" >"$BUILD/$tb.run.log"
  line=$(printf '%s\n' "$out" | grep -E '^PASS [0-9]+, FAIL [0-9]+' | tail -1)
  n=$(printf '%s' "$line" | sed -E 's/^PASS ([0-9]+), FAIL ([0-9]+)/\1/')
  m=$(printf '%s' "$line" | sed -E 's/^PASS ([0-9]+), FAIL ([0-9]+)/\2/')
  n=${n:-0}; m=${m:-1}
  # I-185：SIM-only 的索引账目判据（dispatch 组合块已不再判，这里兜住任何残留）+ 时钟沿断言
  if printf '%s\n' "$out" | grep -q -e 'has no unreserved free' -e 'outside the free bitmap' -e 'credit/bitmap not same-source'; then
    echo "  $tb: RTL \$error 命中（LSQ 索引账目）"
    m=$((m + 1))
  fi
  # GhostRetire 修复的机制级不变式（全灭截断后本代必须终结，否则 tag_lo 钉死
  # 在死 tag 上 → 幽灵退休 / 僵尸账本）：RTL 的 `[ftq-ledger]` $error 即 FAIL。
  if printf '%s\n' "$out" | grep -q -e '\[ftq-ledger\].*tag_vld' -e '\[ftq-ledger\].*not terminated'; then
    echo "  $tb: RTL \$error 命中（FTQ 账本：全灭截断后本代未终结）"
    m=$((m + 1))
  fi
  total_checks=$((total_checks + n))
  if [ "$m" -eq 0 ] && [ "$n" -gt 0 ]; then
    pass=$((pass + 1))
    echo "TB $tb: PASS $n, FAIL $m"
  else
    fail=$((fail + 1)); FAILED+=("$tb")
    echo "TB $tb: PASS $n, FAIL $m"
  fi
done

echo "rename unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  printf 'failed: %s\n' "${FAILED[*]}"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
