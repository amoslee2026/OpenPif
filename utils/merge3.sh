#!/usr/bin/env bash
# merge3.sh <wt> <branch> <tag> — 抗 main 漂移的合并推进（最多 8 次重试）
# 合并槽：并发 1、FIFO（§8.4）。锁在 temp/locks/merge.slot（mkdir 原子），持有者退出即释放。
set -u
R=$(git -C "$(dirname "${BASH_SOURCE[0]:-$0}")/.." rev-parse --show-toplevel)
WT=$1; BR=$2; TAG=$3
W=$R/$WT
MSG="merge: $BR 并入 main（$TAG）"

mkdir -p "$R/temp/locks" "$R/temp/deleted"
# 外层 flock（2026-12-07 事故）：merge3 被工具侧超时杀后进程可能残留，
# 两个实例可同时推进 main，产生重复 merge commit（94fcb0073/7c47f26b0/fa6bf1669）。
# 用 flock 串行化整个脚本；等待上限 2 h（超时则退出 7）。
exec 9>"$R/temp/locks/merge.flock"
if ! flock -w 7200 9; then
  echo "REJECT: 等待 merge.flock 超时（另一个 merge3 仍在运行？）" >&2
  exit 7
fi
LOCK="$R/temp/locks/merge.slot"
while ! mkdir "$LOCK" 2>/dev/null; do
  OWNER=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ -n "$OWNER" ] && ! kill -0 "$OWNER" 2>/dev/null; then
    mv "$LOCK" "$R/temp/deleted/merge.slot.stale.$(date +%s)" 2>/dev/null || true
    continue
  fi
  echo "[merge3] merge slot busy (pid ${OWNER:-?}); queued: $BR"
  sleep 30
done
echo $$ > "$LOCK/pid"
trap 'mv "$LOCK" "$R/temp/deleted/merge.slot.$$" 2>/dev/null || true' EXIT

cd "$R" || exit 2
# worktree 路径必须存在：否则后续 `git -C "$W"` 失败会被误判成「改了 AGENTS.md」（2026-12-05）。
[ -d "$W" ] || { echo "REJECT: worktree 不存在（$W）——检查大小写/路径" >&2; exit 3; }
# 未提交改动不得留在 main：本脚本收尾会按 status 覆盖脏文件，曾静默吞掉两次补丁（2026-12-04）。
# 规约文件完整性（2026-12-04）：AGENTS.md 被 agent 反复篡改过；除显式 spec 变更外必须 = HEAD。
if [ "$(git -C "$R" hash-object AGENTS.md 2>/dev/null)" != "$(git -C "$R" rev-parse HEAD:AGENTS.md)" ]; then
  echo "REJECT: AGENTS.md 与 HEAD 不一致（规约文件被改动）——先恢复/审查" >&2
  exit 3
fi
if [ -n "$(git -C "$R" status --porcelain)" ]; then
  echo "REJECT: main 工作区不干净（未提交改动会被覆盖）——先提交或 mv 到 temp/ 再合并" >&2
  git -C "$R" status --porcelain | head -5 >&2
  exit 3
fi
# 规约文件护栏（分支侧，2026-12-04）：除显式 spec 变更外，分支不得改 AGENTS.md——
# 否则会把 trim/改写混进合并冲突（smicpurge 曾触发）。要求分支树与该文件在 main 上逐字节一致。
if ! git -C "$W" diff --quiet main -- AGENTS.md 2>/dev/null; then
  if [ "${MERGE_ALLOW_AGENTS:-0}" = "1" ]; then
    # 显式 spec 变更通道（2026-12-08）：仅当改动是目录结构/规约同步且已在分支内审查过时使用
    echo "WARN: 分支改动了 AGENTS.md，但 MERGE_ALLOW_AGENTS=1 ⇒ 放行（请确认是目录/规约同步）" >&2
    git -C "$W" diff --stat main -- AGENTS.md >&2
  else
    echo "REJECT: $BR 改动了 AGENTS.md（规约文件）——先与 main 对齐或改用显式 spec 变更流程（MERGE_ALLOW_AGENTS=1）" >&2
    git -C "$W" diff --stat main -- AGENTS.md >&2
    exit 3
  fi
fi
D=$(git -C "$W" status --porcelain | head -5)
[ -n "$D" ] && { echo "REJECT: $W dirty"; echo "$D"; exit 3; }

