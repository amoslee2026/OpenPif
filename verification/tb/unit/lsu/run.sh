#!/usr/bin/env bash
# run.sh — LSU 单元 TB 运行器（自包含，不依赖 verification/tb/unit/run_all.sh）
#
# 用法：
#   ./run.sh            # 跑全部 TB
#   ./run.sh tb_agu     # 只跑指定 TB
#   OUT_DIR="$QY_TMP/lsu" ./run.sh
#
# 退出码：全部 PASS 为 0，否则为 1。
# 默认 build/log 目录为 $QY_TMP/openpif_lsu_tb<id>（可用 OUT_DIR 覆盖）；
# 设 WBS_LOG_ID 时加 -<id> 后缀（并行 agent 互不覆盖）。
# 路径配置见 utils/paths.sh（QY_TMP 默认在系统临时目录下的 newtest，可用同名环境变量覆盖）。
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
. "$ROOT/utils/paths.sh"    # 路径统一配置（唯一出处）
if [ -n "${WBS_LOG_ID:-}" ]; then
  ID_SUFFIX="-$(printf '%s' "$WBS_LOG_ID" | tr -c 'A-Za-z0-9._-' '-')"
else
  ID_SUFFIX=""
fi
OUT=${OUT_DIR:-$QY_TMP/openpif_lsu_tb$ID_SUFFIX}
JOBS=$(nproc 2>/dev/null || echo 2)

RTL="$ROOT/rtl"
COMMON="$RTL/common/openpif_params_pkg.sv $RTL/common/openpif_types_pkg.sv"
LSU_PKG="$RTL/lsu/pkg/openpif_lsu_pkg.sv"      # pkg/ 目录排在 openpif_* 之前
MMU_PKG="$RTL/mmu/openpif_mmu_pkg.sv"          # LSU 的 sysmap/PMA 译码依赖
PMA="$RTL/mmu/openpif_mmu_pma.sv $RTL/mmu/openpif_sysmap.sv"
# I-104：LSU 的 PA 来自 DTLB 前端（单元 TB 用 tb_lsu_top.sv 里的 Bare 替身驱动）
DTLBP="$RTL/mmu/openpif_lsu_dtlb_ports.sv"
MEM="$RTL/mem/openpif_sram_model.sv"
L1D_ARRAYS="$RTL/mem/openpif_sram_l1d_tag.sv $RTL/mem/openpif_sram_l1d_data.sv"
LSQ_ARRAYS="$RTL/mem/openpif_sram_lq.sv $RTL/mem/openpif_sram_sq.sv"
LQ_MEM="$RTL/mem/openpif_sram_lq.sv"
AGU="$RTL/lsu/openpif_lsu_agu.sv"
FWD="$RTL/lsu/openpif_st_fwd.sv"
LQ="$RTL/lsu/openpif_lq.sv"
SQ="$RTL/lsu/openpif_sq.sv"
L1D="$RTL/lsu/openpif_l1d.sv"
L1D_INVAL="$RTL/l1d/openpif_l1d_inval_all.sv"
L1D_CMO_LINE="$RTL/l1d/openpif_l1d_cmo_line.sv"
L1D_ECC="$RTL/lsu/openpif_l1d_ecc.sv"
NC="$RTL/lsu/openpif_lsu_nc_path.sv"
AMO="$RTL/lsu/openpif_amo.sv"
TOP="$RTL/lsu/openpif_lsu.sv"

mkdir -p "$OUT"

