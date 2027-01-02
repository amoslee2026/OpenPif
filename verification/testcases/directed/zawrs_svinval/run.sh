#!/usr/bin/env bash
# zawrs_svinval 运行：本机 Verilator 跑 official TB（PLIC 模型 + require_claim 判据）
# 用法: bash verification/testcases/directed/zawrs_svinval/run.sh
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
cd "$root" || exit 2
bash "$here/build.sh" || exit 2
args=$(cat "$here/args.txt" 2>/dev/null || true)
exec bash utils/run_directed_case.sh --elf "$here/zawrs_svinval.elf" --case zawrs_svinval \
     --plusarg "$args" --max-cycles 400000
