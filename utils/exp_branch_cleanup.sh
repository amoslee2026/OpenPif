#!/usr/bin/env bash
# exp_branch_cleanup.sh —— 实验分支生命周期收尾（2026-11-30）
#
# 规则：每个性能/时序实验分支在**结论落地后**必须收尾——先打归档标签，再删分支与 worktree。
# 反例（本项目 2026-11-30 清理）：一次清理出 359 个分支 / 471 个 worktree，其中 ≈300 个是
# 「跑完只留结果、没清分支」的历史实验；此后所有实验一律走本脚本收尾。
#
# 用法：
#   bash utils/exp_branch_cleanup.sh --list                 # 列出候选（非 keep 且已合并 mainline）
#   bash utils/exp_branch_cleanup.sh --branch <b> [--worktree <path>] [--force-unmerged]
#   bash utils/exp_branch_cleanup.sh --sweep                # 批量：所有已合并 mainline 的非 keep 分支
#
# 保障：删除前强制打标签 archive/<YYYYMMDD>/<branch>；未合并的分支**默认拒绝**删除（需 --force-unmerged）。
set -uo pipefail
SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(git -C "$(dirname "$SRC")/.." rev-parse --show-toplevel 2>/dev/null) || { echo "not a git repo" >&2; exit 2; }
cd "$ROOT" || exit 2
STAMP=$(date +%Y%m%d)
BASE=${BASE_BRANCH:-main}
KEEP=" main exp/fe-2ghz timing/bpuio timing/blocktiming "
is_keep(){ [[ "$KEEP" == *" $1 "* ]]; }
RECENT_MIN=${WT_RECENT_MIN:-120}
# 事故根因 1：allowlist 用精确名字 → 改为**前缀**匹配（与 utils/wt_gc.sh 共用同一变量）
KEEP_PREFIX=${WT_GC_KEEP_PREFIX:-"ncwb lsu lq csrgaps cjpegfix bpufix dcwait fpuchk i169 cjbase mctest f3cone ibufw issfix opivi hier cmpoff cmp2026 actbase asm9base l1dfix socspec2 ret e1ev"}
keep_prefix_hit(){
  local p
  for p in $KEEP_PREFIX; do case "$1" in "$p"*) return 0 ;; esac; done
  return 1
}

# ---- 删除前护栏（2026-12-07 I-WT-SWEEP-INC）：recent / busy 两判 ----
# 事故背景：临时 sweep 只判「名字在不在 allowlist」+ `pgrep -f <path>`，把 48 棵正被 agent 使用的
# 已合 detached 树删了。这里把两条判据前移：近 RECENT_MIN 分钟有文件改动、或进程占用（cmdline
# 含该路径 *或* cwd 落在树内），一律 SKIP。
wt_recent(){ # 0 = 近 RECENT_MIN 分钟有改动
  [ -d "$1" ] || return 1
  find "$1" -path "$1/.git" -prune -o -newermt "-${RECENT_MIN} minutes" -print -quit 2>/dev/null | grep -q .
}
wt_busy(){ # 0 = 有进程在用该树（pgrep -f 或 /proc/<pid>/cwd）
  pgrep -f -- "$1" >/dev/null 2>&1 && return 0
  local snap rc
  snap=$(mktemp "${TMPDIR:-/tmp}/wt_busy.XXXXXX") || return 1
  ls -l /proc/[0-9]*/cwd 2>/dev/null | sed -n 's/^.* -> //p' > "$snap"
  awk -v w="$1" '$0==w || index($0, w"/")==1 {f=1; exit} END{exit !f}' "$snap"
  rc=$?
  rm -f "$snap"
  return $rc
}
wt_logs_preserve(){ # $1 = worktree path → 0 成功（含无 logs/），1 失败
  local w=$1 d srcn diffn
  [ -d "$w/logs" ] || return 0
  d="temp/deleted/wt-logs-$(basename "$w")"
  srcn=$(find "$w/logs" -type f | wc -l)
  mkdir -p "$d" || return 1
  rsync -a "$w/logs/" "$d/" 2>/dev/null || { echo "SKIP: $w logs/ rsync 失败（-> $d）" >&2; return 1; }
  diffn=$(rsync -a -n -i "$w/logs/" "$d/" 2>/dev/null | wc -l)
  [ "$diffn" -eq 0 ] || { echo "SKIP: $w logs/ 整树校验未通过（diff=$diffn, $srcn files -> $d）" >&2; return 1; }
  echo "saved logs: $w -> $d ($srcn files)"
  return 0
}

