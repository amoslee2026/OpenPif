#!/usr/bin/env bash
# branch_retire.sh <branch> [--wt <path>] [--tag <name>]
# 实验/验证分支退役：证据先落 /tmp，再回收 worktree 与分支（2026-12-04 用户决策）。
# 证据目录：$TMPDIR/OpenPif/evidence/<branch>-<ts>/{ref.txt,diffstat.txt,tip.patch,log.txt}
#
# 2026-12-07 事故（I-WT-SWEEP-INC）后加固删除前流程，三判 + 证据全量保全：
#   1. detached-or-explicit：只回收 --wt 显式指定的树；树若检出别的分支则拒绝；
#   2. recent：近 WT_RETIRE_RECENT_MIN（默认 120）分钟内有文件改动 ⇒ 视为在用，拒绝；
#   3. busy：`pgrep -f <path>` 或 /proc/<pid>/cwd 落在树内 ⇒ 拒绝（agent 常属后者）；
#   4. 未跟踪文件（含 reports/、temp/、*.md 等被忽略证据）先 rsync 到
#      temp/deleted/wt-untracked-<base>/<ts>/，rc≠0 或文件数/字节数不一致 ⇒ 拒绝删除；
#   5. logs/ 整树 rsync -a 到 logs/wt-evidence/<branch>/（不再是 cp 散拷、也不再抽查）；
#   6. 任一保全失败都拒绝删除，代码兜底仍是 archive/<branch>-<date> tag。
set -uo pipefail
BR=${1:?usage: branch_retire.sh <branch> [--wt path] [--tag name]}
shift
WT=""; TAG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --wt) WT=$2; shift 2 ;;
    --tag) TAG=$2; shift 2 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "not a git repo" >&2; exit 2; }
