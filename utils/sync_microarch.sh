#!/usr/bin/env bash
# 同步 microarch 展示副本：spec/design/microarch/*.md → microarch/*.md
#
# 权威 = spec/design/microarch/（工程内 @spec-ref 引用的是这一份）；根 microarch/ 只是
# 对外展示副本（用户要求可独立浏览/推送）。手改任一侧都会漂移，因此：
#   - 根侧 README.md 由本脚本生成（指针 + 索引），不要手改；
#   - 其余文档只从 spec 侧单向同步过来，不要手改根侧。
#
# 用法：
#   bash utils/sync_microarch.sh           # 同步（-v 打印每份改动）
#   bash utils/sync_microarch.sh --check   # 只比对，rc=1 = 有漂移（CI/提交前用）
set -euo pipefail

SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SRC")/.." && pwd)
cd "$ROOT"

FROM=spec/design/microarch
TO=microarch
CHECK=0
[[ "${1:-}" == "--check" ]] && CHECK=1

[[ -d "$FROM" ]] || { echo "ERR: 缺 $FROM" >&2; exit 2; }
mkdir -p "$TO"

drift=0
synced=0
for f in "$FROM"/*.md; do
  b=$(basename "$f")
  [[ "$b" == "README.md" ]] && continue
  if cmp -s "$f" "$TO/$b"; then continue; fi
  drift=$((drift+1))
  if [[ $CHECK == 1 ]]; then
    echo "DRIFT $TO/$b"
  else
    cp -f "$f" "$TO/$b"
    synced=$((synced+1))
    [[ "${V:-0}" == 1 ]] && echo "SYNC $TO/$b"
  fi
done

# 生成根侧 README（指针 + 索引）
gen_readme() {
  local tmp="$TO/.README.gen.md"
  {
    echo '# microarch（展示副本）'
    echo
    echo '> **权威文件在 `spec/design/microarch/`。** 本目录是它的单向同步副本，'
    echo '> 供独立浏览/对外展示；**不要手改这里**，改 `spec/design/microarch/` 后跑'
    echo '> `bash utils/sync_microarch.sh`（`--check` 可在提交前查漂移）。'
    echo
    echo '| 文档 | 行数 | 主题 |'
    echo '|---|---|---|'
    for f in "$TO"/*.md; do
      b=$(basename "$f")
      [[ "$b" == "README.md" ]] && continue
      title=$(sed -n 's/^title: *"\(.*\)"/\1/p' "$f" | head -1)
      [[ -z "$title" ]] && title=$(sed -n 's/^# //p' "$f" | head -1)
      printf '| [`%s`](%s) | %s | %s |\n' "$b" "$b" "$(wc -l < "$f")" "${title:-—}"
    done
  } > "$tmp"
  if ! cmp -s "$tmp" "$TO/README.md" 2>/dev/null; then
    if [[ $CHECK == 1 ]]; then echo "DRIFT $TO/README.md"; return 1; fi
    mv -f "$tmp" "$TO/README.md"; synced=$((synced+1))
  else
    mv -f "$tmp" "$ROOT/temp/deleted/microarch-readme.tmp" 2>/dev/null || true
  fi
  return 0
}

if ! gen_readme; then drift=$((drift+1)); fi

if [[ $CHECK == 1 ]]; then
  if [[ $drift -gt 0 ]]; then
    echo "MICROARCH-DRIFT files=$drift（跑 bash utils/sync_microarch.sh 修复）"
    exit 1
  fi
  echo "MICROARCH-OK"
else
  echo "MICROARCH-SYNC synced=$synced"
fi