tb_sources() {
  case "$1" in
    tb_agu)     echo "$COMMON $LSU_PKG $AGU" ;;
    tb_st_fwd)  echo "$COMMON $LSU_PKG $FWD" ;;
    tb_st_fwd_equiv) echo "$COMMON $LSU_PKG $FWD" ;;
    tb_st_fwd_pipe_chk) echo "$COMMON $LSU_PKG $FWD $RTL/lsu/openpif_st_fwd_pipe.sv" ;;
    tb_amo)     echo "$COMMON $LSU_PKG $AMO" ;;
    tb_l1d)     echo "$COMMON $LSU_PKG $MEM $L1D_ARRAYS $L1D_ECC $L1D_INVAL $L1D_CMO_LINE $L1D" ;;
    tb_l1d_cmo) echo "$COMMON $LSU_PKG $MEM $L1D_ARRAYS $L1D_ECC $L1D_INVAL $L1D_CMO_LINE $L1D" ;;
    tb_l1d_ecc) echo "$COMMON $L1D_ECC" ;;
    tb_lq)      echo "$COMMON $LSU_PKG $MEM $LSQ_ARRAYS $LQ" ;;
    tb_lq_mem)  echo "$LQ_MEM" ;;
    tb_lsq_cnt) echo "$COMMON $LSU_PKG $MEM $LSQ_ARRAYS $LQ $SQ" ;;
    tb_lsu_top) echo "$COMMON $LSU_PKG $MMU_PKG $PMA $DTLBP $MEM $L1D_ARRAYS $LSQ_ARRAYS $L1D_ECC $AGU $LQ $SQ $FWD $L1D_INVAL $L1D_CMO_LINE $L1D $NC $AMO $RTL/lsu/openpif_lsu_vec_mem.sv $TOP $RTL/lsu/openpif_so_alias.sv" ;;
    tb_so_alias) echo "$COMMON $LSU_PKG $RTL/lsu/openpif_so_alias.sv" ;;
    tb_lq_fifo) echo "$COMMON $RTL/lsu/openpif_lq_fifo.sv" ;;
    tb_lq_win)  echo "$COMMON $RTL/lsu/openpif_lq_win.sv" ;;
    tb_lsu_vec) echo "$COMMON $MMU_PKG $DTLBP $RTL/lsu/openpif_lsu_vec_mem.sv" ;;
    *)          echo "" ;;
  esac
}

ALL_TB="tb_agu tb_st_fwd tb_st_fwd_equiv tb_amo tb_l1d tb_l1d_cmo tb_l1d_ecc tb_lq tb_lq_mem tb_lsq_cnt tb_so_alias tb_lsu_vec tb_lsu_top tb_lq_fifo tb_lq_win"
if [ $# -gt 0 ]; then
  LIST="$*"
else
  LIST="$ALL_TB"
fi

fail=0
report=""
for tb in $LIST; do
  srcs=$(tb_sources "$tb")
  if [ -z "$srcs" ]; then
    echo "SKIP $tb (未知 TB)"
    fail=1
    continue
  fi
  obj="$OUT/$tb"
  log="$OUT/$tb.log"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  if ! verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
        --public-flat-rw \
        -I"$ROOT" \
        -j "$JOBS" --top-module "$tb" -Mdir "$obj" -o "$tb" \
        $srcs "$HERE/$tb.sv" > "$log" 2>&1; then
    echo "TB $tb: BUILD FAIL ($log)"
    fail=1
    continue
  fi
  if ! timeout 300 "$obj/$tb" >> "$log" 2>&1; then
    echo "TB $tb: RUN FAIL ($log)"
    fail=1
    continue
  fi
  np=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\1/p' "$log" | tail -1)
  nf=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\2/p' "$log" | tail -1)
  if [ -z "$np" ] || [ -z "$nf" ]; then
    echo "TB $tb: NO RESULT LINE ($log)"
    fail=1
    continue
  fi
  line="TB $tb: PASS $np, FAIL $nf"
  echo "$line"
  report="$report$line"$'\n'
  case "$line" in
    *"FAIL 0"*) : ;;
    *) fail=1 ;;
  esac
done

echo "---- LSU TB summary ----"
printf '%s' "$report"
if [ "$fail" -eq 0 ]; then
  echo "RESULT: ALL PASS"
else
  echo "RESULT: FAILURES"
fi
exit "$fail"
