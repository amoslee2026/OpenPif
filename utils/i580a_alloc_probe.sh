#!/usr/bin/env bash
# i580a_alloc_probe.sh — I-580a 门禁量的**一键重证**：跑一遍 CoreMark 并打印四行表
#
# 门禁量：`alloc_without_matching_rsv == 0`
#   = 每一次 LQ/SQ 落位都必须在**落位那一拍**有"我的"活预留（`(idx, tag)` 同时相符）。
#   非零即"某个 uop 用了它没资格用的 LSQ 项"（同槽两属主的定义）。
#   比已退役的 `classB` 强：classB 用**上一拍**的预留位图比较，而"建立预留 → 下一拍
#   落位"是正常的相邻两拍 ⇒ 会误计（I-577 实测：修正采样点后 classA/classB 全为 0）。
#
# 用法
#   bash utils/i580a_alloc_probe.sh                 # i10（判据口径）
#   bash utils/i580a_alloc_probe.sh --iters 1       # 冒烟（~2 min）
#   bash utils/i580a_alloc_probe.sh --rtl-dir DIR   # 对另一棵树取证
#
# 退出码 0 = 门禁量 == 0 且 crc ok；1 = 门禁不过；2 = 用法/环境。
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 2
ITERS=10
RTLDIR=rtl
while [ $# -gt 0 ]; do
  case "$1" in
    --iters)   ITERS=$2; shift 2 ;;
    --rtl-dir) RTLDIR=$2; shift 2 ;;
    -h|--help) sed -n '2,/^set -uo/{/^set -uo/d;p}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
OUT=${I580A_OUT:-$ROOT/logs/perf/rtl/i580a/$(date +%Y%m%dT%H%M%S)}
mkdir -p "$OUT"
echo "[i580a] iters=$ITERS rtl=$RTLDIR out=$OUT"
if ! CORE_MARK_OUT="$OUT" bash "$ROOT/utils/run_coremark.sh" --dut rtl --iters "$ITERS" \
       --rtl-dir "$RTLDIR" >"$OUT/probe.run.log" 2>&1; then
  echo "[i580a] REFUSE: CoreMark 未 pass（见 $OUT/probe.run.log）" >&2
  tail -5 "$OUT/probe.run.log" >&2
  exit 1
fi
SIM=$OUT/run/sim.log
JSON=$OUT/coremark.json
gline() { grep -E "$1" "$SIM" 2>/dev/null | tail -1; }
A=$(gline '\[I-580a SUMMARY\] alloc_without_matching_rsv')
B=$(gline '\[I-580a SUMMARY\] classA')
C=$(gline '\[I-577 SUMMARY\] lsx_alloc')
CRC=$(python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
print("cycles=%s crc=%s ok=%s score=%s" % (d.get("cycles"), d.get("crc"), d.get("crc_ok"), d.get("score")))' "$JSON" 2>/dev/null)
echo "----------------------------------------------------------------------"
echo "[1] LSU 落位事件（含死代）    : ${C:-（无）}"
echo "[2] 门禁量 alloc_without...   : ${A:-（无）}"
echo "[3] classA（信息量）          : ${B:-（无）}"
echo "[4] CoreMark                   : ${CRC:-（无）}"
echo "----------------------------------------------------------------------"
bad=0
case "$A" in *"alloc_without_matching_rsv=0 "*) ;; *) bad=1 ;; esac
case "$CRC" in *"ok=True"*) ;; *) bad=1 ;; esac
if [ "$bad" -eq 0 ]; then
  echo "[i580a] PASS（alloc_without_matching_rsv == 0 且 crc ok）"
  exit 0
fi
echo "[i580a] FAIL（见上表）" >&2
exit 1
