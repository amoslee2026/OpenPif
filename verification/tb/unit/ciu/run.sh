#!/usr/bin/env bash
# run.sh — CIU 一致性单元 TB 运行器（自包含）
#
# 用法：
#   ./run.sh                  # 编译并跑 tb_ciu
#   OUT_DIR=... ./run.sh      # 覆盖 build/log 目录
#
# 退出码：PASS 且 FAIL=0 为 0，否则 1。
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
if [ -f "$ROOT/utils/paths.sh" ]; then . "$ROOT/utils/paths.sh"; fi
OUT=${OUT_DIR:-${QY_TMP:-/tmp}/openpif_ciu_tb}
JOBS=$(nproc 2>/dev/null || echo 2)
mkdir -p "$OUT"

RTL="$ROOT/rtl"
COMMON="$RTL/common/openpif_params_pkg.sv $RTL/common/openpif_types_pkg.sv"
PKGS="$RTL/bus/pkg/openpif_bus_pkg.sv $RTL/ciu/pkg/openpif_ciu_pkg.sv"
CIU="$RTL/ciu/openpif_ciu_dir.sv $RTL/ciu/openpif_ciu_snoop.sv \
     $RTL/ciu/openpif_ciu_dvm.sv $RTL/ciu/openpif_ciu_top.sv"
LSU_PKG="$RTL/lsu/pkg/openpif_lsu_pkg.sv"
MEM="$RTL/mem/openpif_sram_model.sv"
L1D_ARRAYS="$RTL/mem/openpif_sram_l1d_tag.sv $RTL/mem/openpif_sram_l1d_data.sv"
L1D="$RTL/lsu/openpif_l1d_ecc.sv $RTL/l1d/openpif_l1d_inval_all.sv \
     $RTL/l1d/openpif_l1d_cmo_line.sv $RTL/lsu/openpif_l1d.sv"
SRCS="$COMMON $PKGS $CIU $LSU_PKG $MEM $L1D_ARRAYS $L1D $HERE/tb_ciu.sv"

obj="$OUT/tb_ciu"
log="$OUT/tb_ciu.log"
rm -rf "$obj"
# shellcheck disable=SC2086
if ! verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
      --public-flat-rw -I"$ROOT" -j "$JOBS" --top-module tb_ciu \
      -Mdir "$obj" -o tb_ciu $SRCS > "$log" 2>&1; then
  echo "TB tb_ciu: BUILD FAIL ($log)"
  tail -30 "$log"
  exit 1
fi
if ! timeout 300 "$obj/tb_ciu" >> "$log" 2>&1; then
  echo "TB tb_ciu: RUN FAIL ($log)"
  tail -30 "$log"
  exit 1
fi
np=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\1/p' "$log" | tail -1)
nf=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\2/p' "$log" | tail -1)
if [ -z "$np" ] || [ -z "$nf" ]; then
  echo "TB tb_ciu: NO RESULT LINE ($log)"
  tail -30 "$log"
  exit 1
fi
echo "TB tb_ciu: PASS $np, FAIL $nf"
grep -E '^(FAIL|TIMEOUT|LOAD|STORE|read8|write16)' "$log" | head -20
case "PASS $np, FAIL $nf" in
  *"FAIL 0"*) exit 0 ;;
  *) exit 1 ;;
esac
