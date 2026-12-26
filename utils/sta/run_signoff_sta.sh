#!/usr/bin/env bash
# =============================================================================
# run_signoff_sta.sh — 在 远端节点 上用 PrimeTime 验证签核 SDC
#
# 作用：把「签核 SDC + 最大可得网表 + N6 corner 库」送到 远端节点，按 corner 各起一个
#       bsub 作业跑 `pt_signoff_check.tcl`，再取回 report/<corner>/ 全套报告。
#       只证明 SDC **可被工具接受**（check_timing/report_exceptions 干净），不要求收敛。
#
# 用法：
#   bash utils/sta/run_signoff_sta.sh [--netlist <v>] [--top <T>] [--corners "tt ss ff"]
#                                     [--sdc <signoff.sdc>] [--adapt 0|1]
#                                     [--mem 16000] [--n 4] [--no-wait]
#   --sdc 缺省 designs/sdc/openpif_core_signoff_0p4.sdc（远端落地名固定为
#         constraints/openpif_core_signoff_0p4.sdc，PT 脚本按该名 source）。
#   --adapt 缺省 1：给非 core_top 契约的块网表（l2）补端口预算；**core_top 网表必须 --adapt 0**。
# 缺省网表 = 手头最大的已映射网表 designs/openpif/synth/mc_mc16/blk_l2_l2_top_mc16/netlist/openpif_l2_top.syn.v
# （该目录是 DC 产物区；裸名 --out 已由 utils/paths.sh::qy_path 统一落到 temp/dc/，不再写树根）
# （全核网表不可得：SC-1-10 全核综合至今未出网表；缺口与补齐命令见报告 §6.3）
#
# 产物：reports/experiment/signoff_sta/<stamp>/<corner>/{check_timing,clock_groups,
#       exceptions,qor,timing_max,timing_min,drc,summary.tsv,pt.log}
# =============================================================================
set -uo pipefail
SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SRC")/../.." && pwd)
[ -f "$ROOT/config/eda_tools.sh" ] && . "$ROOT/config/eda_tools.sh"

HOST=${STA_HOST:-${EDA_NODE:-远端节点}}
QUEUE=${QUEUE:-rhel8}
MEM=${MEM:-16000}
N=${N:-4}
NETLIST="designs/openpif/synth/mc_mc16/blk_l2_l2_top_mc16/netlist/openpif_l2_top.syn.v"
TOP=openpif_l2_top
CORNERS="tt ss ff"
# 签核 SDC 的唯一实现位置（仓库里没有 constraints/ 目录；旧默认 $ROOT/constraints/... 恒 rsync 失败）
SDC_FILE=${SDC_FILE:-designs/sdc/openpif_core_signoff_0p4.sdc}
# 适配层只对**非** core_top 契约的块网表（l2）有意义；core_top 网表必须关掉（ADAPT=0）
ADAPT=${SDC_ADAPT:-1}
WAIT=1
while [ $# -gt 0 ]; do
  case "$1" in
    --netlist) NETLIST=$2; shift 2 ;;
    --top)     TOP=$2; shift 2 ;;
    --corners) CORNERS=$2; shift 2 ;;
    --sdc)     SDC_FILE=$2; shift 2 ;;
    --adapt)   ADAPT=$2; shift 2 ;;
    --mem)     MEM=$2; shift 2 ;;
    --n)       N=$2; shift 2 ;;
    --no-wait) WAIT=0; shift ;;
    -h|--help) sed -n '2,20p' "$SRC"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

STAMP=$(date +%Y%m%dT%H%M%S)
TAG="signoffsdc_sta_${STAMP}_$$"
RHM=$(ssh "$HOST" 'echo $HOME' 2>/dev/null)
[ -n "$RHM" ] || { echo "[sta] cannot resolve remote HOME" >&2; exit 3; }
RD="$RHM/Thead/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/jobs/$TAG"
LOCAL="$ROOT/reports/experiment/signoff_sta/$STAMP"
mkdir -p "$LOCAL"

