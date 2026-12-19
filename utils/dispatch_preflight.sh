#!/usr/bin/env bash
# dispatch_preflight.sh — 派发/合并前预检（WBS v4 §6/§8.4；本地 playbook §5）
#
# 用法：
#   bash utils/dispatch_preflight.sh          # 派发前：main 干净、锁健康、分支/树配额
#   bash utils/dispatch_preflight.sh --post   # 合并后：陈旧 index、树配额、锁残留
#
# 退出码：0 = 可继续；1 = 阻断（有红项）；2 = 用法错误。
set -uo pipefail

MODE=${1:-pre}
case "$MODE" in
  pre|--pre) MODE=pre ;;
  post|--post) MODE=post ;;
  -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
  *) echo "usage: $0 [--pre|--post]" >&2; exit 2 ;;
esac

R=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "BLOCK: 不在 git 仓库内" >&2; exit 1; }
cd "$R" || exit 2
RED=0
say()  { printf '%-8s %s\n' "$1" "$2"; }
ok()   { say "OK"   "$1"; }
warn() { say "WARN" "$1"; }
bad()  { say "BLOCK" "$1"; RED=1; }

# 1) main 工作树干净（派发前必须；合并后允许只剩 ignore 产物）
DIRTY=$(git status --porcelain | wc -l)
if [ "$MODE" = pre ]; then
  if [ "$DIRTY" -eq 0 ]; then ok "main 工作树干净"; else bad "main 有 $DIRTY 个未提交项（派发前必须干净）"; fi
fi

# 2) 合并锁：pid 存活校验
SLOT=temp/locks/merge.slot
if [ -e "$SLOT" ]; then
  PIDF="$SLOT/pid"
  if [ -f "$PIDF" ]; then
    P=$(<"$PIDF")
    if [ -n "${P:-}" ] && [ -d "/proc/$P" ]; then
      warn "合并槽被占用（pid $P 存活）——合并进行中，禁止 main 提交"
    else
      bad "合并槽是陈旧锁（pid ${P:-?} 不存在）——按约定 mv 到 temp/deleted/stale-locks/"
    fi
  else
    bad "合并槽缺 pid 文件（疑似陈旧锁）"
  fi
else
  ok "合并槽空闲"
fi

# 3) perf 独占锁：pid 存活校验
PL=/tmp/openpif_perf.lock
if [ -d "$PL" ]; then
  PP=$(<"$PL/pid" 2>/dev/null)
  if [ -n "${PP:-}" ] && [ -d "/proc/$PP" ]; then
    warn "perf 锁被 pid $PP 持有（性能类 gate 会等待）"
  else
    warn "perf 锁疑似 stale（pid ${PP:-?}）——按 run_core_rtl.sh 约定改名 .stale.*"
  fi
fi

# 4) 活跃分支配额（§6 R2：≤8；不含 main 与 archive/*）
BR=$(git branch --format='%(refname:short)' | grep -Ev '^(main|\*)$' | wc -l)
if [ "$BR" -le 8 ]; then ok "活跃本地分支 $BR/8"; else warn "本地分支 $BR > 8（超出 §6 R2，收口时回收）"; fi

# 5) worktree 配额（本仓历史残留多，阈值放宽为 130 只告警）
WT=$(git worktree list | wc -l)
if [ "$WT" -le 20 ]; then ok "worktree $WT"; else warn "worktree $WT 棵（建议收口后清理历史树）"; fi

# 6) 合并后：陈旧 index 检测（HEAD 有文件、磁盘存在、index 记成删除）
if [ "$MODE" = post ]; then
  STALE=0
  while IFS=$'\t' read -r st path; do
    case "$st" in
      D) [ -e "$path" ] && { STALE=$((STALE+1)); echo "  stale-index: $path"; } ;;
    esac
  done < <(git diff HEAD --name-status)
  if [ "$STALE" -eq 0 ]; then ok "无陈旧 index"; else bad "检出 $STALE 个陈旧 index 项（用 git show HEAD:<path> 定点恢复，禁 reset）"; fi
  [ "$DIRTY" -eq 0 ] && ok "main 工作树干净" || warn "main 仍有 $DIRTY 个未提交项"
fi

# 7) 回包契约提示（只提示，不阻断）
warn "回包末行必须为：K-id#attempt<TAB>state<TAB>evidence<TAB>gate"

# 8) 脚本约定：utils/*.sh 禁止把 rg 当搜索命令（本机无 /usr/bin/rg，会 fail-open）
RGHIT=$(find utils -maxdepth 1 -name '*.sh' -exec grep -lE '^[[:space:]]*rg[[:space:]]|\|[[:space:]]*rg[[:space:]]' {} + 2>/dev/null | sed -n '1,3p')
if [ -n "$RGHIT" ]; then
  warn "utils/*.sh 中存在 rg 调用（约定禁用），首例：$(echo "$RGHIT" | sed -n '1p')"
else
  ok "utils/*.sh 未使用 rg"
fi

echo "---"
if [ "$RED" -eq 0 ]; then echo "RESULT: PASS"; else echo "RESULT: BLOCK"; fi
exit "$RED"
