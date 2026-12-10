#!/usr/bin/env bash
# post_gap_verify.sh — 功能缺口修复后的整合自检（主 session 收口用）
#
# 为什么存在：各 slice 只证明自己那一片；RTL 位宽/端口被多处改动后，清单、时序预算、
# SRAM 视图、文档位宽表与整树 lint 必须在新状态下一起重跑，否则会出现「link 用旧宽度
# 通过、后仿/等价性翻车」。本脚本把收口必跑项固化成一次调用。
#
# 用法: bash utils/post_gap_verify.sh [--skip-unit] [--skip-core]
# 退出码 0 = 全部通过；1 = 有步骤失败（逐条打印 STEP <name> rc=<n>）。
# 产物：logs/post_gap/<WBS_LOG_SCOPE|latest>/<step>.log。
# lint 判据：基线本身 rc=1（`-Werror` 汇总告警行），故只断言「无真实 %Error 且
# warnings <= LINT_BASE_WARN(默认 17)」，不把基线噪声当回归。
set -uo pipefail
cd "$(dirname "$0")/.."

SCOPE=${WBS_LOG_SCOPE:-latest}
OUT=${OUT:-logs/post_gap/$SCOPE}
mkdir -p "$OUT"
SKIP_UNIT=0; SKIP_CORE=0
for a in "$@"; do
  case "$a" in
    --skip-unit) SKIP_UNIT=1 ;;
    --skip-core) SKIP_CORE=1 ;;
    *) echo "usage: $0 [--skip-unit] [--skip-core]" >&2; exit 2 ;;
  esac
done

rc_all=0
step() { # name, cmd...
  local name=$1; shift
  local log=$OUT/$name.log
  if "$@" >"$log" 2>&1; then
    echo "STEP $name rc=0  ($log)"
  else
    local rc=$?
    echo "STEP $name rc=$rc  ($log)"; rc_all=1
  fi
}

# 1 文档位宽 ↔ RTL 结构交叉校验（uop_t/ROB/IQ/PRF/fetch）。
# 期望输出：errors=0；warnings 为 claim 行号位移（`xxxx: claim moved ... (content matched)`），
# 属正常漂移，不是新告警——不要按 warning 去改文档。
step spec_width python3 utils/spec_width_check.py
# 2 层次清单重生成（端口/参数/实例，供时序预算与 filelist 生成器消费）
step manifest bash utils/rtl_manifest.sh
# 3 时序预算（每级预算 vs 结构深度）。I-60 补齐 12 个模块条目后为硬门禁；
# 下次迁入基线若又缺条目，可 TBUDGET_REQUIRED=0 临时降为软步观察，不改脚本正文。
if [ "${TBUDGET_REQUIRED:-1}" = "1" ]; then
  step timing_budget python3 utils/timing_budget_check.py
else
  python3 utils/timing_budget_check.py >"$OUT/timing_budget.log" 2>&1
  echo "STEP timing_budget rc=$? (soft, TBUDGET_REQUIRED=0; log $OUT/timing_budget.log)"
fi
# 4 SRAM 双视图与 filelist 漂移检查（仿真 model / 综合 bb）
step sram_views python3 utils/gen_sram.py --check

if [ "$SKIP_UNIT" = 0 ]; then
  for s in bpu fpu l2 exec csr; do
    [ -x "verification/tb/unit/$s/run.sh" ] && step "unit_$s" bash "verification/tb/unit/$s/run.sh"
  done
fi

if [ "$SKIP_CORE" = 0 ] && [ -x utils/run_core_rtl.sh ]; then
  # selftest ELF 由脚本即时生成（不依赖 RISC-V 工具链），避免引用被 gitignore 的 build/ 产物
  step selftest_elf python3 verification/tb/core/selftest/gen_selftest.py --out "$OUT/selftest.elf"
  FILES="$(find rtl -name '*_pkg.sv' | sort) $(find rtl -name '*.sv' ! -name '*_pkg.sv' | sort)"
  step core_smoke bash utils/run_core_rtl.sh --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
    --rtl-extra "$FILES" --elf "$OUT/selftest.elf" \
    --log-dir "$OUT/core"
fi

# 5 整树 lint（按 scope 落盘，不覆盖主 latest）。基线本身 rc=1（-Werror 汇总告警行），
# 故此处是软步：只记录 rc，判绿由下方 lint_gate 决定，避免 OVERALL 恒 1。
WBS_LOG_SCOPE=${WBS_LOG_SCOPE:-post_gap} WBS_LOG_ID=${WBS_LOG_ID:-post_gap} \
  bash utils/rtl_lint.sh >"$OUT/rtl_lint.log" 2>&1
echo "STEP rtl_lint rc=$? (soft; 判据见 lint_gate; log $OUT/rtl_lint.log)"
REPORT=logs/lint/${WBS_LOG_SCOPE:-post_gap}/report-${WBS_LOG_ID:-post_gap}.md
LINT_LOG=logs/lint/${WBS_LOG_SCOPE:-post_gap}/lint-${WBS_LOG_ID:-post_gap}.log
[ -f "$REPORT" ] || { REPORT=logs/lint/latest/report.md; LINT_LOG=logs/lint/latest/lint.log; }
LINT_BASE_WARN=${LINT_BASE_WARN:-17}
warn=$(grep -oE 'warnings=[0-9]+' "$REPORT" 2>/dev/null | tail -1 | cut -d= -f2)
real_err=$(grep -nE '^%Error' "$LINT_LOG" 2>/dev/null | grep -vE 'Exiting due to' | wc -l)
echo "LINT warnings=${warn:-?} real_errors=$real_err baseline_warnings=$LINT_BASE_WARN"
if [ "${real_err:-1}" != "0" ] || [ "${warn:-999}" -gt "$LINT_BASE_WARN" ]; then
  echo "STEP lint_gate rc=1 (real_errors=$real_err warnings=${warn:-?})"; rc_all=1
else
  echo "STEP lint_gate rc=0"
fi

echo "OVERALL rc=$rc_all  (logs: $OUT)"
exit "$rc_all"
