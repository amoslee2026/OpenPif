#!/usr/bin/env bash
# sanity_merge.sh — 合并前 5 分钟内的 sanity（2026-12-04 用户决策）
#   ① fast lint（Verilator 全树 --lint-only，≈15 s，0 error 即过）
#   ② 典型 legacy 用例（9 例并行：boot/异常/发射/AMO/FP/乘除/中断/cache/RVV）
#   ③ 自研 directed 用例（verification/testcases/directed/run_all.sh 的门内清单：
#      PLIC M/S、WFI 唤醒、Debug Mode、HPM+counteren、CSR 整表读、Sv39 A/D、
#      th.*cache.* 三级维护、F/D 浮点整族）
#   ④ 预算观察：墙钟 > SANITY_BUDGET_S（默认 300）只 WARN 留痕（rc 仍 0）；
#      硬判据只有 lint error、非 known-red legacy 用例失败、directed 用例失败。
# 用法: bash utils/sanity_merge.sh [--budget 300] [--no-lint] [--no-directed] [--cases "m1_boot ..."]
# 退出码: 0 全绿（超预算只 WARN）；1 用例红（非 known-red）；2 用法；3 lint error；
#        4 directed 用例红。
# 注：参考 TB 全量例**不在本门内**（2026-12-08 ，台账 I-OFFICIAL19-GATE-OFF）；
#     utils/run_vendor_tb.sh 保留可手动跑（参考基线，非门）。
set -uo pipefail
ROOT=$(git rev-parse --show-toplevel 2>/dev/null || (cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd))
BUDGET=${SANITY_BUDGET_S:-300}
# 单树互斥（2026-12-08）：并发跑 sanity 会共用 directed/official 构建目录（crt0.o/<case>.o、
# logs/vendor_tb/build），出现轮换假红（同用例串行即过）。按 repo root 加 flock：
#   默认阻塞等待；SANITY_NO_LOCK=1 可跳过（调试用）。
if [ "${SANITY_NO_LOCK:-0}" != "1" ]; then
  mkdir -p "$ROOT/temp/locks" 2>/dev/null || true
  exec 8>"$ROOT/temp/locks/sanity_merge.lock"
  if ! flock -w "${SANITY_LOCK_WAIT:-1800}" 8; then
    echo "[sanity] ERROR: 另一 sanity_merge 正在本树运行（lock 超时）" >&2
    exit 2
  fi
fi
DO_LINT=1
DO_DIRECTED=1
# 固定代表性清单（10 例，改动必须同步本注释与 docs/version-control-guidelines.md §8.4c）：
#   boot=m1_boot · 异常=m2_exc/m2_exc_prio · 发射/重命名=m2_issue · LSU/AMO=m2_amo
#   FP=m2_fp_d · 乘除=m2_muldiv · 中断重定向=m3_intr_redirect · cache/L2=m3_l2_cov
#   RVV=m5_rvv（默认 misa.V=1，向量路径改动最密集）
CASES=${SANITY_CASES:-"m1_boot m2_exc m2_issue m2_amo m2_fp_d m2_muldiv m3_intr_redirect m3_l2_cov m5_rvv"}
while [ $# -gt 0 ]; do
  case "$1" in
    --budget) BUDGET=$2; shift 2 ;;
    --no-lint) DO_LINT=0; shift ;;
    --no-directed) DO_DIRECTED=0; shift ;;
    --cases) CASES=$2; shift 2 ;;
    *) echo "usage: $0 [--budget N] [--no-lint] [--no-directed] [--cases \"a b\"]" >&2; exit 2 ;;
  esac
done
START=$(date +%s)
cd "$ROOT" || exit 2

if [ "$DO_LINT" = 1 ]; then
  L=$(bash utils/rtl_lint.sh 2>&1 | tail -1)
  echo "[sanity] lint: $L"
  echo "$L" | grep -qE 'errors=0' || { echo "[sanity] FAIL: lint 非 0 error"; exit 3; }
fi

ARGS=()
for c in $CASES; do ARGS+=(--case "$c"); done
if bash utils/regress_legacy.sh "${ARGS[@]}" --jobs "${SANITY_JOBS:-8}" --no-iss 2>&1 | tail -8; then :; fi
RC=${PIPESTATUS[0]}
# regress_legacy 的 rc 通过重新判定 summary 更可靠：读最新 report 的 FAIL 计数
REP=$(ls -t logs/regress/legacy_*/regress.md 2>/dev/null | head -1)
if [ -z "$REP" ]; then echo "[sanity] FAIL: 无 regress 报告"; exit 1; fi
FAILN=$(grep -oE '结果：PASS [0-9]+ / FAIL [0-9]+' "$REP" | grep -oE 'FAIL [0-9]+' | grep -oE '[0-9]+' | head -1)
# 已知红（允许但必须留痕）：默认空。任何加入项必须有台账行与修复 owner；修好即刻移除。
KNOWN_RED=${SANITY_KNOWN_RED:-}  # 当前无已知红（m5_rvv 已修，2026-12-04 清空）
if [ "${FAILN:-1}" != "0" ]; then
  REDS=$(awk -F'|' 'NF>4 {st=$4; gsub(/[ \t]/,"",st); if (st ~ /FAIL|ERROR/) {gsub(/[ \t]/,"",$2); print $2}}' "$REP" | sort -u | tr '\n' ' ')
  UNEXPECTED=""
  [ -z "$REDS" ] && { echo "[sanity] FAIL: 报告有 FAIL=${FAILN} 但未能解析出用例名（$REP）"; exit 1; }
  for r in $REDS; do
    case " $KNOWN_RED " in *" $r "*) ;; *) UNEXPECTED="$UNEXPECTED $r" ;; esac
  done
  if [ -n "$UNEXPECTED" ]; then
    echo "[sanity] FAIL: 非已知红用例:$UNEXPECTED（报告 $REP）"; exit 1
  fi
  echo "[sanity] WARN: 仅已知红 $REDS 失败（$KNOWN_RED；台账 R-ACT-RVVON），继续"
fi

if [ "$DO_DIRECTED" = 1 ]; then
  DLOG="$(dirname "$REP")/directed.log"
  if bash verification/testcases/directed/run_all.sh --jobs "${SANITY_DIRECTED_JOBS:-4}" > "$DLOG" 2>&1; then
    echo "[sanity] directed: $(sed -n 's/^\[directed\] \(PASS=.*\)$/\1/p' "$DLOG" | tail -1)"
  else
    echo "[sanity] FAIL: directed 用例红（$DLOG）"
    sed -n 's/^FAIL \(.*\)$/  red: \1/p' "$DLOG" | head -8
    exit 4
  fi
fi

ELAPSED=$(( $(date +%s) - START ))
echo "[sanity] cases=[$CASES] elapsed=${ELAPSED}s budget=${BUDGET}s report=$REP"
if [ "$ELAPSED" -gt "$BUDGET" ]; then
  echo "[sanity] OVERRAN: ${ELAPSED}s > ${BUDGET}s（WARN，不拦合；>2x 才需人工看）"
fi
echo "[sanity] PASS"
