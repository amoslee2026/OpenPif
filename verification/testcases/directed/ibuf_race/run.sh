#!/usr/bin/env bash
# run.sh — 一键入口（等价 `bash utils/phase_stress.sh --matrix`），参数原样透传。
#   bash verification/testcases/directed/ibuf_race/run.sh
#   bash verification/testcases/directed/ibuf_race/run.sh --lat 1,2 --idle 0,7 --reps 2
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
exec bash "$here/../../../../utils/phase_stress.sh" --matrix "$@"
