#!/usr/bin/env bash
# run_golden_check.sh — RTL ↔ ISS golden 对拍（首个分歧点定位）
#
# 口径
#   ISS `--trace-stream` 的 R 记录（逐退休）：pc/inst/rd 全比；写回值比"非计数器
#   派生"的那些（ISS 把 mcycle 当指令数，RTL 是真周期）。S 记录（逐 store）：
#   地址/宽度/数据逐条比，store 在**提交**时比较 ⇒ 写路径的数据错误不必等消费者
#   再读回来就能抓到。
#   传输格式与 taint 规则见 verification/tb/core/iss_gold.py 头注释；TB 侧判据见
#   tb_openpif_core.sv 的 `+gold` / `+sgold` 段。
#
# 用法
#   bash utils/run_golden_check.sh <elf> [max-cycles] [--log-dir DIR] [--no-run]
#     --no-run   只生成 golden（ISS + 转换），不跑 RTL
#
# 产物（默认 logs/golden/<elf-basename>/）
#   iss.stream  iss.gold  iss.sgold  result.json  sim.log
# 退出码 0 = RTL 跑完且对拍无分歧；1 = 有分歧/构建失败；2 = 用法错误。
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
. utils/paths.sh 2>/dev/null || true

ELF=""
MAXC=200000000
LOGDIR=""
NO_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --log-dir) LOGDIR=$2; shift 2 ;;
    --no-run)  NO_RUN=1; shift ;;
    -h|--help) sed -n '2,25p' "$SELF" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) if [ -z "$ELF" ]; then ELF=$1; else MAXC=$1; fi; shift ;;
  esac
done
[ -n "$ELF" ] || { echo "usage: run_golden_check.sh <elf> [max-cycles]" >&2; exit 2; }
[ -f "$ELF" ] || { echo "ELF not found: $ELF" >&2; exit 2; }
ELF=$(realpath "$ELF")
[ -n "$LOGDIR" ] || LOGDIR="$ROOT/logs/golden/$(basename "$ELF" .elf)"
mkdir -p "$LOGDIR"

# ---- 1) ISS 轨迹流 ---------------------------------------------------------
ISS="$ROOT/temp/golden-iss"
if [ ! -x "$ISS" ]; then
  ( cd "$ROOT/models/model_v2" && go build -o "$ISS" ./cmd/iss ) || exit 1
fi
if [ ! -s "$LOGDIR/iss.stream" ] || [ "$LOGDIR/iss.stream" -ot "$ELF" ]; then
  echo "[golden] ISS --trace-stream -> $LOGDIR/iss.stream" >&2
  "$ISS" --elf "$ELF" --uart --max-inst "$MAXC" --trace-stream \
      > "$LOGDIR/iss.json" 2> "$LOGDIR/iss.stream" || true
fi

# ---- 2) golden 转换 --------------------------------------------------------
python3 "$ROOT/verification/tb/core/iss_gold.py" retire "$LOGDIR/iss.stream" "$LOGDIR/iss.gold"  || exit 1
python3 "$ROOT/verification/tb/core/iss_gold.py" store  "$LOGDIR/iss.stream" "$LOGDIR/iss.sgold" || exit 1
[ "$NO_RUN" -eq 1 ] && { echo "[golden] golden only -> $LOGDIR" >&2; exit 0; }

# ---- 3) RTL run ------------------------------------------------------------
FILES="$(find "$ROOT/rtl" -name '*_pkg.sv' | sort) $(find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort)"
# shellcheck disable=SC2086
bash "$ROOT/utils/run_core_rtl.sh" --elf "$ELF" \
  --dut-src "$ROOT/verification/tb/core/openpif_core_dut_rtl.sv" --rtl-extra "$FILES" \
  --max-cycles "$MAXC" --no-trace --threads "${QY_GOLD_THREADS:-8}" \
  --plusarg +no_shadow_prf \
  --plusarg "+gold=$LOGDIR/iss.gold" --plusarg "+sgold=$LOGDIR/iss.sgold" \
  --log-dir "$LOGDIR"
