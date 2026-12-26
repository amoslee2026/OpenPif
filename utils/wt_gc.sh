#!/usr/bin/env bash
# wt_gc.sh —— worktree 批量回收（默认 dry-run，显式 --apply 才删）
#
# 事故背景（2026-12-07 I-WT-SWEEP-INC）：一次临时 sweep 用「精确名字 allowlist + pgrep -f 判占用」，
# 误删 48 棵已合 detached 树（代码由 archive tag 保住，logs/ 只回收 8KB）。本脚本把安全规则固化成代码：
#   1. allowlist 是**前缀**（ncwb* lsu* ...），不是精确名字；
#   2. 占用判定 = cmdline 含该路径（等价 `pgrep -f`）**或** /proc/<pid>/cwd 落在该树内；
#   3. 近 WT_GC_RECENT_MIN（默认 120）分钟内有文件改动 ⇒ 视为在用，跳过；
#   4. 删除前保全**未跟踪/被忽略的证据文件**（logs/ 整树 rsync + reports|temp|*.md 未跟踪项），
#      拷贝失败、文件数/字节数不一致、或超出 WT_GC_MAX_COPY_MB 一律拒绝删除；
#   5. 默认干跑；只有 --apply 才动树，且只有全条件满足的 detached 树才会被删。
#
# 用法：
#   bash utils/wt_gc.sh                        # 干跑：候选表（不删任何东西）
#   bash utils/wt_gc.sh --only '/tmp/gc-*'     # 干跑：只看匹配路径（可重复）
#   bash utils/wt_gc.sh --apply [--only GLOB]  # 真删；条件不全满足的树一律 SKIP
#
# 环境变量：
#   BASE_BRANCH         合并基准（默认 main）
#   WT_GC_KEEP_PREFIX   allowlist 前缀，空格分隔
#   WT_GC_RECENT_MIN    「近期改动」窗口（分钟，默认 120）
#   WT_GC_OUT           落盘根（默认 <主 worktree>/temp/deleted）
#   WT_GC_JOBS          并行度（默认 8；本仓 git 单次调用 ~1s，只对候选跑 status）
#   WT_GC_MAX_COPY_MB   单树证据拷贝上限（默认 512；超限跳过待人工处理）
set -uo pipefail
SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(git -C "$(dirname "$SRC")/.." rev-parse --show-toplevel 2>/dev/null) || { echo "not a git repo" >&2; exit 2; }
# 主 worktree（porcelain 第一项）——从任意 linked worktree 调用时路径/temp 归属保持一致
MAINWT=$(git -C "$ROOT" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
[ -n "$MAINWT" ] && ROOT=$MAINWT
CALLPWD=$(pwd -P)
cd "$ROOT" || exit 2
OUT=${WT_GC_OUT:-$ROOT/temp/deleted}
BASE=${BASE_BRANCH:-main}
RECENT_MIN=${WT_GC_RECENT_MIN:-120}
JOBS=${WT_GC_JOBS:-8}
MAX_COPY_MB=${WT_GC_MAX_COPY_MB:-512}
KEEP_PREFIX=${WT_GC_KEEP_PREFIX:-"ncwb lsu lq csrgaps cjpegfix bpufix dcwait fpuchk i169 cjbase mctest f3cone ibufw issfix opivi hier cmpoff cmp2026 actbase asm9base l1dfix socspec2 ret e1ev"}
STAMP=$(date +%Y%m%d)
TS=$(date +%Y%m%dT%H%M%S)
git rev-parse -q --verify "refs/heads/$BASE" >/dev/null || { echo "no such base branch: $BASE" >&2; exit 2; }

MODE=--list
ONLY=()
while [ $# -gt 0 ]; do
  case "$1" in
    --list) MODE=--list; shift ;;
    --apply) MODE=--apply; shift ;;
    --only) ONLY+=("${2:?--only needs a path glob}"); shift 2 ;;
    -h|--help) sed -n '2,29p' "$SRC"; exit 0 ;;
    *) echo "unknown arg: $1 (try --help)" >&2; exit 2 ;;
  esac
done

TMPD=$(mktemp -d "${TMPDIR:-/tmp}/wt_gc.XXXXXX") || exit 2
CWD_LIST="$TMPD/cwd.list"
CMD_LIST="$TMPD/cmd.list"
SEL_FILE="$TMPD/cand"
cleanup(){ rm -rf "$TMPD"; }
trap cleanup EXIT

