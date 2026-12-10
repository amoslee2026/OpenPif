#!/usr/bin/env bash
# rtl_lint.sh — 全树 Verilator lint（本地快速门；VCS 编译为 signoff 门）
# 用法: bash utils/rtl_lint.sh [--out DIR]
# 退出码 0 = 0 error；报告写入 report 文件（默认路径见下）
#
# 默认路径由 utils/wbs_log.py 解析：主 session 写 logs/lint/latest/{lint.log,report.md}；
# 并行 agent 用 WBS_LOG_SCOPE/WBS_LOG_ID 自动落到 logs/lint/<scope>/lint-<id>.log，
# 同一子目录下每 agent 一个独立文件。--out DIR / RTL_LINT_OUT 仍是显式覆盖。
set -u
cd "$(dirname "$0")/.."
OVERRIDE=${RTL_LINT_OUT:-}
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OVERRIDE=$2; shift 2 ;;
    --path) shift 2 ;;   # legacy no-op: older script accepted and ignored it (spec/ip/* refer to it)
    --full) shift ;;     # legacy no-op
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
if [ -n "$OVERRIDE" ]; then
  LOG="$OVERRIDE/lint.log"
  REP="$OVERRIDE/report.md"
else
  LOG=$(python3 utils/wbs_log.py file lint lint --ext .log) || exit 2
  REP=$(python3 utils/wbs_log.py file lint report --ext .md) || exit 2
fi
mkdir -p "$(dirname "$LOG")" "$(dirname "$REP")"
# 显式三段文件序：common 包 → 各 block 的 pkg/ 包 → 其余源码（段内排序）。
# 这样包一定先于使用者被分析，不依赖目录/文件名的字母顺序运气。
shopt -s globstar nullglob
ordered=(rtl/**/*_pkg.sv rtl/*/pkg/*.sv rtl/**/*.sv rtl/**/*.v)
mapfile -t ordered < <(printf '%s\n' "${ordered[@]}" | awk 'NF && !seen[$0]++')
# 保留 ordered 原序（包优先），不要再次 sort
FILES=$(printf '%s\n' "${ordered[@]}")
[ -z "$FILES" ] && { echo "no rtl files"; exit 2; }
command -v verilator >/dev/null || { echo "verilator missing"; exit 2; }
TOP=openpif_core_top
[ -f rtl/core/openpif_core_top.sv ] || TOP=openpif_params_pkg
# shellcheck disable=SC2086
# -Wno-PINCONNECTEMPTY：本仓模板刻意用 `.port()` 悬空表达"该阵列不引出此输出"（模板内的
# lint_off/on 只覆盖部分实例，生成物里仍有 20 处）⇒ 统一豁免这一类，避免逐点加 pragma。
verilator --lint-only -Wall -Wno-UNUSEDPARAM -Wno-PINCONNECTEMPTY --language 1800-2017 \
  --top-module "$TOP" $FILES >"$LOG" 2>&1
rc=$?
# `%Error: Exiting due to N warning(s)` 是 -Werror 的退出摘要，不是诊断
errs=$(grep -E '^%Error' "$LOG" | grep -vc '^%Error: Exiting due to' || true)
warns=$(grep -c '%Warning' "$LOG" || true)
# DC VER-721：input 端口带默认值（Verilator 容忍、stock DC analyze 直接报错）。
# 2026-12-05 两次漏到 main（ACE 骨架 13+11 处）⇒ 纳入默认 lint 门。
portdef=$(find rtl \( -name '*.sv' -o -name '*.svh' \) -print0 2>/dev/null \
  | xargs -0 -r awk '
      /^[[:space:]]*(function|task)([[:space:]]|$)/ { infn=1 }
      /^[[:space:]]*end(function|task)([[:space:]]|$)/ { infn=0 }
      { line=$0; sub(/\/\/.*/,"",line);
        if (!infn && line ~ /^[[:space:]]*input[[:space:]].*=/) printf "%s:%d:%s\n", FILENAME, FNR, $0 }' || true)
portdef_n=$(printf '%s\n' "$portdef" | sed '/^$/d' | wc -l)
errs=$((errs + portdef_n))
{
  echo "# rtl_lint report"
  echo "files=$(echo "$FILES" | wc -l) errors=$errs warnings=$warns rc=$rc"
  echo "port-default (VER-721) hits=$portdef_n"
  echo
  [ -n "$portdef" ] && { echo "## input port default value (DC VER-721)"; printf '%s\n' "$portdef"; echo; }
  grep -E '^%(Error|Warning)' "$LOG" || true
} >"$REP"
echo "files=$(echo "$FILES" | wc -l) errors=$errs warnings=$warns rc=$rc"
# rc 反映**真实 error**（-Werror 的 trailer 不算）；warnings 只做基线对比
if [ "$errs" -eq 0 ]; then exit 0; else exit 1; fi
