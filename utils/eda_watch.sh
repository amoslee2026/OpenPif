#!/usr/bin/env bash
# eda_watch.sh — EDA 作业活性看护：禁止“死等”
#
# 轮询远端 LSF 作业与日志，按「日志 mtime/size + CPU time」双指标判断是否有进展。
# 连续 N 分钟无进展（日志不变且 CPU 增长 < 1s）或超过总时限时报警；可选自动 bkill。
#
# 用法:
#   bash utils/eda_watch.sh --job 468459 --log $HOME/pd/designs/.../run_full.log
#   bash utils/eda_watch.sh --job 468459 --log <remote> --idle-min 30 --max-hours 6 --kill
#
# 退出码: 0 = 作业结束或仍在正常推进（达到 max-hours 也返回 0 并报告）；
#         1 = 判定为停滞（--kill 时已 bkill）；2 = 用法/环境错误
set -uo pipefail
HOST=${EDA_HOST:-${EDA_NODE:-远端节点}}
JOB=""
LOG=""
IDLE_MIN=${IDLE_MIN:-30}
MAX_HOURS=${MAX_HOURS:-6}
INTERVAL=${INTERVAL:-60}
KILL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --job) JOB=$2; shift 2 ;;
    --log) LOG=$2; shift 2 ;;
    --idle-min) IDLE_MIN=$2; shift 2 ;;
    --max-hours) MAX_HOURS=$2; shift 2 ;;
    --interval) INTERVAL=$2; shift 2 ;;
    --kill) KILL=1; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -n "$JOB" ] && [ -n "$LOG" ] || { echo "usage: $0 --job ID --log REMOTE_PATH [--idle-min N] [--max-hours N] [--kill]" >&2; exit 2; }

start=$(date +%s)
last_sz=""; idle=0; last_cpu=""
while :; do
  out=$(ssh "$HOST" "stat -c '%Y %s' '$LOG' 2>/dev/null; source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -o 'cpu_time stat' $JOB 2>/dev/null | tail -1" 2>/dev/null)
  sz=$(printf '%s\n' "$out" | sed -n '1s/.* //p')
  cpu=$(printf '%s\n' "$out" | sed -n '2s/ .*//p')
  stat=$(printf '%s\n' "$out" | sed -n '2s/.* //p')
  now=$(date +%s)
  elapsed=$(( (now-start)/60 ))
  # 无 bjobs 输出 = 作业已结束
  [ -z "${stat:-}" ] && { echo "[eda_watch] job $JOB finished (elapsed ${elapsed}m)"; exit 0; }
  if [ "$sz" = "$last_sz" ] && [ "$cpu" = "$last_cpu" ]; then
    idle=$(( idle + INTERVAL/60 ))
  else
    idle=0
  fi
  echo "[eda_watch] t=${elapsed}m job=$JOB stat=$stat log_sz=$sz cpu=$cpu idle=${idle}m"
  if [ "$idle" -ge "$IDLE_MIN" ]; then
    echo "[eda_watch] STALL: log and CPU unchanged for ${idle}m; log stays at $LOG" >&2
    if [ "$KILL" -eq 1 ]; then
      ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bkill $JOB" || true
      echo "[eda_watch] killed $JOB" >&2
    fi
    exit 1
  fi
  if [ "$elapsed" -ge $(( MAX_HOURS*60 )) ]; then
    echo "[eda_watch] MAX_TIME ${MAX_HOURS}h reached; job $JOB still $stat (not auto-killed without --kill idle rule)" >&2
    exit 0
  fi
  last_sz=$sz; last_cpu=$cpu
  sleep "$INTERVAL"
done