# ---- 删除前护栏（2026-11-30）：worktree 有未提交改动一律 SKIP ----
# 事故背景：`git worktree remove --force` 会连同未提交 WIP 一起删；agent 正在改的分支一旦先被合并，
# 它的 WIP 就会丢。这里把「脏 tree」变成硬跳过，并打印 stash / 未跟踪文件清单便于人工处置。
wt_dirty_report(){ # $1 = worktree path
  local w=$1
  [ -d "$w" ] || return 0
  echo "  dirty files:"; git -C "$w" status --porcelain 2>/dev/null | head -20 | sed 's/^/    /'
  local st; st=$(git -C "$w" stash list 2>/dev/null | head -5)
  [ -n "$st" ] && { echo "  stashes:"; printf '%s\n' "$st" | sed 's/^/    /'; }
  local ut; ut=$(git -C "$w" ls-files --others --exclude-standard 2>/dev/null | head -10)
  [ -n "$ut" ] && { echo "  untracked:"; printf '%s\n' "$ut" | sed 's/^/    /'; }
  return 1
}
wt_clean(){ # 0 = 干净可删；1 = 脏或不可读（忽略生成物：synth/ 与 intRename/ 之类的 DC 产物）
  local w=$1
  [ -d "$w" ] || return 0
  local s; s=$(git -C "$w" status --porcelain 2>/dev/null) || return 1
  # 只把「非生成的」改动算脏：synth/ 下的 filelist/*.f 由 DC 自动刷新，不代表 WIP
  s=$(printf '%s\n' "$s" | grep -Ev 'synth/' | grep -Ev 'intRename/' || true)
  [ -z "$s" ] && return 0
  return 1
}
wt_remove_guarded(){ # $1 = worktree path, $2 = label → 0 成功删除，1 跳过
  local w=$1 label=$2
  if ! wt_clean "$w"; then
    echo "SKIP dirty: $w ($label) —— 有未提交改动，保留（需人工提交或 stash -u 后重跑）"
    wt_dirty_report "$w" || true
    return 1
  fi
  if keep_prefix_hit "$(basename "$w")"; then
    echo "SKIP allowlist: $w ($label) —— 树名命中前缀 allowlist（$KEEP_PREFIX）"
    return 1
  fi
  if wt_recent "$w"; then
    echo "SKIP recent(<${RECENT_MIN}m): $w ($label) —— 近期仍有文件改动，视为在用"
    return 1
  fi
  if wt_busy "$w"; then
    echo "SKIP busy: $w ($label) —— 有进程占用（pgrep -f / /proc/<pid>/cwd）"
    return 1
  fi
  wt_logs_preserve "$w" || return 1
  git worktree remove --force "$w"
}


