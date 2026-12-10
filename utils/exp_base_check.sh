#!/usr/bin/env bash
# exp_base_check.sh — 检查实验分支的 RTL 基点是否等于 main 当前 RTL（证据新鲜度前置检查）
#
# 背景（2026-11-30）：`exp/fe-2ghz` 基于 `408645c79`（main 之前，缺 MMU/Svnapot 一批修复），
# 其「参考 TB 全量例 smoke_bus FAIL」是陈旧基点的伪失败；main 上同例 PASS 17,174。
# ⇒ 任何分支的 i10/regress/官方用例数字在 RTL 基点 != main 时都不作数（canonical = main）。
#
# 用法：bash utils/exp_base_check.sh [branch ...]    # 缺省：全部 exp/* 与 timing/*
# 退出码：0 = 全部分支 RTL 基点与 main 相同；1 = 有分支 RTL-DIFF；2 = 用法/仓库错误
set -uo pipefail
SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SRC")/.." && pwd)
cd "$ROOT" || exit 2
git rev-parse --git-dir >/dev/null 2>&1 || { echo "not a git repo" >&2; exit 2; }

branches=("$@")
if [ ${#branches[@]} -eq 0 ]; then
  mapfile -t branches < <(git for-each-ref --format='%(refname:short)' refs/heads | grep -E '^(exp|timing|fix)/' || true)
fi
[ ${#branches[@]} -eq 0 ] && { echo "no candidate branches"; exit 0; }

rc=0
printf '%-26s %-12s %-10s %s\n' BRANCH MERGE-BASE DATE RTL-VS-MAIN
for b in "${branches[@]}"; do
  git rev-parse --verify -q "$b" >/dev/null || { printf '%-26s %s\n' "$b" 'MISSING'; rc=1; continue; }
  base=$(git merge-base "$b" main)
  date=$(git log -1 --format='%ad' --date=short "$base")
  if git diff --quiet "$base" main -- rtl/; then
    st=RTL-SAME
  else
    st="RTL-DIFF($(git diff --shortstat "$base" main -- rtl/ | tr -d '\n'))"
    rc=1
  fi
  printf '%-26s %-12s %-10s %s\n' "$b" "$(git log -1 --format='%h' "$base")" "$date" "$st"
done

if [ "$rc" -ne 0 ]; then
  echo
  echo "⇒ 标记 RTL-DIFF 的分支：其测量/门禁数字不作数；先 rebase/cherry-pick 到 main 后重测。"
fi
exit "$rc"
