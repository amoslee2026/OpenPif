#!/usr/bin/env bash
# run.sh — cluster 低功耗 / TEE pad 层单元 TB（SI-B5/B6/B7）
#
# 用法：bash verification/tb/unit/lpm_tee/run.sh            # 构建 + 运行
#       OUT_DIR=/tmp/x bash verification/tb/unit/lpm_tee/run.sh
# 判据：`RESULT tb_lpm_tee PASS`。
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
. "$ROOT/utils/paths.sh" 2>/dev/null || true
if [ -n "${WBS_LOG_ID:-}" ]; then
  ID_SUFFIX="-$(printf '%s' "$WBS_LOG_ID" | tr -c 'A-Za-z0-9._-' '-')"
else
  ID_SUFFIX=""
fi
OUT=${OUT_DIR:-${QY_TMP:-/tmp}/openpif_lpm_tee_tb$ID_SUFFIX}
mkdir -p "$OUT"

SRCS=(
  "$HERE/tb_lpm_tee.sv"
  "$ROOT/rtl/common/openpif_params_pkg.sv"
  "$ROOT/rtl/cluster/openpif_cluster_lpm_tee.sv"
)

if [ ! -x "$OUT/obj/tb_lpm_tee" ]; then
  verilator --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD \
      -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY -j "$(nproc 2>/dev/null || echo 2)" \
      --top-module tb_lpm_tee -Mdir "$OUT/obj" -o tb_lpm_tee \
      "${SRCS[@]}" > "$OUT/build.log" 2>&1 || {
    echo "BUILD FAIL: see $OUT/build.log" >&2; tail -30 "$OUT/build.log" >&2; exit 2; }
fi

"$OUT/obj/tb_lpm_tee" > "$OUT/run.log" 2>&1
rc=$?
tail -5 "$OUT/run.log"
if [ $rc -eq 0 ] && grep -q 'RESULT tb_lpm_tee PASS' "$OUT/run.log"; then
  echo "RESULT: PASS ($OUT/run.log)"
  exit 0
fi
echo "RESULT: FAIL ($OUT/run.log)" >&2
exit 1
