#!/usr/bin/env bash
# run.sh -- run one LLM-variant CoreMark-PRO ELF on the OPENPIF RTL and print
# the numbers used in reports/experiment/cmp-llm-20261204.md.
#
#   bash testbenchs/coremark-pro-llm/run.sh <variant> <workload> [cap]
#     variant  = o2 | o3 | asm
#     workload = sha | lin | par | suite | mb
#
# Cycle counts are deterministic for a given RTL fingerprint, so runs may share
# the box with other sims (QY_SIM_CLASS=func).  The score formula below is the
# exploratory caliber: workload-iterations/s at 2.5 GHz -- NOT an EEMBC score.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
ROOT=$(cd "$HERE/../../" && pwd)
VAR=${1:?variant o2|o3|asm}
WL=${2:?workload sha|lin|par|suite|mb}
B="$HERE/build-$VAR"

case "$WL" in
  sha)   ELF=$B/sha-perf.elf; CAP=${3:-40000000} ;;
  lin)   ELF=$B/lin-perf.elf; CAP=${3:-200000000} ;;
  par)   ELF=$B/par-perf.elf; CAP=${3:-300000000} ;;
  suite) ELF=$B/coremark-pro.elf; CAP=${3:-500000000} ;;
  mb)    ELF=$B/mb-sha.elf;   CAP=${3:-4000000} ;;
  *) echo "unknown workload $WL" >&2; exit 2 ;;
esac

[ -f "$ELF" ] || { echo "missing $ELF (run build.sh $VAR first)" >&2; exit 2; }
export QY_SIM_CLASS=${QY_SIM_CLASS:-func}
export WBS_LOG_ID=${WBS_LOG_ID:-cmp-llm-$VAR-$WL}
bash "$ROOT/testbenchs/coremark-pro/port/run_workload.sh" rtl "$ELF" "$CAP"
