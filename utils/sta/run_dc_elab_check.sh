#!/usr/bin/env bash
# =============================================================================
# run_dc_elab_check.sh — 在 远端节点 用 DC 对 RTL 全核做 elaborate + 签核 SDC 覆盖检查
#
# 用途：全核已映射网表不可得时，证明签核 SDC 对 core_top 的**完整端口契约**可 source
#       且 check_timing 无未约束端点（不做 compile，不产 QoR）。
# 用法：bash utils/sta/run_dc_elab_check.sh [--corner tt] [--mem 32000] [--n 8] [--no-wait]
# 产物：reports/experiment/signoff_sta_dc/<stamp>/<corner>/
# =============================================================================
set -uo pipefail
SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SRC")/../.." && pwd)
[ -f "$ROOT/config/eda_tools.sh" ] && . "$ROOT/config/eda_tools.sh"

HOST=${STA_HOST:-${EDA_NODE:-远端节点}}
QUEUE=${QUEUE:-rhel8}
MEM=${MEM:-32000}
N=${N:-8}
CORNER=${CORNER:-tt}
REUSE=${DC_SRC_REUSE:-}
WAIT=1
while [ $# -gt 0 ]; do
  case "$1" in
    --corner) CORNER=$2; shift 2 ;;
    --reuse)  REUSE=$2; shift 2 ;;   # 复用已上传的远端 src/（冻结快照），不再 rsync live rtl
    --mem)    MEM=$2; shift 2 ;;
    --n)      N=$2; shift 2 ;;
    --no-wait) WAIT=0; shift ;;
    -h|--help) sed -n '2,12p' "$SRC"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

STAMP=$(date +%Y%m%dT%H%M%S)
TAG="dc_elab_check_$STAMP"
RHM=$(ssh "$HOST" 'echo $HOME' 2>/dev/null) || exit 3
RD="$RHM/Thead/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/jobs/$TAG"
LOCAL="$ROOT/reports/experiment/signoff_sta_dc/$STAMP"
mkdir -p "$LOCAL"

echo "[dc-elab] host=$HOST corner=$CORNER remote=$RD"

ssh "$HOST" "mkdir -p \"$RD/src/rtl\" \"$RD/src/utils/synth\" \"$RD/src/logs/synth/sram_blackbox\" \"$RD/constraints\" \"$RD/corners\" \"$RD/report\" \"$RD/report/$CORNER\"" || exit 3

# 与 utils/dc_synth.sh 相同的源码视图：rtl + utils/synth + sram blackbox + filelist
if [ -n "$REUSE" ]; then
  # 冻结快照：直接服务器侧复制上次可 elaborate 的 src/（live rtl 在别人手里会变，不可重跑）
  echo "[dc-elab] reuse snapshot: $REUSE"
  ssh "$HOST" "rsync -a $REUSE/src/ \"$RD/src/\"" || exit 3
else
  rsync -a --delete --exclude 'temp/' "$ROOT/rtl/" "$HOST:$RD/src/rtl/" || exit 3
  rsync -a "$ROOT/utils/synth/" "$HOST:$RD/src/utils/synth/" || exit 3
  ssh "$HOST" "mkdir -p \"$RD/src/logs/synth/sram_blackbox\"" || exit 3
  rsync -a --delete "$ROOT/logs/synth/sram_blackbox/" "$HOST:$RD/src/logs/synth/sram_blackbox/" || exit 3
fi
rsync -a "$ROOT/synth/openpif_core_top/filelist/openpif_core_top.f" "$HOST:$RD/src/filelist.f" || exit 3
rsync -a "$ROOT/designs/sdc/openpif_core_signoff_0p4.sdc" "$HOST:$RD/constraints/" || exit 3
rsync -a "$ROOT/utils/sta/n6_corners.tcl" "$HOST:$RD/corners/" || exit 3
rsync -a "$ROOT/utils/sta/dc_core_elab_check.tcl" "$HOST:$RD/" || exit 3

cat > "$LOCAL/run.sh" <<EOF
#!/bin/bash
source /eda_tools/bashrc_sample >/dev/null 2>&1
module load coreConsultant/U-2023.06 >/dev/null 2>&1
module load dc/V-2023.12-SP5 >/dev/null 2>&1
export SDC_CORNER=$CORNER
export SDC_LEAN=${SDC_LEAN:-0}
export SNPSLMD_LICENSE_FILE="\${SNPSLMD_LICENSE_FILE:-$EDA_DC_SITE_LICENSE}"
cd "$RD" || exit 9
dc_shell -64bit -f dc_core_elab_check.tcl > report/$CORNER/dc.log 2>&1
echo "DC_EXIT=\$?" >> report/$CORNER/dc.log
EOF
rsync -a "$LOCAL/run.sh" "$HOST:$RD/run.sh" || exit 3

jid=$(ssh "$HOST" "chmod +x \"$RD/run.sh\"; source /eda_tools/bashrc_sample >/dev/null 2>&1; bsub -q $QUEUE -n $N -R 'span[hosts=1]' -R 'rusage[mem=$MEM]' -R 'order[r15s]' -cwd \"$RD\" -J dc_elab_${STAMP} -o \"$RD/report/$CORNER/lsf.out\" -e \"$RD/report/$CORNER/lsf.err\" ./run.sh" 2>&1 |
      sed -n 's/Job <\([0-9]*\)>.*/\1/p')
[ -n "$jid" ] || { echo "[dc-elab] bsub failed" >&2; exit 4; }
echo "[dc-elab] job=$jid"

if [ "$WAIT" = "1" ]; then
  mkdir -p "$LOCAL/$CORNER"
  for i in $(seq 1 240); do
    if ssh "$HOST" "grep -q DC_EXIT \"$RD/report/$CORNER/dc.log\" 2>/dev/null"; then break; fi
    echo "[dc-elab] poll $i"
    sleep 30
  done
fi

rsync -a "$HOST:$RD/report/" "$LOCAL/" || exit 5
echo "[dc-elab] reports -> $LOCAL"
[ -f "$LOCAL/$CORNER/summary.tsv" ] && cat "$LOCAL/$CORNER/summary.tsv"
true