for attempt in 1 2; do
  cd "$R" || exit 2
  MAIN=$(git rev-parse main)
  echo "=== attempt $attempt: main=${MAIN:0:9} branch=$(git rev-parse --short "$BR")"
  T=$(git merge-tree --write-tree main "$BR") || { echo "merge-tree CONFLICT"; exit 4; }
  C=$(git commit-tree "$T" -p main -p "$BR" -m "$MSG") || exit 5
  echo "merge commit=$C"

  # sync worktree to C
  git -C "$W" update-ref "refs/heads/$BR" "$C"
  # 把工作树同步到合并树（只读 plumbing；W 入口已保证干净）——否则 VCS/main_advance 编译的是旧分支树，
  # 2026-12-04 实测会把 rvvon 的 ICPD 修复"丢失"，误判 ncwb 失败。
  git -C "$W" read-tree -m -u HEAD || echo "WARN: worktree read-tree 失败（$W）"
  for f in $(git -C "$W" status --porcelain | awk '{print $2}'); do
    if git cat-file -e "$C:$f" 2>/dev/null; then
      mkdir -p "$(dirname "$W/$f")"; git cat-file -p "$C:$f" > "$W/$f"
      m=$(git ls-tree "$C" -- "$f" | awk '{print $1}')
      [ "$m" = "100755" ] && chmod +x "$W/$f" || chmod -x "$W/$f" 2>/dev/null || true
    fi
  done
  git -C "$W" add -A >/dev/null 2>&1

  RTLCHG=$(git diff --name-only main "$C" -- rtl | wc -l)
  ( cd "$W" && bash "$R/utils/main_advance.sh" "$C" ); rc=$?
  echo "advance_rc=$rc"
  case $rc in
    0) break ;;
    4) echo "main 漂移，重试"; continue ;;
    6) echo "branch -f 被拒 → update-ref 收尾"; break ;;
    9) echo "缺 ACT 证据 → 跑 ACT 后重试"
       ACT_RTL_OUT=$W/logs/act/rtl/$TAG ACT_RTL_JOBS=24 ACT_RTL_ELF_ROOT=$R/logs/act/work/act-elfs-v3 \
         bash -c "cd $W && bash verification/testcases/riscv/act4/run_rtl.sh" 2>&1 | tail -3
       continue ;;
    *) echo "FAIL rc=$rc"; exit $rc ;;
  esac
done

cd "$R" || exit 6
PRE_DIRTY=$(git status --porcelain | wc -l)
# 防丢提交（2026-12-04 事故）：合并树的第一父必须是当前 main。若 main 在 advance 之后、
# update-ref 之前前移（例如有人在合并期间提交），强制 update-ref 会把新提交静默丢弃。
BR_TIP=$(git rev-parse "$BR")
if [ "$(git rev-parse "$BR_TIP^1")" != "$(git rev-parse main)" ]; then
  echo "REJECT: main 在合并期间前移（$BR_TIP^1 != main）——重跑本支，不 update-ref" >&2
  exit 4
fi
git update-ref refs/heads/main "$BR_TIP"
# 以只更新工作树/索引的 plumbing 同步到新 main。
# 旧实现仅在主树完全干净时同步（PRE_DIRTY>0 就跳过），但主树常有与合并无关的
# 未提交产物（build.log、并行 agent 的 untracked），导致索引/工作树停留在旧
# HEAD，`git status` 把已合入的文件显示成误删（2026-12-04 两次）。`read-tree -m -u`
# 自身会拒绝覆盖有本地改动的路径，故可安全无条件尝试。
if ! git read-tree -m -u HEAD; then
  echo "WARN: read-tree 同步失败（主树有与合并重叠的未提交改动），请手工检查：" >&2
  git status --porcelain | head -10 >&2
else
  git update-index -q --refresh || true
fi
echo "--- main ---"; git log --oneline -1 main; echo "dirty=$(git status --porcelain | wc -l)"
# 合并后自动收尾（2026-12-07 用户问询）：branch tip == main 时，
# 归档 tag + 保全 logs/未跟踪文件 + 删 worktree + 删分支。
if [ "$(git rev-parse "$BR" 2>/dev/null)" = "$(git rev-parse main)" ] && [ -d "$W" ]; then
  bash "$R/utils/exp_branch_cleanup.sh" --branch "$BR" --worktree "$W" 2>&1 | tail -3 || true
  git -C "$R" worktree prune 2>/dev/null || true
fi
