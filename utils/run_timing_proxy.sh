#!/usr/bin/env bash
# run_timing_proxy.sh — TIMING / 默认配置的 1-iter CoreMark 快代理。
#
# 为什么：完整 asm10 i10 一次要 1.3M 拍（验证回路 8–15 min）；1-iter ELF
#   （testbenchs/coremark-asm10/coremark-1.elf，由 coremark-10.elf 改
#   seed4_volatile=1 / tohost 立即数=2 得到，CRC golden 0xe714）只需 ~152k 拍，
#   构建指纹不变时全程 ~40 s，用于 RTL 改动的快速筛选；候选通过后再跑全量
#   utils/run_coremark.sh --iters 10 作为交付判据。
#
# 用法:
#   bash utils/run_timing_proxy.sh                 # default + TIMING 都跑
#   bash utils/run_timing_proxy.sh --timing        # 只 TIMING
#   bash utils/run_timing_proxy.sh --default       # 只 default
#   bash utils/run_timing_proxy.sh --elf PATH      # 换代理 ELF（--iters 仍为 1）
#
# 退出码：0 = 每个配置 crc_ok=true；1 = 任一失败；2 = 用法/环境。
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)

MODE=both
ELF="$ROOT/testbenchs/coremark-asm10/coremark-1.elf"
OUT_BASE=${PROXY_OUT:-/tmp/OpenPif/proxy}
while [ $# -gt 0 ]; do
  case "$1" in
    --timing)  MODE=timing; shift ;;
    --default) MODE=default; shift ;;
    --both)    MODE=both; shift ;;
    --elf)     ELF=$2; shift 2 ;;
    --out)     OUT_BASE=$2; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -f "$ELF" ] || { echo "proxy ELF not found: $ELF" >&2; exit 2; }

run_one() {
  local cfg=$1 defs=$2 out="$OUT_BASE/$1"
  mkdir -p "$out"
  # QY_TMP 固定到代理目录：同一 RTL 指纹的 core_sim 由 run_core_rtl.sh 的
  # 内容寻址缓存直接复用，只重建 RTL 有改动的那次。
  if ! QY_RTL_DEFINES="$defs" QY_TMP="$out/tmp" CORE_MARK_OUT="$out" \
       bash "$ROOT/utils/run_coremark.sh" --dut rtl --iters 1 --allow-dirty \
       --elf "$ELF" > "$out/run.log" 2>&1; then
    echo "FAIL $cfg (see $out/run.log)" >&2
    return 1
  fi
  python3 - "$out/coremark.json" "$cfg" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
print("| %s | %d | %.4f | %s | %.1fs |" % (
    sys.argv[2], int(j["cycles"]), float(j["ipc"]),
    "ok" if j.get("crc_ok") else "BAD", float(j.get("wall_time_s") or 0)))
PY
}

fail=0
echo "| cfg | cycles | ipc | crc | wall |"
echo "|---|---:|---:|---|---:|"
if [ "$MODE" = both ] || [ "$MODE" = default ]; then
  run_one default "" || fail=1
fi
if [ "$MODE" = both ] || [ "$MODE" = timing ]; then
  run_one timing "-DOPENPIF_CFG_TIMING" || fail=1
fi
exit $fail
