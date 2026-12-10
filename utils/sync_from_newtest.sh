#!/usr/bin/env bash
# sync_from_newtest.sh — 以「导入基线」为 merge base 把 newtest 的最新主分支合进来
#
# 为什么不用 `git merge --allow-unrelated-histories`：两仓无共同祖先，merge base
# 为空 ⇒ 双方内容不同的每个文件都变成 add/add 冲突（实测 89 个），而其中绝大多数
# 是「只有一边改过」的伪冲突。本脚本显式以 `IMPORT_BASE`（迁入时的 newtest 提交）
# 作为 base 做三方比较：
#   ours == base            → 直接取 theirs（我们没改）
#   theirs == base          → 保留 ours（上游没改）
#   ours == theirs          → 无差异
#   否则                     → git merge-file 产出冲突标记，文件登记到冲突清单
#
# 用法:
#   bash utils/sync_from_newtest.sh --ref newtest/main [--base c2a587ef] [--apply]
#     --apply      真正写盘（默认 dry-run，只打印分类统计与冲突清单）
# 产物: logs/sync/<ts>/{summary.txt,conflicts.txt,merged.txt,taken_theirs.txt}
# 退出码: 0 = 无冲突且已完成（或 dry-run 无冲突）; 1 = 有冲突待人工/分派; 2 = 用法/环境错误
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

REF=${REF:-newtest/main}
BASE=${BASE:-c2a587ef}
APPLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --ref) REF=$2; shift 2 ;;
    --base) BASE=$2; shift 2 ;;
    --apply) APPLY=1; shift ;;
    *) echo "usage: $0 [--ref REF] [--base COMMIT] [--apply]" >&2; exit 2 ;;
  esac
done

git rev-parse --verify "$REF" >/dev/null 2>&1 || { echo "bad ref: $REF" >&2; exit 2; }
git rev-parse --verify "$BASE" >/dev/null 2>&1 || { echo "bad base: $BASE" >&2; exit 2; }

TS=$(date +%Y%m%d-%H%M%S)
OUT=logs/sync/$TS
mkdir -p "$OUT"
: >"$OUT/conflicts.txt"; : >"$OUT/taken_theirs.txt"; : >"$OUT/merged.txt"
n_same=0; n_theirs=0; n_ours=0; n_merge=0; n_conf=0

# 只同步设计载荷目录（其余如 logs/temp 本来就不该跨仓搬）
PATHS=${SYNC_PATHS:-rtl spec verification testbenchs utils models tests synth config plan docs}
# 本仓台账/规则：只保留 ours，绝不参与三方合并（否则上游会覆盖 ledger/SC 状态）
OURS_ONLY=${OURS_ONLY:-'plan/ docs/ AGENTS.md .gitignore reports/'}

files=$(git diff --name-only "$BASE" "$REF" -- $PATHS; git ls-files -- $PATHS)
for f in $(printf '%s\n' "$files" | sort -u); do
  skip=0
  for pre in $OURS_ONLY; do
    case "$f" in "$pre"*) skip=1 ;; esac
  done
  [ "$skip" = 1 ] && { n_ours=$((n_ours+1)); continue; }
  ours=$(git cat-file -e "HEAD:$f" 2>/dev/null && echo y || echo n)
  theirs=$(git cat-file -e "$REF:$f" 2>/dev/null && echo y || echo n)
  base=$(git cat-file -e "$BASE:$f" 2>/dev/null && echo y || echo n)

  if [ "$theirs" = n ]; then
    # 上游没有（或已删除）：保留 ours，不改
    n_ours=$((n_ours+1)); continue
  fi
  if [ "$ours" = n ]; then
    # 我们这边没有：直接取上游
    n_theirs=$((n_theirs+1)); echo "$f" >>"$OUT/taken_theirs.txt"
    [ "$APPLY" = 1 ] && { mkdir -p "$(dirname "$f")"; git show "$REF:$f" >"$f"; }
    continue
  fi

  tmp_o=$(mktemp); tmp_b=$(mktemp); tmp_t=$(mktemp)
  git show "HEAD:$f" >"$tmp_o"
  if [ "$base" = y ]; then git show "$BASE:$f" >"$tmp_b"; else : >"$tmp_b"; fi
  git show "$REF:$f" >"$tmp_t"

  if cmp -s "$tmp_o" "$tmp_t"; then
    n_same=$((n_same+1))
  elif [ "$base" = y ] && cmp -s "$tmp_o" "$tmp_b"; then
    n_theirs=$((n_theirs+1)); echo "$f" >>"$OUT/taken_theirs.txt"
    [ "$APPLY" = 1 ] && git show "$REF:$f" >"$f"
  elif [ "$base" = y ] && cmp -s "$tmp_t" "$tmp_b"; then
    n_ours=$((n_ours+1))
  else
    n_merge=$((n_merge+1))
    if git merge-file -p "$tmp_o" "$tmp_b" "$tmp_t" >"$tmp_o.m"; then
      echo "$f" >>"$OUT/merged.txt"
      [ "$APPLY" = 1 ] && cp "$tmp_o.m" "$f"
    else
      n_conf=$((n_conf+1)); echo "$f" >>"$OUT/conflicts.txt"
      [ "$APPLY" = 1 ] && cp "$tmp_o.m" "$f"   # 保留冲突标记，供人工/分派处理
    fi
    rm -f "$tmp_o.m"
  fi
  rm -f "$tmp_o" "$tmp_b" "$tmp_t"
done

{
  echo "ref=$REF base=$BASE apply=$APPLY"
  echo "same=$n_same taken_theirs=$n_theirs keep_ours=$n_ours merged_clean=$n_merge conflicts=$n_conf ours_only=[$OURS_ONLY]"
  echo "conflict list: $OUT/conflicts.txt"
} | tee "$OUT/summary.txt"

[ "$n_conf" -eq 0 ] && exit 0 || exit 1
