#!/usr/bin/env bash
# merge_queue.sh — 单槽顺序合并队列（跳过已合入分支；失败继续但记录）
set -u
R=$(git -C "$(dirname "${BASH_SOURCE[0]:-$0}")/.." rev-parse --show-toplevel)
cd "$R" || exit 2
BRANCHES=(
  "wt/rvvon t/rvvon rvvon"
  "wt/w1bpu t/w1bpu w1bpu"
  "wt/w1rob t/w1rob w1rob"
  "wt/w1fpu t/w1fpu w1fpu"
  "wt/w1ren t/w1ren w1ren"
  "wt/w1fma t/w1fma w1fma"
  "wt/m-fpga-req t/fpga-req fpga-req"
  "wt/m-f2 t/f2 f2"
  "wt/m-ncwb t/ncwb ncwb"
)
FAILED=()
for spec in "${BRANCHES[@]}"; do
  set -- $spec
  WT=$1; BR=$2; TAG=$3
  if git merge-base --is-ancestor "$BR" main 2>/dev/null || git diff --quiet main "$BR"; then
    echo "[queue] SKIP $BR（已合入或内容相同）"
    continue
  fi
  [ -d "$WT" ] || git worktree add -q "$WT" "$BR" 2>/dev/null || { echo "[queue] NO-WT $BR"; FAILED+=("$BR"); continue; }
  echo "[queue] === $BR === $(date +%H:%M:%S)"
  bash "$R/utils/merge3.sh" "$WT" "$BR" "$TAG" > "/tmp/merge_$TAG.log" 2>&1
  rc=$?
  tail -4 "/tmp/merge_$TAG.log"
  if [ $rc -eq 0 ]; then
    echo "[queue] OK $BR"
  else
    echo "[queue] FAIL $BR rc=$rc"
    FAILED+=("$BR")
  fi
done
echo "[queue] DONE; failed=${FAILED[*]:-none}"
git log --oneline -6