MODE=${1:---list}
case "$MODE" in
  --list)
    echo "== 候选（非 keep 且已合并 $BASE）=="
    for b in $(git for-each-ref --format='%(refname:short)' refs/heads); do
      is_keep "$b" && continue
      git merge-base --is-ancestor "$b" "$BASE" 2>/dev/null && echo "  $b"
    done ;;
  --branch)
    b=${2:?--branch needs name}; wt=${4:-}
    is_keep "$b" && { echo "REFUSE: $b 属于 keep 列表" >&2; exit 1; }
    if ! git merge-base --is-ancestor "$b" "$BASE" 2>/dev/null && [ "${3:-}" != "--force-unmerged" ]; then
      echo "REFUSE: $b 未合入 $BASE（确认要删请加 --force-unmerged）" >&2; exit 1
    fi
    git tag -f "archive/$STAMP/$(printf '%s' "$b" | tr '/' '_')" "$b" >/dev/null && echo "tagged archive/$STAMP/$b"
    [ -n "$wt" ] && wt_remove_guarded "$wt" "branch $b" && echo "removed worktree $wt"
    git branch -D "$b" >/dev/null && echo "deleted branch $b" ;;
  --check)
    # 机检：未合入 mainline 且没有对应 worktree 的分支（= 应已收尾却没清的实验）
    wt_branches=$(git worktree list --porcelain | awk '/^branch /{sub("refs/heads/","",$2); print $2}')
    stale=0
    for b in $(git for-each-ref --format='%(refname:short)' refs/heads); do
      is_keep "$b" && continue
      git merge-base --is-ancestor "$b" "$BASE" 2>/dev/null && continue
      printf '%s\n' "$wt_branches" | grep -qx "$b" && continue
      echo "  STALE $b $(git rev-parse --short "$b")"; stale=$((stale+1))
    done
    echo "stale_branches=$stale（0 = 本轮实验已收尾）"
    [ "$stale" -eq 0 ] || exit 1 ;;
  --sweep-merged)
    # 已合入 BASE（默认 main）的 worktree 自动收尾：打标签 → 删 worktree → 删分支。
    # 2026-11-30 「已合入的 wt 应该自动删除」。
    BASE2=${BASE_BRANCH:-main}
    [ "$BASE2" = "mainline" ] && BASE2=main
    n_wt=0; n_br=0; kept=0
    for w in $(git worktree list --porcelain | awk '/^worktree /{print $2}'); do
      [ "$w" = "$ROOT" ] && continue
      hb=$(git -C "$w" rev-parse --abbrev-ref HEAD 2>/dev/null)
      if [ "$hb" = "HEAD" ]; then
        h=$(git -C "$w" rev-parse HEAD)
        if git merge-base --is-ancestor "$h" "$BASE2" 2>/dev/null; then
          git tag -f "archive/$STAMP/wt-$(basename "$w")-$h" "$h" >/dev/null 2>&1
          if wt_remove_guarded "$w" "detached-merged"; then echo "removed wt(detached-merged): $w"; n_wt=$((n_wt+1)); else kept=$((kept+1)); fi
        else kept=$((kept+1)); fi
        continue
      fi
      is_keep "$hb" && { kept=$((kept+1)); continue; }
      if git merge-base --is-ancestor "$hb" "$BASE2" 2>/dev/null; then
        git tag -f "archive/$STAMP/$(printf '%s' "$hb" | tr '/' '_')" "$hb" >/dev/null 2>&1
        # 证据保全（logs/ 整树）已并入 wt_remove_guarded，避免两处各拷一份
        wt_remove_guarded "$w" "merged $hb" && { echo "removed wt(merged): $w [$hb]"; n_wt=$((n_wt+1)); } || kept=$((kept+1))
        git branch -D "$hb" >/dev/null 2>&1 && { echo "deleted br(merged): $hb"; n_br=$((n_br+1)); }
      else
        kept=$((kept+1))
      fi
    done
    git worktree prune >/dev/null 2>&1
    echo "removed_wt=$n_wt deleted_br=$n_br kept=$kept"
    echo "worktrees=$(git worktree list | wc -l) branches=$(git branch | wc -l)" ;;
  --sweep)
    n=0
    for b in $(git for-each-ref --format='%(refname:short)' refs/heads); do
      is_keep "$b" && continue
      git merge-base --is-ancestor "$b" "$BASE" 2>/dev/null || continue
      git tag -f "archive/$STAMP/$(printf '%s' "$b" | tr '/' '_')" "$b" >/dev/null
      git branch -D "$b" >/dev/null 2>&1 && n=$((n+1))
    done
    echo "swept=$n branches_now=$(git branch | wc -l)" ;;
  *) echo "usage: $0 [--list|--branch <b> [--force-unmerged] [--worktree <path>]|--sweep]" >&2; exit 2;;
esac
