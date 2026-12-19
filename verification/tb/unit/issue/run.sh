#!/usr/bin/env bash
# verification/tb/unit/issue/run.sh — issue/IQ 单元回归（Verilator --binary，确定性）
#
# 用法: bash verification/tb/unit/issue/run.sh [tb_name ...]
#   缺省跑 verification/tb/unit/issue 下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/，
#   退出码 0 仅当所有 TB 打印 "PASS n, FAIL 0"。
# 变异检查: MUT=no-store-order bash verification/tb/unit/issue/run.sh tb_iq_store_order
#   关闭 MEM IQ 的 STORE_ORDER 重编译，期望该 TB FAIL（打印 MUT-KILLED）。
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
# 变异检查：MUT=no-store-order 用 -DTB_IQ_MUT_NO_GATE 把 MEM IQ 的 STORE_ORDER 关掉，
# 期望 TB 失败（证明用例对门控有鉴别力，而不是恒 PASS）。
MUT="${MUT:-}"
MUT_FLAGS=()
if [ "$MUT" = "no-store-order" ]; then
  MUT_FLAGS=(-DTB_IQ_MUT_NO_GATE)
  BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX-mut-no-store-order}"
fi
# 变异检查（I-74）：MUT=no-nc-arb 把 nc 同拍仲裁输出恒置 1（= 旧设计），
# 期望 tb_iq_nc_order 失败（同拍两条 nc 会丢一条）。
if [ "$MUT" = "no-nc-arb" ]; then
  MUT_FLAGS=(-DTB_IQ_MUT_NO_NC_ARB)
  BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX-mut-no-nc-arb}"
fi
# 变异检查（BE-01）：MUT=no-replay-pri 把重插优先级从 IQ 选择比较序里摘掉
#   （openpif_iq_part 的 `pri_en` 门 = 0），期望 tb_iq_replay_pri 失败。
if [ "$MUT" = "no-replay-pri" ]; then
  MUT_FLAGS=(-DTB_IQ_MUT_NO_REPLAY_PRI)
  BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX-mut-no-replay-pri}"
fi
# 负向注入（L2-A5）：摘掉 cancel 候选的"本拍无完成/无 flush"守门，
#   期望 tb_replay_ctl 的 S8/S15 FAIL（证明 A5 断言有鉴别力）。
MUT_TARGET=""
if [ "$MUT" = "cxl-guard-off" ]; then
  MUT_FLAGS=(-DQY_RPL_MUT_NO_CXL_GUARD)
  BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX-mut-cxl-guard-off}"
  MUT_TARGET=tb_replay_ctl
fi
# 负向注入（L2-fire）：摘掉 issue_top 的 cxl_fire 压火，期望 tb_issue_cxl_fire
#   FAIL（cancel 拍会给被撤回的项建跟踪项 ⇒ 之后对它的 dst 发假 cancel）。
if [ "$MUT" = "cxl-fire-no-mask" ]; then
  MUT_FLAGS=(-DQY_RPL_MUT_NO_CXLFIRE)
  BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX-mut-cxl-fire-no-mask}"
  MUT_TARGET=tb_issue_cxl_fire
fi
# 回归对照（I-173）：MUT=legacy-iq 用 **git HEAD 的** openpif_iq.sv（修复前实现：
# 无 `wr_ok` 空槽保护、无派发期异常 uop 过滤）重编译，期望 tb_iq_dispatch_credit
# 失败（旧实现会覆盖槽 0 活项 / 让异常 uop 占 ALU 槽）。
LEGACY_IQ=""
LEGACY_ISSUE_TOP=""
if [ "$MUT" = "legacy-iq" ]; then
  BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX-mut-legacy-iq}"
  mkdir -p "$BUILD/legacy_src"
  git -C "$ROOT" show HEAD:rtl/issue/openpif_iq.sv > "$BUILD/legacy_src/openpif_iq.sv"
  # issue_top 与 iq 的端口是成对的（同拍唤醒 8 bit 掩码 <-> 单 bit），必须一起换回
  git -C "$ROOT" show HEAD:rtl/issue/openpif_issue_top.sv > "$BUILD/legacy_src/openpif_issue_top.sv"
  LEGACY_IQ="$BUILD/legacy_src/openpif_iq.sv"
  LEGACY_ISSUE_TOP="$BUILD/legacy_src/openpif_issue_top.sv"
fi
RTL="$ROOT/rtl"
MEM="$RTL/mem"

COMMON=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
  "$RTL/mmu/openpif_mmu_pkg.sv"
  "$RTL/mmu/openpif_mmu_pma.sv"
  "$RTL/issue/pkg/openpif_issue_pkg.sv"
)
MEM_SRC=(
  "$MEM/openpif_sram_model.sv"
  "$MEM/openpif_sram_iq_alu.sv"
  "$MEM/openpif_sram_iq_muldiv.sv"
  "$MEM/openpif_sram_iq_br.sv"
  "$MEM/openpif_sram_iq_fp.sv"
  "$MEM/openpif_sram_iq_mem.sv"
)
ISSUE_SRC=(
  "$RTL/issue/openpif_issue_mem.sv"
  "$RTL/issue/openpif_replay_ctl.sv"
  "$RTL/issue/openpif_iq.sv"
  "$RTL/issue/openpif_issue_top.sv"
)