wt_selected(){ # 0 = 该路径在 --only 范围内（未给 --only 时全部命中）
  [ ${#ONLY[@]} -eq 0 ] && return 0
  local p
  for p in "${ONLY[@]}"; do case "$1" in $p) return 0 ;; esac; done
  return 1
}
allow_hit(){ # 0 = 命中前缀 allowlist；$1 = 树名，$2 = 相对 wt/ 的名字
  local p
  for p in $KEEP_PREFIX; do
    case "$1" in "$p"*) return 0 ;; esac
    [ -n "$2" ] && case "$2" in "$p"*) return 0 ;; esac
  done
  return 1
}
proc_snapshot(){ # $1=force 时重建。一次性抓全部进程 cmdline + cwd
  if [ "${1:-}" = force ] || [ ! -s "$CMD_LIST" ]; then
    cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' '\n' > "$CMD_LIST"
    ls -l /proc/[0-9]*/cwd 2>/dev/null | sed -n 's/^.* -> //p' | sort -u > "$CWD_LIST"
  fi
}
busy(){ # 0 = 有进程在用该树：cmdline 含该路径（= pgrep -f）或 cwd 落在树内
  proc_snapshot "${2:-}"
  grep -F -q -- "$1" "$CMD_LIST" && return 0
  awk -v w="$1" '$0==w || index($0, w"/")==1 {f=1; exit} END{exit !f}' "$CWD_LIST"
}
recent_hit(){ # 0 = 近 RECENT_MIN 分钟有文件改动（忽略 worktree 的 .git 指针文件）
  [ -d "$1" ] || return 1
  find "$1" -path "$1/.git" -prune -o -newermt "-${RECENT_MIN} minutes" -print -quit 2>/dev/null | grep -q .
}
probe(){ # 仅对候选并行跑 status：输出 "<i>|<dirty>|<n_untracked>"
  xargs -a "$SEL_FILE" -d '\n' -P "$JOBS" -I LINE bash -c '
    line=$1; i=${line%%|*}; w=${line#*|}
    s=$(git --no-optional-locks -C "$w" status --porcelain 2>/dev/null)
    if [ -n "$s" ]; then
      d=yes; n=$(git --no-optional-locks -C "$w" ls-files --others --exclude-standard 2>/dev/null | wc -l)
    else
      d=no; n=0
    fi
    printf "%s|%s|%s\n" "$i" "$d" "$n"
  ' _ LINE
}
bytes_of(){ # $1 = 路径清单（相对当前目录）→ 总字节数
  xargs -a "$1" -d '\n' stat -c %s 2>/dev/null | awk '{s+=$1} END{print s+0}'
}
untracked_list(){ # $1 = wt, $2 = 输出清单文件：未跟踪 + 证据类被忽略文件（logs/ 走整树另拷）
  local w=$1 f=$2 spec=()
  [ -d "$w/reports" ] && spec+=(reports)
  [ -d "$w/temp" ] && spec+=(temp)
  spec+=('*.md')
  { git -C "$w" ls-files --others --exclude-standard 2>/dev/null
    git -C "$w" ls-files --others --ignored --exclude-standard -- "${spec[@]}" 2>/dev/null
  } | grep -Ev '^logs/' | sort -u > "$f"
}

# ---- 枚举（porcelain 解析到数组，避免子 shell 丢状态）----
W_PATH=(); W_HEAD=(); W_BR=()
while IFS= read -r line; do
  case "$line" in
    "worktree "*) W_PATH+=("${line#worktree }"); W_BR+=("") ;;
    "HEAD "*) W_HEAD+=("${line#HEAD }") ;;
    "branch "*) W_BR[${#W_BR[@]}-1]=${line#branch refs/heads/} ;;
  esac
done < <(git worktree list --porcelain)

# 合并判定一次性预取（等价 merge-base --is-ancestor，避免每树一次 git 调用）
BASE_COMMITS="$TMPD/base_commits"
git rev-list "$BASE" > "$BASE_COMMITS" 2>/dev/null || { echo "git rev-list $BASE failed" >&2; exit 2; }

T_TYPE=(); T_MERGED=(); T_RECENT=(); T_DIRTY=(); T_BUSY=(); T_ALLOW=(); T_REASON=(); T_NUN=()
: > "$SEL_FILE"
for i in "${!W_PATH[@]}"; do
  w=${W_PATH[$i]}; sha=${W_HEAD[$i]:-}; br=${W_BR[$i]}
  if [ -n "$br" ]; then T_TYPE[$i]=branch; else T_TYPE[$i]=detached; fi
  [ -d "$w" ] || T_TYPE[$i]=missing
  T_MERGED[$i]=-; T_RECENT[$i]=-; T_DIRTY[$i]=-; T_BUSY[$i]=-; T_ALLOW[$i]=no; T_REASON[$i]=""; T_NUN[$i]=-
  wt_selected "$w" || { T_REASON[$i]=unselected; continue; }
  [ "$w" = "$ROOT" ] && { T_REASON[$i]=main-worktree; continue; }

  name=$(basename "$w"); rel=""
  case "$w" in "$ROOT"/wt/*) rel=${w#"$ROOT"/wt/} ;; esac
  merged=no
  [ "${T_TYPE[$i]}" != missing ] && grep -qxF -- "$sha" "$BASE_COMMITS" && merged=yes
  T_MERGED[$i]=$merged
  allow_hit "$name" "$rel" && T_ALLOW[$i]=yes

  reason=""
  if [ "${T_TYPE[$i]}" = branch ]; then reason="has-branch($br)"
  elif [ "${T_TYPE[$i]}" = missing ]; then reason=missing-dir
  elif [ "$merged" != yes ]; then reason=not-merged
  else
    # 只有「已合并的 detached 树」才可能被删，才值得付 find/busy/status 的代价
    recent_hit "$w" && T_RECENT[$i]=yes || T_RECENT[$i]=no
    busy "$w" && T_BUSY[$i]=yes || T_BUSY[$i]=no
    case "$CALLPWD/" in "$w"/*) reason=self-cwd ;; esac
    if [ -z "$reason" ]; then
      if [ "${T_RECENT[$i]}" = yes ]; then reason="recent(<${RECENT_MIN}m)"
      elif [ "${T_BUSY[$i]}" = yes ]; then reason=busy
      elif [ "${T_ALLOW[$i]}" = yes ]; then reason=allowlist
      fi
    fi
  fi
  T_REASON[$i]=$reason
  if [ -z "$reason" ]; then printf '%s|%s\n' "$i" "$w" >> "$SEL_FILE"; fi
done

# ---- 只对候选算 dirty / untracked 计数（并行；本仓单次 git 调用约 1s）----
if [ -s "$SEL_FILE" ]; then
  while IFS='|' read -r i d n; do
    T_DIRTY[$i]=$d; T_NUN[$i]=$n
    [ "$d" = yes ] && [ -z "${T_REASON[$i]}" ] && T_REASON[$i]=dirty
  done < <(probe)
fi

# ---- 输出/回收 ----
ROWS="$TMPD/rows.tsv"
if [ "$MODE" = "--apply" ]; then
  mkdir -p "$OUT"
  ROWS="$OUT/wt-gc-$TS.tsv"
fi
printf 'status\ttree\tsha\ttype\tmerged\tdirty\trecent\tallow\tbusy\tn_untracked\tn_logs\trsync_rc\tremoved\tdetail\n' > "$ROWS"

for i in "${!W_PATH[@]}"; do
  [ "${T_REASON[$i]}" = unselected ] && continue
  w=${W_PATH[$i]}; sha=${W_HEAD[$i]:-}
  name=$(basename "$w"); rel=""
  case "$w" in "$ROOT"/wt/*) rel=${w#"$ROOT"/wt/} ;; esac
  name_safe=${rel:-$name}; name_safe=${name_safe//\//-}
  reason=${T_REASON[$i]}
  if [ -n "$reason" ]; then
    printf 'SKIP\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\t-\tno\t%s\n' \
      "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
      "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "${T_NUN[$i]}" "$reason" >> "$ROWS"
    continue
  fi
  if [ "$MODE" != "--apply" ]; then
    printf 'DELETE?\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\t-\tno\t%s\n' \
      "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
      "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "${T_NUN[$i]}" eligible >> "$ROWS"
    continue
  fi

  # ---- 真删前复核（防线在删除这一步重复一次）----
  if busy "$w" force; then
    printf 'SKIP\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tyes\t%s\t-\t-\tno\t%s\n' \
      "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
      "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_NUN[$i]}" "busy-recheck" >> "$ROWS"
    continue
  fi
  if [ -n "$(git --no-optional-locks -C "$w" status --porcelain 2>/dev/null)" ]; then
    printf 'SKIP\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\t-\tno\t%s\n' \
      "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "yes" "${T_RECENT[$i]}" \
      "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "${T_NUN[$i]}" "dirty-recheck" >> "$ROWS"
    continue
  fi

  # ---- archive tag（代码兜底）----
  tag="archive/$STAMP/wt-$name_safe-${sha:0:9}"
  if git rev-parse -q --verify "refs/tags/$tag" >/dev/null 2>&1; then
    [ "$(git rev-parse -q --verify "$tag^{commit}" 2>/dev/null)" = "$sha" ] || tag="$tag-$TS"
  fi
  if ! git tag -f "$tag" "$sha" >/dev/null 2>&1; then
    printf 'SKIP\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\t-\tno\t%s\n' \
      "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
      "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "${T_NUN[$i]}" "tag-failed($tag)" >> "$ROWS"
    continue
  fi

  # ---- 证据保全 1：未跟踪 + reports/temp/*.md 被忽略文件 ----
  ulist="$TMPD/untracked.$name_safe"
  untracked_list "$w" "$ulist"
  nun=$(wc -l < "$ulist")
  if [ "$nun" -gt 0 ]; then
    ub=$( (cd "$w" && bytes_of "$ulist") )
    if [ "$ub" -gt $(( MAX_COPY_MB * 1024 * 1024 )) ]; then
      printf 'SKIP\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\t-\tno\t%s\n' \
        "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
        "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "$nun" \
        "untracked-too-big($ub B > ${MAX_COPY_MB}MB, 需人工搬运)" >> "$ROWS"
      continue
    fi
    udest="$OUT/wt-untracked-$name_safe/$TS"
    mkdir -p "$udest"
    if ! rsync -a --files-from="$ulist" "$w/" "$udest/" 2>/dev/null; then
      printf 'SKIP\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\t1\tno\t%s\n' \
        "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
        "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "$nun" \
        "untracked-rsync-failed($udest)" >> "$ROWS"
      continue
    fi
    un=$(find "$udest" -type f | wc -l)
    ub2=$(find "$udest" -type f -printf '%s\n' | awk '{s+=$1} END{print s+0}')
    if [ "$un" -ne "$nun" ] || [ "$ub" -ne "$ub2" ]; then
      printf 'SKIP\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\t0\tno\t%s\n' \
        "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
        "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "$nun" \
        "untracked-verify-failed(n=$nun/$un b=$ub/$ub2 -> $udest)" >> "$ROWS"
      continue
    fi
  fi

  # ---- 证据保全 2：logs/ 整树 ----
  nlogs=0
  if [ -d "$w/logs" ]; then
    ldest="$OUT/wt-logs-$name_safe"
    mkdir -p "$ldest"
    nlogs=$(find "$w/logs" -type f | wc -l)
    if ! rsync -a "$w/logs/" "$ldest/" 2>/dev/null; then
      printf 'SKIP\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t1\tno\t%s\n' \
        "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
        "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "$nun" "$nlogs" \
        "logs-rsync-failed($ldest)" >> "$ROWS"
      continue
    fi
    ldiff=$(rsync -a -n -i "$w/logs/" "$ldest/" 2>/dev/null | wc -l)
    if [ "$ldiff" -ne 0 ]; then
      printf 'SKIP\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t0\tno\t%s\n' \
        "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
        "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "$nun" "$nlogs" \
        "logs-verify-failed(diff=$ldiff -> $ldest)" >> "$ROWS"
      continue
    fi
  fi

  if git worktree remove --force "$w" 2>/dev/null; then
    printf 'DELETED\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t0\tyes\t%s\n' \
      "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
      "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "$nun" "$nlogs" \
      "tag=$tag untracked->$OUT/wt-untracked-$name_safe/$TS logs->$OUT/wt-logs-$name_safe" >> "$ROWS"
  else
    printf 'FAIL\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t0\tno\t%s\n' \
      "$w" "${sha:0:9}" "${T_TYPE[$i]}" "${T_MERGED[$i]}" "${T_DIRTY[$i]}" \
      "${T_RECENT[$i]}" "${T_ALLOW[$i]}" "${T_BUSY[$i]}" "$nun" "$nlogs" \
      "remove-failed tag=$tag" >> "$ROWS"
  fi
done

if [ "$MODE" = "--apply" ]; then
  git worktree prune >/dev/null 2>&1
  echo "== --apply 明细（$ROWS）=="
  column -t -s $'\t' < "$ROWS"
  # 计数一律从日志文件统计（不在子 shell 里累加）
  awk -F'\t' 'NR>1{c[$1]++} END{printf "scanned=%d", NR-1; for (k in c) printf " %s=%d", k, c[k]; print ""}' "$ROWS"
  echo "worktrees_now=$(git worktree list | wc -l)"
else
  echo "== worktree 干跑清单（BASE=$BASE, allow 前缀: $KEEP_PREFIX, recent<${RECENT_MIN}m; 未删任何东西）=="
  echo "   dirty/untracked 只对通过 type/merged/recent/busy/allow 的候选计算（否则记 '-'）"
  printf 'status\ttree\tsha\ttype\tmerged\tdirty\trecent\tallow\tbusy\tuntracked_files\tdetail\n' > "$ROWS.lst"
  awk -F'\t' 'NR>1{print $1"\t"$2"\t"$3"\t"$4"\t"$5"\t"$6"\t"$7"\t"$8"\t"$9"\t"$10"\t"$14}' "$ROWS" >> "$ROWS.lst"
  column -t -s $'\t' < "$ROWS.lst"
  awk -F'\t' 'NR>1{t++; if($1=="DELETE?")e++; r[$14]++}
    END{printf "scanned=%d eligible=%d skip=%d", t, e+0, t-e;
        for (k in r) if(k!="eligible") printf " [%s]=%d", k, r[k]; print ""}' "$ROWS"
fi
