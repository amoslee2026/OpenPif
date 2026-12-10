#!/usr/bin/env bash
# dc_loop_watch.sh — DC compile 的「组合环体检 + 完成看护」一次性脚本
#
# 背景：DC `compile_ultra` 拆环时若遇真组合环会刷 `OPT-314` 并可能在 mapping 阶段
# AIG 断言崩溃（abx_Aig.c:927 / Error code=6，见 ledger I-62）。本脚本每 INTERVAL
# 秒检查远端 run.log：进 mapping 前只报进度；进 mapping 后 `OPT-314` 非 0 即判定
# 「环未断干净」，按 --kill 直接 bkill 并退出；作业消失或 `dc_qor.json` 落地即报结论。
#
# 用法:
#   bash utils/dc_loop_watch.sh 468930 [--interval 300] [--kill] [--host 远端节点]
#   bash utils/dc_loop_watch.sh 468930 --once        # 单次体检（人工用）
# 退出码: 0 = 完成/干净结束; 1 = 检出 OPT-314 且已 --kill; 2 = 用法错误
set -uo pipefail

JOB=${1:-}
[ -z "$JOB" ] && { echo "usage: $0 <lsf_job> [--interval S] [--kill] [--once] [--host H]" >&2; exit 2; }
shift
INTERVAL=300; KILL=0; ONCE=0; HOST=${DC_HOST:-${EDA_NODE:-远端节点}}; GRACE=2
while [ $# -gt 0 ]; do
  case "$1" in
    --interval) INTERVAL=$2; shift 2 ;;
    --kill)     KILL=1; shift ;;
    --once)     ONCE=1; shift ;;
    --host)     HOST=$2; shift 2 ;;
    *) echo "bad arg: $1" >&2; exit 2 ;;
  esac
done

RLOG='$HOME/pd/designs/openpif_synth/run/top_compile/run.log'
probe() {
  timeout 40 ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" "
    source /eda_tools/bashrc_sample >/dev/null 2>&1
    st=\$(bjobs -w $JOB 2>/dev/null | awk 'NR==2{print \$3}')
    lines=\$(wc -l < $RLOG 2>/dev/null || echo 0)
    opt=\$(grep -cE 'OPT-314' $RLOG 2>/dev/null || true)
    map=\$(grep -cE 'Beginning Mapping Optimizations|Beginning Pass 1 Mapping' $RLOG 2>/dev/null || true)
    lq=0
    first=\$(grep -nE 'Beginning Mapping Optimizations|Beginning Pass 1 Mapping' $RLOG 2>/dev/null | head -1 | cut -d: -f1)
    if [ -n \"\$first\" ]; then
      lq=\$(tail -n +\$first $RLOG 2>/dev/null | grep -E 'OPT-314' 2>/dev/null | grep -cE 'u_lsu/u_lq' 2>/dev/null || true)
    fi
    fatal=\$(grep -cE 'Fatal:|Error code=[0-9]+' $RLOG 2>/dev/null || true)
    cpu=\$(bjobs -l $JOB 2>/dev/null | grep -oE 'CPU time used is [0-9]+' | grep -oE '[0-9]+' | head -1)
    echo \"STAT=\${st:-GONE} LINES=\${lines:-0} OPT314=\${opt:-0} MAPPING=\${map:-0} LQLOOP=\${lq:-0} FATAL=\${fatal:-0} CPU=\${cpu:-0}\"
  " 2>/dev/null
}

while :; do
  line=$(probe)
  echo "[$(date +%H:%M:%S)] $line"
  case "$line" in
    *STAT=GONE*)
      # 启动宽限：bjobs 偶发尚未登记/瞬时查询失败，前 GRACE 拍不下结论
      if [ "$GRACE" -gt 0 ]; then
        echo "LOOPWATCH: job $JOB not visible yet (grace $GRACE left)"
        GRACE=$((GRACE-1))
      else
        last=$(tail -1 "${CPU_HIST:-logs/synth/.cpu-$JOB.hist}" 2>/dev/null | awk '{print $2}')
      echo "LOOPWATCH: job $JOB is gone (last CPU=${last:-n/a}); check logs/synth/latest/{dc_qor.json,summary.md} and run utils/collect_synth.sh --job $JOB"
        exit 0
      fi ;;
  esac
  opt=$(printf '%s\n' "$line" | sed -n 's/.*OPT314=\([0-9]*\).*/\1/p')
  map=$(printf '%s\n' "$line" | sed -n 's/.*MAPPING=\([0-9]*\).*/\1/p')
  lq=$(printf '%s\n' "$line" | sed -n 's/.*LQLOOP=\([0-9]*\).*/\1/p')
  # 判据按「进入 mapping 之后」且只算命中 u_lsu/u_lq 的 OPT-314：
  # 其他模块的少量无害告警不能导致 bkill（mapping 多核会重放同一告警）。
  cpu=$(printf '%s\n' "$line" | sed -n 's/.*CPU=\([0-9]*\).*/\1/p')
  # STALL：CPU time 30 min 内无增量（mapping 长相位不写 run.log，故以 CPU 为准）。
  hist="${CPU_HIST:-logs/synth/.cpu-$JOB.hist}"
  mkdir -p "$(dirname "$hist")"
  if [ -n "${cpu:-}" ] && [ "${cpu:-0}" -gt 0 ]; then
    echo "$(date +%s) $cpu" >> "$hist"
    oldest=$(awk -v now="$(date +%s)" '$1 >= now-1800 {print $1" "$2; exit}' "$hist")
    if [ -n "$oldest" ]; then
      ocpu=$(echo "$oldest" | awk '{print $2}')
      age=$(( $(date +%s) - $(echo "$oldest" | awk '{print $1}') ))
      if [ "${cpu}" -le "${ocpu:-0}" ] && [ "$age" -ge 1500 ]; then
        echo "LOOPWATCH: STALL — CPU time unchanged (${ocpu} -> ${cpu}) over >=30 min"
      fi
    fi
  fi
  fatal=$(printf '%s\n' "$line" | sed -n 's/.*FATAL=\([0-9]*\).*/\1/p')
  if [ "${fatal:-0}" -gt 0 ]; then
    echo "LOOPWATCH: ALERT — DC fatal (Fatal:/Error code) detected; inspect run.log tail (OPT-314=$opt LQLOOP=$lq)"
    [ "$KILL" = 1 ] && ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bkill $JOB" && exit 1
  fi
  # 宽告警：mapping 后任何 OPT-314 都打印（不 kill），供人工判断是否有别的环。
  if [ "${ALERT_ANY_OPT:-0}" = 1 ] && [ "${map:-0}" -gt 0 ] && [ "${opt:-0}" -gt 0 ] && [ "${lq:-0}" -eq 0 ]; then
    echo "LOOPWATCH: NOTICE — mapping 后出现 $opt 条 OPT-314（非 u_lsu/u_lq，不 kill；人工判断）"
  fi
  if [ "${lq:-0}" -gt 0 ]; then
    echo "LOOPWATCH: ALERT — mapping 后出现 $lq 条 u_lsu/u_lq 的 OPT-314（环未断干净）；累计 OPT-314=$opt"
    if [ "$KILL" = 1 ]; then
      timeout 30 ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bkill $JOB" && echo "LOOPWATCH: bkill $JOB issued"
      exit 1
    fi
  fi
  [ "$ONCE" = 1 ] && exit 0
  sleep "$INTERVAL"
done
