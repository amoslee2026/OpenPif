#!/usr/bin/env bash
# l1d_block.sh — L1D 子块（openpif_l1d）独立 DC 综合入口（2026-12-17 wave）
#
# 为什么单独入口：整块 lsu:openpif_lsu 的 compile_ultra 在 3.4h 内跑不完
# （job 758683 43h 被杀、无 timing/QoR）；L1D 时序收敛先按子块综合，SRAM 阵列
# 走 blackbox 视图。脚本只提交 lsu:openpif_l1d，不提交整块 LSU。
# 约束/预算与 ip_bottomup.sh leaf 同口径：openpif_block_0p4.sdc + IN/OUT 30/40 ps
# + 2h 硬上限（DEADLINE=7200、LSF -W 02:00）；默认关闭 plateau/watchdog 误杀。
#
# 用法：
#   bash utils/synth/l1d_block.sh [--dry-run] [--out DIR] [--tag NAME] [--period NS]
#   bash utils/synth/l1d_block.sh --dry-run --out logs/synth/l1d-dry
#
# 环境：EFFORT=full|medium，SRAM_VIEW=blackbox|flop，DC_USE_VT=0|1，N/MEM 资源覆盖。
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../.." && pwd)
cd "$ROOT"

DRY=0
OUT=""
TAG=${AGENT_TAG:-L1DWave}
PERIOD=${PERIOD:-0.400}
PASSTHRU=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --out)     OUT=$2; shift 2 ;;
    --tag)     TAG=$2; shift 2 ;;
    --period)  PERIOD=$2; shift 2 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *)         PASSTHRU+=("$1"); shift ;;
  esac
done
OUT=${OUT:-logs/synth/l1d-$TAG-$(date +%Y%m%d-%H%M%S)}
export AGENT_TAG="$TAG"
export EFFORT="${EFFORT:-full}"
export SRAM_VIEW="${SRAM_VIEW:-blackbox}"
export DC_USE_VT="${DC_USE_VT:-1}"
export DC_AREA_OPT="${DC_AREA_OPT:-1}"
export N="${N:-8}"
export MEM="${MEM:-64000}"
export IN_DELAY="${IN_DELAY:-0.030}"
export OUT_DELAY="${OUT_DELAY:-0.040}"
DEADLINE=${DEADLINE:-7200}
case "$DEADLINE" in ''|*[!0-9]*) echo "[l1d] bad DEADLINE=$DEADLINE" >&2; exit 2 ;; esac
if [ "$DEADLINE" -gt 7200 ]; then
  echo "[l1d] DEADLINE clamped to 7200s (2h hard cap)" >&2
  DEADLINE=7200
fi
export DEADLINE
export DC_WALL="${DC_WALL:-02:00}"
export DC_PLATEAU_ENABLE="${DC_PLATEAU_ENABLE:-0}"
export DC_PLATEAU_KILL="${DC_PLATEAU_KILL:-0}"
export DC_WATCHDOG_KILL="${DC_WATCHDOG_KILL:-0}"
if [ -z "${DC_RROOT:-}" ] && [ -n "${EDA_RROOT_BASE:-}" ]; then
  export DC_RROOT="$EDA_RROOT_BASE/pd/designs/l1d-$TAG"
fi
[ "$DRY" = 1 ] && export DC_DRY=1

set -- --stage blocks --blocks "lsu:openpif_l1d" --period "$PERIOD" \
  --sdc utils/synth/sdc/openpif_block_0p4.sdc --out "$OUT"
[ ${#PASSTHRU[@]} -gt 0 ] && set -- "$@" "${PASSTHRU[@]}"
exec bash utils/dc_synth.sh "$@"
