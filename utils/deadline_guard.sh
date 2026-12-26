#!/usr/bin/env bash
# deadline_guard.sh — 在 DC 长作业的本地看门狗 DEADLINE 之前，只停「本地驱动」保远端作业
#
# 背景：`utils/dc_synth.sh` 的 DEADLINE 到点会 `bkill` 远端 LSF 作业，长 mapping 常被误杀。
# 本脚本等到 `--at HH:MM` 后，只 kill 本机 `dc_synth.sh` 进程；远端 bsub 作业继续跑，
# 事后手工 `rsync` 拉 `netlist/`+`report/` 收口。
#
# 用法: bash utils/deadline_guard.sh --at 1850 [--pattern 'dc_synth.sh --stage compile'] [--log logs/synth/deadline-guard.log]
#       --at 用 4 位 HHMM（同日）；到点只记录并退出，不 kill 任何远端作业。
set -uo pipefail
AT=1850; PAT='dc_synth.sh --stage compile'; LOG=logs/synth/deadline-guard.log
while [ $# -gt 0 ]; do
  case "$1" in
    --at) AT=$2; shift 2 ;;
    --pattern) PAT=$2; shift 2 ;;
    --log) LOG=$2; shift 2 ;;
    *) echo "usage: $0 [--at HHMM] [--pattern P] [--log F]" >&2; exit 2 ;;
  esac
done
mkdir -p "$(dirname "$LOG")"
# 用 epoch 比较（HHMM 数字比较跨午夜会失效）：目标 = 今天 HH:MM，若已过则明天。
target_ts=$(date -d "$(date +%Y-%m-%d) ${AT:0:2}:${AT:2:2}" +%s)
now_ts=$(date +%s)
[ "$now_ts" -ge "$target_ts" ] && target_ts=$(date -d "@$((target_ts+86400))" +%s)
while [ "$(date +%s)" -lt "$target_ts" ]; do sleep 60; done
p=$(pgrep -f -- "$PAT" | awk -v me="$$" '$1!=me' | head -1)
{
  echo "[$(date '+%F %H:%M:%S')] guard fired (at=$AT)"
  if [ -n "$p" ]; then
    kill "$p" && echo "  killed local driver pid=$p ($PAT)"
  else
    echo "  no local driver matched; nothing to kill"
  fi
  if pgrep -f -- "$PAT" | awk -v me="$$" '$1!=me' | grep -q .; then
    echo "  WARN: local driver still present after kill (check manually)"
  else
    echo "  local driver gone (verified by pgrep)"
  fi
  echo "  remote jobs (verify still RUN):"
  ssh -o BatchMode=yes -o ConnectTimeout=10 远端节点 \
    "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -w 2>/dev/null | awk 'NR==1||/openpif_/' " 2>/dev/null || echo "  (ssh failed)"
} >> "$LOG" 2>&1
exit 0