echo "[sta] host=$HOST queue=$QUEUE top=$TOP corners=[$CORNERS]"
echo "[sta] netlist=$NETLIST"
echo "[sta] remote=$RD local=$LOCAL"

# ---- 1) 建远端目录并上传 ------------------------------------------------
_mk=""
for c in $CORNERS; do _mk="$_mk \"$RD/report/$c\""; done
ssh "$HOST" "mkdir -p \"$RD/report\" \"$RD/netlist\" \"$RD/constraints\" \"$RD/corners\" \"$RD/run\" $_mk" || {
  echo "[sta] ssh/mkdir failed" >&2; exit 3; }

case "$NETLIST" in /*) _nl=$NETLIST ;; *) _nl="$ROOT/$NETLIST" ;; esac
[ -f "$_nl" ] || { echo "[sta] netlist not found: $_nl" >&2; exit 3; }
rsync -a "$_nl" "$HOST:$RD/netlist/" || exit 3
case "$SDC_FILE" in /*) _sdc=$SDC_FILE ;; *) _sdc="$ROOT/$SDC_FILE" ;; esac
[ -f "$_sdc" ] || { echo "[sta] signoff SDC not found: $_sdc" >&2; exit 3; }
# P0-3 签核 provenance：记录 canonical SDC 路径 + 完整 SHA-256 + netlist SHA-256，并在提交 PT
# 前校验远端副本哈希与本地一致（远端 rename 成固定 constraints/ 名，必须有哈希证明是同一份）。
_nl_rel=$(realpath -m --relative-to="$ROOT" "$_nl" 2>/dev/null || echo "$_nl")
case "$_nl_rel" in ..|../*|/*) _nl_rel=$_nl ;; esac
_sdc_rel=$(realpath -m --relative-to="$ROOT" "$_sdc" 2>/dev/null || echo "$_sdc")
case "$_sdc_rel" in ..|../*|/*) _sdc_rel=$_sdc ;; esac
_sdc_sha=$(sha256sum "$_sdc" | awk '{print $1}')
_nl_sha=$(sha256sum "$_nl" | awk '{print $1}')
rsync -a "$_sdc" "$HOST:$RD/constraints/openpif_core_signoff_0p4.sdc" || exit 3
_rsdc_sha=$(ssh "$HOST" "sha256sum '$RD/constraints/openpif_core_signoff_0p4.sdc' 2>/dev/null | awk '{print \$1}'" 2>/dev/null || true)
if [ "$_rsdc_sha" != "$_sdc_sha" ]; then
  echo "[sta] remote SDC sha mismatch: local=$_sdc_sha remote=${_rsdc_sha:-<missing>}" >&2
  exit 3
fi
rsync -a "$ROOT/utils/sta/n6_corners.tcl"        "$HOST:$RD/corners/" || exit 3
rsync -a "$ROOT/utils/sta/pt_signoff_check.tcl"  "$HOST:$RD/" || exit 3
rsync -a "$ROOT/utils/sta/adapt_l2_ports.tcl"    "$HOST:$RD/" || exit 3
rsync -a "$ROOT/utils/sta/pt_read_sdc_check.tcl" "$HOST:$RD/" || exit 3
python3 - "$LOCAL/provenance.json" "$TOP" "$NETLIST" "$_nl_rel" "$_nl_sha" \
         "$_sdc_rel" "$_sdc_sha" "constraints/openpif_core_signoff_0p4.sdc" \
         "$CORNERS" "$HOST" "$ADAPT" <<'PY'
import json, sys, time
(out, top, netlist, nl_rel, nl_sha, sdc_rel, sdc_sha,
 remote_sdc, corners, host, adapt) = sys.argv[1:12]
json.dump({
    "script": "utils/sta/run_signoff_sta.sh",
    "top": top,
    "netlist": netlist,
    "netlist_relative": nl_rel,
    "netlist_sha256": nl_sha,
    "sdc_file": sdc_rel,
    "sdc_sha256": sdc_sha,
    "sdc_remote": remote_sdc,
    "sdc_remote_sha256_verified": True,
    "corners": corners.split(),
    "host": host,
    "adapt": adapt,
    "pt_version": "V-2023.12-SP5",
    "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
}, open(out, "w"), indent=2)
PY
rsync -a "$LOCAL/provenance.json" "$HOST:$RD/provenance.json" || exit 3

# ---- 2) 每个 corner 一个 run_<corner>.sh（env 在生成期烘焙）--------------
for c in $CORNERS; do
  cat > "$LOCAL/run_$c.sh" <<EOF
#!/bin/bash
source /eda_tools/bashrc_sample >/dev/null 2>&1
module load prime/V-2023.12-SP5 >/dev/null 2>&1
export SDC_CORNER=$c
export SDC_TOP=$TOP
export SDC_NETLIST=netlist/$(basename "$NETLIST")
export SDC_ADAPT='$ADAPT'
export SDC_LOAD=${SDC_LOAD:-source}
export SDC_WRITE_PLAIN=${SDC_WRITE_PLAIN:-1}
export SDC_READ_SDC_CHECK=${SDC_READ_SDC_CHECK:-1}
cd "$RD" || exit 9
echo "PT_PROVENANCE top=$TOP sdc=$_sdc_rel sdc_sha256=$_sdc_sha netlist=$_nl_rel netlist_sha256=$_nl_sha corner=$c" > report/$c/pt.log
pt_shell -f pt_signoff_check.tcl >> report/$c/pt.log 2>&1
rc1=\$?
echo "PT_EXIT=\$rc1" >> report/$c/pt.log
if [ "\$SDC_READ_SDC_CHECK" = "1" ]; then
  install -m 644 designs/sdc/openpif_core_signoff_0p4.plain.sdc report/$c/ 2>/dev/null || true
  pt_shell -f pt_read_sdc_check.tcl > report/$c/pt_read_sdc.log 2>&1
  echo "PT2_EXIT=\$?" >> report/$c/pt_read_sdc.log
fi
EOF
  rsync -a "$LOCAL/run_$c.sh" "$HOST:$RD/run/run_$c.sh" || exit 3
done

# ---- 3) 提交 bsub --------------------------------------------------------
: > "$LOCAL/jobs.txt"
for c in $CORNERS; do
  jid=$(ssh "$HOST" "chmod +x \"$RD/run/run_$c.sh\"; source /eda_tools/bashrc_sample >/dev/null 2>&1; bsub -q $QUEUE -n $N -R 'span[hosts=1]' -R 'rusage[mem=$MEM]' -R 'order[r15s]' -cwd \"$RD\" -J sta_${c}_${STAMP} -o "$RD/report/$c/lsf.out" -e "$RD/report/$c/lsf.err" ./run/run_$c.sh" 2>&1 |
        sed -n 's/Job <\([0-9]*\)>.*/\1/p')
  if [ -z "$jid" ]; then echo "[sta] bsub failed for $c" >&2; exit 4; fi
  echo -e "$c\t$jid" | tee -a "$LOCAL/jobs.txt"
done

# ---- 4) 等作业结束并取报告 ----------------------------------------------
if [ "$WAIT" = "1" ]; then
  n_corners=$(echo $CORNERS | wc -w)
  for i in $(seq 1 ${STA_WAIT_POLLS:-480}); do   # 4 h 上限（30 s/轮）；全核 1.6M cells 的 PT 单 corner 可 >1 h
    done_n=0
    for c in $CORNERS; do
      if ssh "$HOST" "grep -q PT_EXIT \"$RD/report/$c/pt.log\" 2>/dev/null"; then
        done_n=$((done_n+1))
      fi
    done
    echo "[sta] progress $done_n/$n_corners corners done (poll $i)"
    [ "$done_n" -eq "$n_corners" ] && break
    sleep 30
  done
fi

rsync -a "$HOST:$RD/report/" "$LOCAL/" || { echo "[sta] fetch failed" >&2; exit 5; }
echo "[sta] reports -> $LOCAL"
for c in $CORNERS; do
  [ -f "$LOCAL/$c/summary.tsv" ] && { echo "== $c"; cat "$LOCAL/$c/summary.tsv"; }
done
