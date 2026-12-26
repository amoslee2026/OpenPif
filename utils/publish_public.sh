#!/usr/bin/env bash
# publish_public.sh — 从本地 main 投影出公开树，重建单根快照并推送到 GitHub public 分支。
#
# 用法: bash utils/publish_public.sh [--dry-run]
#
# 设计（见 guides/publish-governance-plan.md §3.4）：
#   - 不 merge、不 rebase：每次用白名单 config/publish-allow.txt 在临时 index 里
#     重建投影树，commit-tree 生成新的 orphan 单根；
#   - 推送前做泄漏扫描与结构断言，任一失败即退出、不 push；
#   - force-with-lease 钉住期望的远端 tip，避免覆盖他人推送；
#   - 日志写 logs/publish/<UTC 时间戳>.log，仅保留最近 90 份。
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
. utils/paths.sh 2>/dev/null || true

REMOTE=${PUBLISH_REMOTE:-github}
BRANCH=${PUBLISH_BRANCH:-public}
ALLOW_FILE=${PUBLISH_ALLOW_FILE:-.publish/publish-allow.txt}
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

LOG_DIR=${PUBLISH_LOG_DIR:-$ROOT/logs/publish}
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$LOG") 2>&1

say() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { say "ERR: $*"; exit 1; }

[ -f "$ALLOW_FILE" ] || die "missing $ALLOW_FILE"
mapfile -t ALLOW < <(sed -e 's/#.*//' -e 's/[[:space:]]*$//' "$ALLOW_FILE" | sed '/^$/d')
[ "${#ALLOW[@]}" -gt 0 ] || die "empty allow list"

BASE=$(git rev-parse main) || die "no local main"
say "base main=$BASE allow=${#ALLOW[@]} entries remote=$REMOTE branch=$BRANCH"

W=$(mktemp -d "${TMPDIR:-/tmp}/openpif-publish.XXXXXX") || die "mktemp"
trap 'rm -rf "$W"' EXIT

# ---- 1. 投影树 ------------------------------------------------------------
export GIT_INDEX_FILE=$W/index
git read-tree --empty
git ls-tree -r "$BASE" -- "${ALLOW[@]}" > "$W/entries.txt" || die "ls-tree"
[ -s "$W/entries.txt" ] || die "projection empty (allow list matched nothing)"
git update-index --index-info < "$W/entries.txt" || die "update-index"

# ---- 1b. README 的性能/时序状态块（每次 publish 用实测工件重写）-------------
# 树是从 `main` 的 blob 投影的，工作区改动不参与；因此这里把 README 取出、重写
# 标记块、再以新 blob 写回临时 index，保证发布快照里的状态是发布时刻的实测值。
if git show "$BASE:README.md" > "$W/README.md" 2>/dev/null; then
  if command -v uv >/dev/null 2>&1; then
    if uv run --no-project python utils/gen_readme_status.py --file "$W/README.md"; then
      README_BLOB=$(git hash-object -w "$W/README.md") || die "hash-object README"
      git update-index --cacheinfo 100644,"$README_BLOB",README.md || die "update-index README"
      say "README status refreshed (blob=$README_BLOB)"
    else
      say "WARN: README status generation failed; publishing README as-is"
    fi
  else
    say "WARN: uv not found; README status not refreshed"
  fi
fi

TREE=$(git write-tree) || die "write-tree"
unset GIT_INDEX_FILE
say "tree=$TREE files=$(git ls-tree -r --name-only "$TREE" | wc -l)"

# ---- 2. 结构断言 ----------------------------------------------------------
tops=$(git ls-tree --name-only "$TREE")
for need in README.md LICENSE NOTICE; do
  printf '%s\n' "$tops" | grep -qx "$need" || die "missing $need in projection"
done
for bad in .serena .omp designs synth plan docs wiki temp logs AGENTS.md .env.openpif .publish; do
  printf '%s\n' "$tops" | grep -qx "$bad" && die "forbidden top-level entry: $bad"
done
# 厂商宏/PD 二进制断言：白名单 + .gitignore 仍可能被 `git add -f` 绕过，这里按投影树兜底。
files=$(git ls-tree -r --name-only "$TREE")
if printf '%s\n' "$files" | grep -E '\.(gds|lef|lib|db|cdl)$' >/dev/null; then
  printf '%s\n' "$files" | grep -E '\.(gds|lef|lib|db|cdl)$' | head -5 >&2
  die "vendor macro/PD binary leaked into projection"
fi

# ---- 3. 泄漏扫描（内容级）-------------------------------------------------
# 模式清单放在公开面之外（.publish/ 在禁列里，不进投影），脚本本身因此不含内部字面量
PAT_FILE=${PUBLISH_LEAK_PATTERNS:-.publish/leak-patterns.txt}
[ -r "$PAT_FILE" ] || die "missing leak pattern file: $PAT_FILE"
PAT=$(tr '\n' '|' < "$PAT_FILE" | sed 's/|$//')
if git grep -I -l -E "$PAT" "$TREE" -- . > "$W/leaks.txt" 2>/dev/null; then
  say "leak hits:"; sed -n '1,10p' "$W/leaks.txt"
  die "content leak scan failed"
fi

# ---- 4. 提交（固定身份）---------------------------------------------------
SHA=$(GIT_AUTHOR_NAME=OpenPif GIT_AUTHOR_EMAIL=openpif@users.noreply.github.com \
      GIT_COMMITTER_NAME=OpenPif GIT_COMMITTER_EMAIL=openpif@users.noreply.github.com \
      git commit-tree "$TREE" -m "OpenPif public snapshot $(date -u +%Y-%m-%d)") || die "commit-tree"
say "snapshot=$SHA"

# ---- 5. 推送（force-with-lease）------------------------------------------
REMOTE_TIP=$(git ls-remote "$REMOTE" "refs/heads/$BRANCH" | awk '{print $1}')
if [ -n "$REMOTE_TIP" ]; then LEASE="--force-with-lease=refs/heads/$BRANCH:$REMOTE_TIP"; else LEASE="--force-with-lease=refs/heads/$BRANCH:"; fi
say "remote tip=${REMOTE_TIP:-<none>}"
if [ "$DRY" = 1 ]; then say "dry-run: skip push"; git branch -f "$BRANCH" "$SHA"; exit 0; fi

git push "$REMOTE" "$SHA:refs/heads/$BRANCH" $LEASE || die "push failed"
git branch -f "$BRANCH" "$SHA"
say "published $SHA -> $REMOTE/$BRANCH"

# ---- 6. 日志清理 ----------------------------------------------------------
ls -1t "$LOG_DIR"/*.log 2>/dev/null | tail -n +91 | xargs -r mv -t "$ROOT/temp/deleted/" 2>/dev/null || true