tb_sources() {
  case "$1" in
    tb_openpif_issue_top)
      echo "${MEM_SRC[*]} ${ISSUE_SRC[*]}" ;;
    tb_iq_store_order)
      # 直接例化 openpif_iq_part（MEM 分区参数）→ 只要阵列适配层 + iq.sv
      echo "${MEM_SRC[*]} $ROOT/rtl/issue/openpif_issue_mem.sv $ROOT/rtl/issue/openpif_iq.sv" ;;
    tb_iq_nc_order)
      # MEM IQ + nc 同拍仲裁（I-74）；阵列适配层 + iq.sv + nc_arb
      echo "${MEM_SRC[*]} $ROOT/rtl/issue/openpif_issue_mem.sv $ROOT/rtl/issue/openpif_iq.sv $ROOT/rtl/issue/openpif_issue_nc_arb.sv" ;;
    tb_iq_dispatch_credit)
      # 派发信用 / 空槽覆盖（I-173）：整条发射顶层（issue_top + iq + 阵列）
      echo "${MEM_SRC[*]} ${ISSUE_SRC[*]}" ;;
    tb_iq_replay_pri)
      # BE-01 优先级插入 / cancel 撤回：直接例化 openpif_iq_part（ALU 分区参数）
      echo "${MEM_SRC[*]} $ROOT/rtl/issue/openpif_issue_mem.sv $ROOT/rtl/issue/openpif_iq.sv" ;;
    tb_replay_ctl)
      # BE-03 replay 源（deadline → cancel / 晚到完成 → pulse）：只依赖 packages
      echo "$ROOT/rtl/issue/openpif_replay_ctl.sv" ;;
    tb_issue_cxl_fire)
      # L2：replay 入表口径（真实发射 = grant∧ready∧¬cxl_fire）：整条发射顶层
      echo "${MEM_SRC[*]} ${ISSUE_SRC[*]}" ;;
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
  TB_FLAGS=()
  case "$tb" in
    tb_iq_dispatch_credit|tb_openpif_issue_top)
      # 这两个 TB **直接驱动** `disp_valid_i`（不模拟 rename 的信用账目），会故意
      # 造出"派发条数 > 空槽数"；关掉 RTL 的超发断言避免噪声。整核仿真（CoreMark /
      # 官方用例）不设该宏，断言照常生效。
      TB_FLAGS=(-DTB_IQ_ALLOW_OVERDISP) ;;
  esac
  if [ -n "$LEGACY_IQ" ]; then
    # MUT=legacy-iq：把 iq.sv / issue_top.sv 一起换成 HEAD 版本（端口成对）
    extra=$(printf '%s' "$extra" | sed "s#$ROOT/rtl/issue/openpif_iq.sv#$LEGACY_IQ#; \
                                    s#$ROOT/rtl/issue/openpif_issue_top.sv#$LEGACY_ISSUE_TOP#")
  fi
  # shellcheck disable=SC2086
  if ! verilator --binary --timing -j 0 -Wno-fatal -Wno-UNUSEDPARAM \
        "${MUT_FLAGS[@]}" "${TB_FLAGS[@]}" \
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
  total_checks=$((total_checks + n))
  if [ -n "$MUT_TARGET" ] && [ "$tb" = "$MUT_TARGET" ]; then
    # 定向变异：只有目标 TB 必须被杀，其它 TB 按常规判定。
    if [ "$m" -ne 0 ]; then
      pass=$((pass + 1))
      echo "MUT-KILLED $tb: PASS $n, FAIL $m (负向注入 -> 用例按预期失败)"
    else
      fail=$((fail + 1)); FAILED+=("$tb")
      echo "MUT-SURVIVED $tb: PASS $n, FAIL $m (注入未杀伤 -> 用例无鉴别力)"
    fi
  elif [ "$MUT" = "no-store-order" ] || [ "$MUT" = "legacy-iq" ]; then
    if [ "$m" -ne 0 ]; then
      pass=$((pass + 1))
      echo "MUT-KILLED $tb: PASS $n, FAIL $m (旧实现/门控关 -> 用例按预期失败)"
    else
      fail=$((fail + 1)); FAILED+=("$tb")
      echo "MUT-SURVIVED $tb: PASS $n, FAIL $m (gate off 仍 PASS -> 用例无鉴别力)"
    fi
  elif [ "$m" -eq 0 ] && [ "$n" -gt 0 ]; then
    pass=$((pass + 1))
    echo "TB $tb: PASS $n, FAIL $m"
  else
    fail=$((fail + 1)); FAILED+=("$tb")
    echo "TB $tb: PASS $n, FAIL $m"
  fi
done

echo "issue unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  printf 'failed: %s\n' "${FAILED[*]}"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