RECENT_MIN=${WT_RETIRE_RECENT_MIN:-120}
TS=$(date +%Y%m%dT%H%M%S)
OUT=$TMPDIR/OpenPif/evidence/${BR//\//_}-$TS
mkdir -p "$OUT"
TIP=$(git rev-parse "$BR") || { echo "no such branch $BR" >&2; exit 3; }
git log -1 --format='%H %ad %an %s' --date=iso "$BR" > "$OUT/ref.txt"
git rev-list --count main.."$BR" >> "$OUT/ref.txt" 2>/dev/null || true
git format-patch --stdout main.."$BR" > "$OUT/tip.patch" 2>/dev/null || git format-patch --stdout -1 "$BR" > "$OUT/tip.patch"
git diff --stat main..."$BR" > "$OUT/diffstat.txt" 2>/dev/null || true
{ echo "branch=$BR tip=$TIP"; echo "evidence=$OUT"; } | tee "$OUT/log.txt"

wt_busy(){ # 0 = 有进程在用该树：cmdline 命中（= pgrep -f）或 cwd 落在树内
  pgrep -f -- "$1" >/dev/null 2>&1 && return 0
  local snap rc
  snap=$(mktemp "${TMPDIR:-/tmp}/wt_busy.XXXXXX") || return 1
  ls -l /proc/[0-9]*/cwd 2>/dev/null | sed -n 's/^.* -> //p' > "$snap"
  awk -v w="$1" '$0==w || index($0, w"/")==1 {f=1; exit} END{exit !f}' "$snap"
  rc=$?
  rm -f "$snap"
  return $rc
}
wt_recent(){ # 0 = 近 RECENT_MIN 分钟有文件改动
  [ -d "$1" ] || return 1
  find "$1" -path "$1/.git" -prune -o -newermt "-${RECENT_MIN} minutes" -print -quit 2>/dev/null | grep -q .
}
wt_gates(){ # $1 = 绝对路径, $2 = 待退役分支 → 0 通过
  local w=$1 b=$2 hb
  # 在飞 agent 白名单（2026-12-07）：temp/locks/agent_keep.txt 每行一个 worktree 目录名。
  # 分支 tip 仍是 main 祖先（尚无提交）的在飞 agent 会被 merged 判定误伤，必须显式保护。
  local keep="$ROOT/temp/locks/agent_keep.txt"
  if [ -f "$keep" ] && awk -v n="$(basename "$w")" '$0==n{f=1} END{exit !f}' "$keep"; then
    echo "SKIP: $w 在 agent keep 列表中（在飞），拒绝回收" >&2
    return 1
  fi
  hb=$(git -C "$w" rev-parse --abbrev-ref HEAD 2>/dev/null) || hb=""
  if [ -n "$hb" ] && [ "$hb" != "HEAD" ] && [ "$hb" != "$b" ]; then
    echo "SKIP: $w 检出的是 $hb（不是待退役分支 $b），拒绝回收" >&2
    return 1
  fi
  if wt_recent "$w"; then
    # 已合入 main 的分支：recent 改动可能只是 merge3 的 read-tree 同步，不是 agent 在写。
    if git -C "$ROOT" merge-base --is-ancestor "$b" main 2>/dev/null; then
      echo "NOTE: $w 近 ${RECENT_MIN} 分钟有改动，但 $b 已合入 main ⇒ 仅写操作日志，继续回收" >&2
    else
      echo "SKIP: $w 近 ${RECENT_MIN} 分钟内仍有文件改动（in-flight），拒绝回收" >&2
      return 1
    fi
  fi
  if wt_busy "$w"; then
    echo "SKIP: $w 正被进程占用（pgrep -f / /proc cwd 命中），拒绝回收" >&2
    return 1
  fi
  return 0
}
untracked_preserve(){ # $1 = wt, $2 = 落盘根 → 0 成功保全（含空集）
  local w=$1 dest=$2 list srcn srcb dstn dstb spec=()
  [ -d "$w/reports" ] && spec+=(reports)
  [ -d "$w/temp" ] && spec+=(temp)
  spec+=('*.md')
  list=$(mktemp "${TMPDIR:-/tmp}/wt_untracked.XXXXXX") || return 1
  { git -C "$w" ls-files --others --exclude-standard 2>/dev/null
    git -C "$w" ls-files --others --ignored --exclude-standard -- "${spec[@]}" 2>/dev/null
  } | grep -Ev '^logs/' | sort -u > "$list"
  srcn=$(wc -l < "$list")
  if [ "$srcn" -eq 0 ]; then
    rm -f "$list"; echo "untracked: none"; return 0
  fi
  srcb=$( (cd "$w" && xargs -a "$list" -d '\n' stat -c %s 2>/dev/null | awk '{s+=$1} END{print s+0}') )
  mkdir -p "$dest"
  if ! rsync -a --files-from="$list" "$w/" "$dest/" 2>/dev/null; then
    echo "SKIP: $w 未跟踪文件 rsync 失败（$srcn files, $srcb B -> $dest），拒绝回收" >&2
    rm -f "$list"; return 1
  fi
  dstn=$(find "$dest" -type f | wc -l)
  dstb=$(find "$dest" -type f -printf '%s\n' | awk '{s+=$1} END{print s+0}')
  # 以 rsync 自身 dry-run diff 为准（--files-from 的计数/字节统计易受目录项影响）
  diffn=$(rsync -a -n -i --files-from="$list" "$w/" "$dest/" 2>/dev/null | wc -l)
  if [ "$diffn" -ne 0 ]; then
    echo "SKIP: $w 未跟踪文件保全校验失败（diff=$diffn, files $srcn/$dstn -> $dest），拒绝回收" >&2
    return 1
  fi
  echo "untracked preserved: $srcn files / $srcb B -> $dest"
  return 0
}
logs_preserve(){ # $1 = wt, $2 = 目标目录 → 0 成功（含无 logs/）
  local w=$1 dest=$2 srcn diffn
  [ -d "$w/logs" ] || { echo "logs: none"; return 0; }
  srcn=$(find "$w/logs" -type f | wc -l)
  mkdir -p "$dest"
  if ! rsync -a "$w/logs/" "$dest/" 2>/dev/null; then
    echo "SKIP: $w logs/ rsync 失败（-> $dest），拒绝回收" >&2
    return 1
  fi
  diffn=$(rsync -a -n -i "$w/logs/" "$dest/" 2>/dev/null | wc -l)
  if [ "$diffn" -ne 0 ]; then
    echo "SKIP: $w logs/ 整树校验未通过（diff=$diffn 项, $srcn files -> $dest），拒绝回收" >&2
    return 1
  fi
  echo "logs preserved: $srcn files -> $dest"
  return 0
}
wt_remove_guarded(){ # $1 = 绝对路径, $2 = 待退役分支 → 0 成功回收
  local w=$1
  wt_gates "$w" "$2" || return 1
  if ! git worktree remove "$w"; then
    echo "ERROR: worktree remove 失败（未强删），请人工处理 $w" >&2
    return 1
  fi
  return 0
}

if [ -n "$TAG" ]; then git tag -f "$TAG" "$BR" >/dev/null; fi
git tag -f "archive/${BR//\//-}-$(date +%Y%m%d)" "$BR" >/dev/null 2>&1 || true

if [ -n "$WT" ] && [ -d "$WT" ]; then
  ABS=$(readlink -f "$WT")
  BASE_NAME=$(basename "$ABS")
  # 三判先行的删除前护栏（事故 I-WT-SWEEP-INC 后加入）
  if ! wt_gates "$ABS" "$BR"; then
    exit 6
  fi
  # 证据保全 1：未跟踪 + 被忽略的证据类文件（必须在自动 WIP 提交之前，否则未跟踪项已被 commit）
  if ! untracked_preserve "$ABS" "$ROOT/temp/deleted/wt-untracked-$BASE_NAME/$TS"; then
    exit 7
  fi
  D=$(git -C "$WT" status --porcelain | head -3)
  if [ -n "$D" ]; then
    git -C "$WT" status --porcelain > "$OUT/wt-dirty.txt"
    git -C "$WT" add -A
    if ! git -C "$WT" -c user.name=OpenPif-bot -c user.email="${OPENPIF_BOT_EMAIL:-bot@example.com}" \
         commit -q -m "wip(archive): $BR"; then
      echo "ERROR: dirty $WT 提交失败，拒绝回收（请人工处理）" >&2
      exit 4
    fi
    NEWTIP=$(git -C "$WT" rev-parse HEAD)
    git tag -f "archive/${BR//\//-}-$(date +%Y%m%d)" "$NEWTIP" >/dev/null 2>&1 || true
    echo "dirty worktree committed as wip(archive) and archived at $NEWTIP"
  fi
  # 证据保全 2：logs/ 整树（gitignored 运行时目录，删树后不可恢复）
  if ! logs_preserve "$ABS" "$ROOT/logs/wt-evidence/${BR//\//_}"; then
    exit 8
  fi
  if ! wt_remove_guarded "$ABS" "$BR"; then
    exit 5
  fi
  echo "removed worktree $ABS"
fi
git worktree prune
if git branch -D "$BR" >/dev/null 2>&1; then
  echo "deleted branch $BR (archive tag kept)"
else
  echo "branch $BR not deleted (check refs)"
fi
