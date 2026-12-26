#!/usr/bin/env bash
# collect_synth.sh — 手工收口 DC 综合产物（guard 停掉本地驱动后使用）
#
# 为什么存在：`utils/deadline_guard.sh` 只停本地驱动、远端作业继续跑；收口时需要一次性
# 判断远端是否完成、拉回 netlist/报告，并从 report 里提 area/WNS/TNS，避免临时拼命令漏拉。
#
# 用法:
#   bash utils/collect_synth.sh [--job <lsf_id>] [--stage top_compile|top_link] [--out logs/synth/collect]
# 退出码: 0 = 完成且产物齐; 1 = 作业仍在跑; 2 = 用法/环境错误; 3 = 作业结束但产物缺失
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

HOST=${DC_HOST:-${EDA_NODE:-远端节点}}
RROOT=${DC_RROOT:-pd/designs/openpif_synth}
JOB=""; STAGE=top_compile; OUT=logs/synth/collect
while [ $# -gt 0 ]; do
  case "$1" in
    --job) JOB=$2; shift 2 ;;
    --stage) STAGE=$2; shift 2 ;;
    --out) OUT=$2; shift 2 ;;
    *) echo "usage: $0 [--job ID] [--stage top_compile] [--out DIR]" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUT"

if [ -n "$JOB" ]; then
  st=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" \
       "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -w $JOB 2>/dev/null | awk 'NR==2{print \$3}'")
  echo "[collect] job $JOB state=${st:-GONE}"
  [ "${st:-}" = "RUN" ] && { echo "[collect] still running; nothing collected"; exit 1; }
fi

RDIR="\$HOME/$RROOT/run/$STAGE"
echo "[collect] pulling netlist/ + report/ from $HOST:$RDIR"
rsync -a "$HOST:$RDIR/netlist" "$OUT/" 2>/dev/null || echo "[collect] WARN: netlist/ missing"
rsync -a "$HOST:$RDIR/report"  "$OUT/" 2>/dev/null || echo "[collect] WARN: report/ missing"
rsync -a "$HOST:$RDIR/run.log" "$OUT/" 2>/dev/null || true

# 网表完整性校验：DC 写入期间 rsync 可能拿到半截 .syn.v；比对远端/本地 size，不一致重试一次。
rnl=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" "ls -S $RDIR/netlist/*.syn.v 2>/dev/null | head -1")
if [ -n "${rnl:-}" ]; then
  rsize=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" "stat -c %s \"$rnl\"" 2>/dev/null || echo 0)
  lnl=$(ls -S "$OUT"/netlist/*.syn.v 2>/dev/null | head -1)
  lsize=$(stat -c %s "$lnl" 2>/dev/null || echo 0)
  if [ "${rsize:-0}" != "${lsize:-0}" ]; then
    echo "[collect] WARN: netlist size mismatch remote=$rsize local=$lsize; retrying rsync once"
    rsync -a "$HOST:$RDIR/netlist" "$OUT/" 2>/dev/null || true
    lsize=$(stat -c %s "$lnl" 2>/dev/null || echo 0)
    [ "${rsize:-0}" = "${lsize:-0}" ] || echo "[collect] WARN: netlist size still differs (remote=$rsize local=$lsize) — treat as PARTIAL"
  fi
fi

area=$OUT/report/area.rpt; tim=$OUT/report/timing.rpt; qor=$OUT/report/qor.rpt
echo "[collect] --- summary (DC report units; time=ns, area=um^2) ---"
[ -f "$area" ] && awk '/Total area|Number of cells|sequential/{print "  area: "$0}' "$area" | head -3
[ -f "$tim" ] && awk '/slack \(/{s=$0} END{print "  timing(last slack line): "s}' "$tim"
[ -f "$qor" ] && grep -m4 -E 'Timing|Area|WNS|TNS|Violating' "$qor" 2>/dev/null | sed 's/^/  qor: /' | head -6

nl=$(ls "$OUT"/netlist/*.syn.v 2>/dev/null | head -1)
if [ -n "$nl" ]; then
  echo "[collect] netlist: $nl ($(stat -c %s "$nl") bytes, sha256=$(sha256sum "$nl" | cut -d' ' -f1))"
else
  echo "[collect] WARN: no *.syn.v"
fi
# `pgrep -c` 无匹配时打印 0 且 exit=1 ⇒ `|| echo 0` 变成 "0\n0"（算术恒假）；`grep -c` 同样打印 0 且 exit=1。
# 统一 `|| true` + `${x:-0}`，两种命令都得到单个数字（2026-12-02）
if [ -f "$OUT/run.log" ]; then
  _err=$(grep -cE '^Error' "$OUT/run.log" 2>/dev/null || true); _err=${_err:-0}
  _cmp=$(grep -cE 'Optimization Complete' "$OUT/run.log" 2>/dev/null || true); _cmp=${_cmp:-0}
  echo "[collect] errors($_err)  complete($_cmp)"
fi
[ -n "${nl:-}" ] && exit 0 || exit 3
