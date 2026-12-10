#!/usr/bin/env bash
# install_git_hooks.sh -- 安装 utils/git-hooks/* 到本 checkout 的 git hooks 目录（幂等，旧文件先备份）
# 用法：bash utils/install_git_hooks.sh [--uninstall]
# 安装目标：$(git rev-parse --git-common-dir)/hooks；若 core.hooksPath 指向别处，另装 pre-commit 到该目录（见末尾 NOTE）
set -uo pipefail

SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(git -C "$(dirname "$SRC")/.." rev-parse --show-toplevel 2>/dev/null) || { echo "not a git repo" >&2; exit 2; }
cd "$ROOT" || exit 2
TS=$(date +%Y%m%d%H%M%S)
BACKUP_DIR="$ROOT/temp/deleted"
mkdir -p "$BACKUP_DIR"

COMMON=$(git rev-parse --git-common-dir 2>/dev/null) || { echo "not a git repo" >&2; exit 2; }
case "$COMMON" in
  /*) ;;
  *) COMMON="$ROOT/$COMMON" ;;
esac
HOOKS_DIR="$COMMON/hooks"
mkdir -p "$HOOKS_DIR"

shopt -s nullglob
hook_srcs=("$ROOT"/utils/git-hooks/*)
[ "${#hook_srcs[@]}" -gt 0 ] || { echo "no hooks under utils/git-hooks" >&2; exit 3; }

install_one() {
  # $1 = 目标目录，$2 = hook 名；相同则跳过，不同则备份后覆盖
  local dir=$1 h=$2 src tgt
  src="$ROOT/utils/git-hooks/$h"
  [ -f "$src" ] || { echo "missing $src" >&2; return 3; }
  tgt="$dir/$h"
  if [ -e "$tgt" ] && cmp -s "$src" "$tgt"; then
    echo "skipped $h (identical) -> $tgt"
    return 0
  fi
  if [ -e "$tgt" ] || [ -L "$tgt" ]; then
    mv -- "$tgt" "$BACKUP_DIR/hook-$h.bak.$TS" && echo "backed up $h -> $BACKUP_DIR/hook-$h.bak.$TS"
  fi
  cp -f -- "$src" "$tgt" && chmod +x "$tgt" && echo "installed $h -> $tgt"
}

if [ "${1:-}" = "--uninstall" ]; then
  for src in "${hook_srcs[@]}"; do
    h=$(basename "$src")
    if [ -e "$HOOKS_DIR/$h" ] || [ -L "$HOOKS_DIR/$h" ]; then
      mv -- "$HOOKS_DIR/$h" "$BACKUP_DIR/hook-$h.$TS" && echo "uninstalled $h"
    fi
  done
  exit 0
fi

for h in "${hook_srcs[@]##*/}"; do
  install_one "$HOOKS_DIR" "$h" || exit $?
done

# core.hooksPath 会完全遮蔽 $COMMON/hooks；该目录里只补 warn-only 的 pre-commit，
# 不启用 post-merge（其 --sweep-merged 会删除已合入的 worktree，需人工确认后单独安装）。
HP=$(git config --get core.hooksPath 2>/dev/null || true)
if [ -n "$HP" ] && [ "$HP" != "/dev/null" ]; then
  case "$HP" in
    /*) ;;
    *) HP="$ROOT/$HP" ;;
  esac
  if [ "$HP" != "$HOOKS_DIR" ]; then
    if mkdir -p "$HP" 2>/dev/null && [ -f "$ROOT/utils/git-hooks/pre-commit" ]; then
      echo "NOTE: core.hooksPath=$HP 生效；仅安装 pre-commit，post-merge 不在该目录启用"
      install_one "$HP" pre-commit
    else
      echo "WARNING: core.hooksPath=$HP 不可用，hooks 实际未生效（git config --unset core.hooksPath 可回到 $HOOKS_DIR）" >&2
    fi
  fi
fi

echo "hooks_dir=$HOOKS_DIR"
