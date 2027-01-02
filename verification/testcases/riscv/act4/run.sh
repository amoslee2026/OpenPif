#!/bin/bash
# SC-1-04 evidence runner: ACT4 compliance of the OPENPIF functional model.
#
# Produces logs/act/latest/summary.json with the SC-1-04 aggregates
# (.rv64i_m.match, .sv39_in_scope.match) plus a per-suite inventory of
# ISA-BUG / ISS-GAP / CFG-MISMATCH.
#
# Steps:
#   1. If no ACT4 ELFs are cached (logs/act/work/act-elfs), generate them with
#      utils/act_generate.sh inside the ACT4 container (needs podman + the
#      act4 image).  Set ACT_GENERATE=0 to skip and use the riscv-tests fallback.
#   2. Run every ELF on the ISS and write summary.json.
#
# Exit status is the gate status (0 iff no ISA-BUG was found).

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../" && pwd)

# --dut rtl：在真核上执行 ACT4 自检 ELF（Verilator + verification/tb/core harness）。
# 其余参数原样转发给 run_rtl.sh；不带 --dut 时保持旧的 ISS 路径。
if [ "${1:-}" = "--dut" ] && [ "${2:-}" = "rtl" ]; then
  shift 2
  exec bash "$ROOT/verification/testcases/riscv/act4/run_rtl.sh" "$@"
fi

ELF_DIR="${ACT_ELF_DIR:-$ROOT/logs/act/work/act-elfs}"

have_elf=0
if [ -d "$ELF_DIR" ]; then
  for f in "$ELF_DIR"/*.elf; do
    [ -e "$f" ] && have_elf=1 && break
  done
fi

if [ "$have_elf" -eq 0 ] && [ "${ACT_GENERATE:-1}" != "0" ]; then
  echo "[sc-1-04] no cached ACT4 ELFs; generating with utils/act_generate.sh"
  if ! bash "$ROOT/utils/act_generate.sh"; then
    echo "[sc-1-04] WARNING: ACT4 generation failed; falling back to riscv-tests" >&2
  fi
fi

exec bash "$ROOT/utils/act_run.sh"
