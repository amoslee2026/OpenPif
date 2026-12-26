#!/usr/bin/env bash
# dc_run.sh — 全局 DC 并发闸门（mkdir 原子槽位，替代 flock）
# 为什么不用 flock：flock 的 fd 会泄漏进长命 shell/会话（2026-11-25：一个存活 5 天的 omp
# 会话持有 /tmp/openpif_dc.lock 的 5 个 fd，使 4 个 agent 全部卡死）。mkdir 原子且无 fd。
# 用法：bash utils/dc_run.sh <agent> [--slots N] [--timeout SEC] -- <cmd...>
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
. "$ROOT/utils/paths.sh"
SLOT_ROOT=${DC_SLOT_ROOT:-$QY_DC_SLOT_ROOT}
# 日志必须与槽位同域、全局唯一：过去写到 **调用者树** 的 logs/synth/ 下，于是每个
# worktree 各有一份，跨树看不见"谁在持有槽位"（2026-12-02 因此误判 RvvRnA/B 绕过闸门）。
LOG=${DC_SLOT_LOG:-$QY_DC_SLOT_LOG}
AGENT=${1:?usage: dc_run.sh <agent> [--slots N] [--timeout SEC] -- <cmd...>}; shift
SLOTS=${DC_SLOTS:-2}; TIMEOUT=${DC_TIMEOUT:-7200}; STALE_MIN=${DC_STALE_MIN:-15}
# 等槽位轮询间隔（秒）。抽成变量只为一件事：让 utils/dc_gate_selftest.sh 能在秒级
# 跑完三条回归（默认 20 s 不变，生产行为与改动前一致）。
POLL=${DC_POLL_SEC:-20}
while [ $# -gt 0 ]; do
  case "$1" in
    --slots) SLOTS=$2; shift 2;;
    --timeout) TIMEOUT=$2; shift 2;;
    --) shift; break;;
    *) break;;
  esac
