#!/usr/bin/env bash
# run.sh — 延迟微基准一键：build ELF → 全核 RTL 仿真（+qy_lat 探针）→ 生成 latency.json
#
# 用法（仓库根）:
#   bash verification/tb/core/lat/run.sh                      # 默认 logs/rtl_core/latency
#   bash verification/tb/core/lat/run.sh --log-dir DIR --rebuild
#
# 产物: $LOGDIR/{mb_latency.elf, qy_lat.log, latency.json, result.json, trace.log}
set -uo pipefail
cd "$(dirname "$0")/../../../../"
ROOT=$(pwd)
. "$ROOT/utils/paths.sh"
LOGDIR="$ROOT/logs/rtl_core/latency"
REBUILD=0
MAX_CYCLES=3000000
while [ $# -gt 0 ]; do
  case "$1" in
    --log-dir) LOGDIR=$2; shift 2 ;;
    --rebuild) REBUILD=1; shift ;;
    --max-cycles) MAX_CYCLES=$2; shift 2 ;;
    *) echo "run.sh: unknown arg $1" >&2; exit 2 ;;
  esac
done
mkdir -p "$LOGDIR"
ELF="$LOGDIR/mb_latency.elf"
GCC="$QY_TOOLCHAIN/bin/riscv64-unknown-elf-gcc"
[ -x "$GCC" ] || GCC=$(command -v riscv64-unknown-elf-gcc || true)
[ -x "$GCC" ] || { echo "run.sh: riscv64-unknown-elf-gcc not found" >&2; exit 2; }

"$GCC" -march=rv64ima_zicsr_zifencei -mabi=lp64 -nostdlib -nostartfiles \
       -ffreestanding -O2 -Wl,--no-relax -T "$ROOT/verification/tb/core/lat/link.ld" \
       -o "$ELF" "$ROOT/verification/tb/core/lat/mb_latency.S" || exit 1

RTL_FILES=$(python3 - <<'PY'
from pathlib import Path
fs = sorted(str(p) for p in Path('rtl').rglob('*.sv'))
def rank(s):
    if s.endswith('_pkg.sv'): return (0, s)
    if '/pkg/' in s:          return (1, s)
    return (2, s)
print(' '.join(sorted(fs, key=rank)))
PY
)
EXTRA=()
[ "$REBUILD" -eq 1 ] && EXTRA+=(--rebuild)
bash utils/run_core_rtl.sh --elf "$ELF" \
  --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$RTL_FILES" \
  --max-cycles "$MAX_CYCLES" --log-dir "$LOGDIR" \
  --plusarg "+qy_lat=$LOGDIR/qy_lat.log" "${EXTRA[@]}" || exit 1

python3 verification/tb/core/lat/analyze.py --log "$LOGDIR/qy_lat.log" --elf "$ELF" \
  --result "$LOGDIR/latency.json" > /dev/null || exit 1
echo "[lat] -> $LOGDIR/latency.json"
