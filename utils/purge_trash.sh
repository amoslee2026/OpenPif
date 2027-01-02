#!/usr/bin/env bash
# purge_trash.sh — 清空仓库的 temp/deleted（**需要人工执行**）
#
# 为什么不由 agent 跑：仓规禁止 `rm`（删除必须 mv 到 temp/deleted 保证可恢复）；
# 而 temp/deleted 本身已经是"回收站"，清空它就是不可恢复动作 ⇒ 必须由人确认。
# 本脚本只列出/删除**已确认无用**的历史子目录，默认 dry-run。
#
# 用法：
#   bash utils/purge_trash.sh            # 只打印将删除什么
#   bash utils/purge_trash.sh --apply    # 真正删除（不可恢复）
#
# 判定依据：这些目录是历史 cow-clone / 冻结树副本，内容都在 git 里
#   （对应 commit 可从 temp/deleted/worktree-tips-*.txt 与各分支找回）。
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
TRASH="$ROOT/temp/deleted"
APPLY=0
[ "${1:-}" = "--apply" ] && APPLY=1

# 历史大件（≥2.3 TB 的 cow-clone/冻结树；内容在 git）
TARGETS=(
  AmoFwdMainChk-cow-195320
  wt-CsrBaseChk-20261127
  LsuCredit-cowclone
  MmuStraddle_bad1
  wt-20261201
  actdiag_20261126
  ftqsnap_tb
  # 2026-12-02 剔除 20261124-logs：它是 logs/keep.list 中 61 条 IN-ARCHIVE 条目的
  # **唯一副本**（8.3 G），删掉即证据链断裂。
  sv39sem-wt
  wt-NcBlockTriage
  wt-ibufexc-20261126
  wt-logs-BTB2
)

total=0
rc_all=0
LOG=""
if [ "$APPLY" = 1 ]; then
  mkdir -p "$ROOT/logs"
  LOG="$ROOT/logs/purge-$(date +%Y%m%d-%H%M%S).log"
  : > "$LOG"
fi

for d in "${TARGETS[@]}"; do
  p="$TRASH/$d"
  [ -e "$p" ] || continue
  sz=$(du -sh "$p" 2>/dev/null | cut -f1)
  printf '%-32s %s\n' "$d" "$sz"
  if [ "$APPLY" = 1 ]; then
    printf '== %s (%s)\n' "$d" "$sz" >> "$LOG"
    find "$p" -mindepth 1 -delete 2>> "$LOG"
    frc=$?
    rmdir "$p" 2>> "$LOG"
    drc=$?
    if [ "$frc" -ne 0 ] || [ "$drc" -ne 0 ] || [ -e "$p" ]; then
      printf '  !! incomplete %s (find rc=%s rmdir rc=%s, 详见 %s)\n' "$d" "$frc" "$drc" "$LOG" | tee -a "$LOG"
      rc_all=1
    else
      echo "  purged $d"
    fi
  fi
done

if [ "$APPLY" = 1 ]; then
  echo "已删除。剩余：$(du -sh "$TRASH" 2>/dev/null | cut -f1)；日志 $LOG"
  exit "$rc_all"
else
  echo "（dry-run）确认后执行：bash utils/purge_trash.sh --apply"
fi
