#!/usr/bin/env bash
# l2_evict_bd 运行：本机 Verilator 跑 official TB（同 set 18 路 + 混合读写）
# 用法: bash verification/testcases/directed/l2_evict_bd/run.sh
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
cd "$root" || exit 2
bash "$here/build.sh" || exit 2
args=$(cat "$here/args.txt" 2>/dev/null || true)
exec bash utils/run_directed_case.sh --elf "$here/l2_evict_bd.elf" --case l2_evict_bd \
     --plusarg "$args" --max-cycles 800000
