#!/usr/bin/env bash
# run.sh — IOPMP 单元 TB（openpif_iopmp_top，RISC-V IOPMP 1.0 子集）
#
# 用法：bash verification/tb/unit/iopmp/run.sh            # 构建 + 运行
#       OUT_DIR=/tmp/x bash verification/tb/unit/iopmp/run.sh
# 判据：`RESULT tb_iopmp PASS`（且退出码 0）。
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
. "$ROOT/utils/paths.sh" 2>/dev/null || true
if [ -n "${WBS_LOG_ID:-}" ]; then
  ID_SUFFIX="-$(printf '%s' "$WBS_LOG_ID" | tr -c 'A-Za-z0-9._-' '-')"
else
  ID_SUFFIX=""
fi
OUT=${OUT_DIR:-${QY_TMP:-/tmp}/openpif_iopmp_tb$ID_SUFFIX}
mkdir -p "$OUT"

SRCS=(
  "$HERE/tb_iopmp.sv"
  "$ROOT/rtl/soc/iopmp/openpif_iopmp_pkg.sv"
  "$ROOT/rtl/soc/iopmp/openpif_iopmp_check.sv"
  "$ROOT/rtl/soc/iopmp/openpif_iopmp_regs.sv"
  "$ROOT/rtl/soc/iopmp/openpif_iopmp_axi.sv"
  "$ROOT/rtl/soc/iopmp/openpif_iopmp_top.sv"
)

if [ ! -x "$OUT/obj/tb_iopmp" ]; then
  verilator --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD \
      -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY -j "$(nproc 2>/dev/null || echo 2)" \
      --top-module tb_iopmp -Mdir "$OUT/obj" -o tb_iopmp \
      "${SRCS[@]}" > "$OUT/build.log" 2>&1 || {
    echo "BUILD FAIL: see $OUT/build.log" >&2; tail -30 "$OUT/build.log" >&2; exit 2; }
fi

"$OUT/obj/tb_iopmp" > "$OUT/run.log" 2>&1
rc=$?
grep -E '^(==|\[.*FAIL|RESULT)' "$OUT/run.log" | tail -30
if [ $rc -eq 0 ] && grep -q 'RESULT tb_iopmp PASS' "$OUT/run.log"; then
  echo "RESULT: PASS ($OUT/run.log)"
  exit 0
fi
echo "RESULT: FAIL ($OUT/run.log)" >&2
exit 1
