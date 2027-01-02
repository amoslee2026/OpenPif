#!/bin/bash
# collect_rename.sh — 收 dc_synth 远端块结果并输出与
# reports/experiment/block-rebaseline-20261208.md §4 列定义一致的 md 行。
#
# 用法:
#   collect_rename.sh <rroot> <out-name> [选项]
#     rroot     远端节点 远端根名，如 brebase-rens / brebase-renf / brebase-fvm
#     out-name  本地子目录名（仅作标签），如 brebase-io002-rename-skip
#   选项:
#     --block-dir NAME   远端 run/ 下的块目录（默认 blk_rename_rename_top）
#     --out-root DIR     本地落盘根（默认 ${TMP_ROOT:-/tmp}/reports-tmp/brebase）
#     --tool PATH        取数脚本（默认与本脚本同目录的 brebase_report.py）
#     --tier full|skip   标注档位；skip 自动追加「降级档，较完整流程悲观 ~0.08 ns」
#     --check-only       只看远端 RC/相位，不 rsync
#
# 例:
#   collect_rename.sh brebase-rens brebase-io002-rename-skip --tier skip
#   collect_rename.sh brebase-renf brebase-io002-rename-full --tier full
#
# 不依赖任何 worktree；只依赖 ssh 远端节点 / rsync / python3。
set -u

rroot=${1:-}; name=${2:-}
if [ -z "$rroot" ] || [ -z "$name" ]; then
  sed -n '2,24p' "$0"; exit 2
fi
shift 2

BLOCK_DIR=blk_rename_rename_top
OUT_ROOT=${TMP_ROOT:-/tmp}/reports-tmp/brebase
TOOL="$(dirname "$(readlink -f "$0")")/brebase_report.py"
TIER=
CHECK_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --block-dir) BLOCK_DIR=$2; shift 2 ;;
    --out-root)  OUT_ROOT=$2; shift 2 ;;
    --tool)      TOOL=$2; shift 2 ;;
    --tier)      TIER=$2; shift 2 ;;
    --check-only) CHECK_ONLY=1; shift ;;
    -h|--help)   sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

RROOT_REMOTE=${EDA_WORKROOT:-$HOME/eda/<EDA_USER>}/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/pd/designs/$rroot/run/$BLOCK_DIR
OUT=$OUT_ROOT/$name/$BLOCK_DIR

remote_rc(){ ssh -o BatchMode=yes 远端节点 "tail -c 1200 '$RROOT_REMOTE/run.log' 2>/dev/null | grep -o '^RC=[0-9]*' | tail -1"; }
echo "[collect] rroot=$rroot block=$BLOCK_DIR"
echo "[collect] remote rc: ${RC:-$(remote_rc)}"
if [ "$CHECK_ONLY" = 1 ]; then
  ssh -o BatchMode=yes 远端节点 "gz=\$(grep -c 'LIM:' '$RROOT_REMOTE/run.log' 2>/dev/null); echo \"lim=\$gz\"; awk 'length(\$0)>0 && \$0 !~ /Processing/' '$RROOT_REMOTE/run.log' | tail -2"
  exit 0
fi

mkdir -p "$OUT/report" "$OUT/netlist" || exit 3
rsync -a "远端节点:$RROOT_REMOTE/report/" "$OUT/report/" || { echo "[collect] rsync report failed" >&2; exit 3; }
rsync -a "远端节点:$RROOT_REMOTE/netlist/" "$OUT/netlist/" 2>/dev/null
rsync -a "远端节点:$RROOT_REMOTE/run.log" "$OUT/run.log" || { echo "[collect] rsync run.log failed" >&2; exit 3; }
rsync -a "远端节点:$RROOT_REMOTE/dc.tcl" "$OUT/dc.tcl" 2>/dev/null || true

if [ ! -s "$OUT/report/timing.rpt" ]; then
  echo "[collect] NO timing.rpt yet — 远端还没跑到报告阶段（RC 未落）；稍后重跑本命令。"
  exit 4
fi

python3 "$TOOL" --runs "$OUT_ROOT/$name" --tsv "/tmp/collect_$name.tsv" --md "/tmp/collect_$name.md" >/dev/null || exit 5
echo "--- md row (§4 列定义) ---"
sed -n '/^| 块/,/^$/p' "/tmp/collect_$name.md" | head -4
echo "--- top-5 ---"
sed -n '/^### /,$p' "/tmp/collect_$name.md" | head -14
echo "--- provenance/self-check ---"
grep -m1 -o 'rtl_fp=[0-9a-f]*' "$OUT/run.log" 2>/dev/null
grep -m1 -o 'effort=[a-z]*' "$OUT/run.log" 2>/dev/null
grep -m1 -o 'defines=\[[^]]*\]' "$OUT/run.log" 2>/dev/null
grep -m1 -E '^BOUNDARY: in=' "$OUT/run.log" 2>/dev/null
grep -m1 -E '^set in_delay' "$OUT/dc.tcl" 2>/dev/null   # io=0.02 的权威证据（生成期烘焙值）
if [ "$TIER" = skip ]; then
  echo "NOTE: **降级档（DC_SKIP_IMPLSEL=1），较完整流程悲观 ~0.08 ns**（脚本自注 1.34x / WNS −0.08 / TNS ×1.53）"
fi
echo "[collect] local: $OUT   tsv=/tmp/collect_$name.tsv  md=/tmp/collect_$name.md"