done
[ $# -gt 0 ] || { echo "no command" >&2; exit 2; }
mkdir -p "$SLOT_ROOT" "$(dirname "$LOG")"
logit(){ printf '%s\t%s\t%s\n' "$(date -Iseconds)" "$AGENT" "$*" >> "$LOG"; }
# 属主 pid = **本脚本主 shell 的 $$**（不是 `${BASHPID}`）。为什么：`slot=$(acquire)`
# 让 acquire 在**命令替换子 shell** 里跑 ⇒ 那里的 BASHPID 是子 shell 自己，acquire
# 一返回就退出 ⇒ info 里的 pid 永远是死的，任何 agent 下一轮都判 `dead_owner=1` 立刻
# steal（2026-11-29 实测：MMUio 的槽位 8 s 后被 FegpEval 抢走）。`$$` 在子 shell 里
# 仍是主 shell 的 pid，与作业同寿命。
OWNER_PID=$$
# 属主存活 = pid 可信号 **或** 还有直接子进程（`kill -9` 属主后子进程会被 init 收养，
# 这一项只是兜住「pid 刚死、子进程尚未被收割」的窗口；真正的作业存活靠 pid 本身）。
owner_alive(){
  local p=$1
  [ -n "$p" ] || return 1
  case $p in ''|*[!0-9]*) return 1 ;; esac        # info 损坏 ⇒ 视为死，可回收
  # 先 `ps -p`（跨用户也可见）；`kill -0` 在别人的进程上返回 EPERM，会把「活着」
  # 误判成「死了」——池若被多用户共用就会互抢。
  ps -p "$p" >/dev/null 2>&1 && return 0
  kill -0 "$p" 2>/dev/null && return 0
  pgrep -P "$p" >/dev/null 2>&1 && return 0
  return 1
}
acquire(){
  local start=$(date +%s) i d info owner pid ts mtime age_sec
  while :; do
    for i in $(seq 1 "$SLOTS"); do
      d="$SLOT_ROOT/slot-$i"
      if mkdir "$d" 2>/dev/null; then
        printf '%s\n%s\n%s\n' "$AGENT" "$OWNER_PID" "$(date -Iseconds)" > "$d/info"
        echo "$i"; logit "ACQUIRE slot=$i pid=$OWNER_PID"; return 0
      fi
      info="$d/info"
      if [ -f "$info" ]; then
        owner=$(sed -n 1p "$info" 2>/dev/null); pid=$(sed -n 2p "$info" 2>/dev/null); ts=$(sed -n 3p "$info" 2>/dev/null)
        # 心跳判活：运行期每 30 s touch info（见下方 heartbeat），故此处的 mtime 是
        # 「属主还在动」的证据；pid 判活是「属主还在」的证据，两者独立。
        mtime=$(stat -c %Y "$info" 2>/dev/null || echo 0)
        age_sec=$(( $(date +%s) - mtime ))
        # 回收条件（两条都只在**确证无人持有**时成立）：
        #   ① 属主 pid（+ 直接子进程）都没了 ⇒ 立即回收（僵尸/被杀属主不能白占槽位）；
        #   ② 心跳停了 STALE_MIN 分钟以上 ⇒ 兜底（属主活着但心跳/闸门卡死的情形）。
        dead_owner=0
        owner_alive "$pid" || dead_owner=1
        # ⚠️ 跨 namespace 的 pid 在 `ps -p` 里**永远不可见**（本机 pid 是 1e9 量级，
        # 各 agent 在独立 pid ns 里）⇒ 单看 pid 判死会把**活属主**踢掉（2026-12-02：
        # I178 被 RvvRnA 以 age=3s 抢走，两者都还在跑 ⇒ 3 个 DC 并行超发）。
        # 因此 pid 判死必须**叠加心跳陈旧**才允许回收；心跳每 30 s touch，活属主 age≤~30 s。
        DEAD_GRACE=${DC_DEAD_GRACE:-120}
        if { [ "$dead_owner" = 1 ] && [ "$age_sec" -ge "$DEAD_GRACE" ]; } ||
           [ "$age_sec" -gt $(( STALE_MIN * 60 )) ]; then
          logit "STEAL slot=$i owner=$owner pid=$pid age=${age_sec}s dead=$dead_owner"
          mv "$d" "$d.stale.$(date +%s)" 2>/dev/null
          if mkdir "$d" 2>/dev/null; then
            printf '%s\n%s\n%s\n' "$AGENT" "$OWNER_PID" "$(date -Iseconds)" > "$d/info"
            echo "$i"; logit "ACQUIRE slot=$i pid=$OWNER_PID (after steal)"; return 0
          fi
        fi
      fi
    done
    [ $(( $(date +%s) - start )) -gt "$TIMEOUT" ] && { echo "dc_run: timeout waiting slot" >&2; logit TIMEOUT; return 1; }
    sleep "$POLL"
  done
}
slot=$(acquire) || exit 3
d="$SLOT_ROOT/slot-$slot"
# 心跳：每 30 s touch 一次 info（mtime 是 ② 的判据）。**属主没了就自己退出**——
# 否则 `kill -9` 属主后会留下一个永不停歇的孤儿心跳，把 info 的 mtime 一直刷新，
# 使「心跳停了 N 分钟」的兜底永远不成立（槽位泄漏）。`$$` = dc_run 主 shell。
( while kill -0 "$OWNER_PID" 2>/dev/null; do touch "$d/info" 2>/dev/null || exit 0; sleep 30; done ) &
HB=$!
cleanup(){ kill "$HB" 2>/dev/null; mv "$d" "$d.done.$(date +%s)" 2>/dev/null; }
trap cleanup EXIT
logit "RUN slot=$slot cmd=$*"
# I-504：把"已持槽"告诉 dc_synth.sh，避免嵌套再取槽（dc_synth 自带闸门）
# 子命令继承本次闸门的 agent 标签：dc_synth.sh 现要求非空 AGENT_TAG（空即 REFUSE），
# 否则 `dc_run.sh <Agent> -- bash utils/dc_synth.sh ...` 这条规范调用会自相矛盾。
DC_SLOT_HELD=1 DC_SLOT_ID="$slot" AGENT_TAG="${AGENT_TAG:-$AGENT}" "$@"
rc=$?
logit "DONE slot=$slot rc=$rc"
exit $rc
