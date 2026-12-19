#!/usr/bin/env bash
# run.sh — L2 + 总线单元 TB 运行器（自包含，不依赖 verification/tb/unit/run_all.sh）
#
# 用法：
#   ./run.sh            # 跑全部 TB
#   ./run.sh tb_l2_ecc  # 只跑指定 TB
#   OUT_DIR="$QY_TMP/l2" ./run.sh
#
# 退出码：全部 PASS 为 0，否则为 1。
# 默认 build/log 目录为 $QY_TMP/openpif_l2_tb<id>（可用 OUT_DIR 覆盖）；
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
OUT=${OUT_DIR:-$QY_TMP/openpif_l2_tb$ID_SUFFIX}
JOBS=$(nproc 2>/dev/null || echo 2)

RTL="$ROOT/rtl"
COMMON="$RTL/common/openpif_params_pkg.sv $RTL/common/openpif_types_pkg.sv"
PKGS="$RTL/l2/pkg/openpif_l2_pkg.sv $RTL/bus/pkg/openpif_bus_pkg.sv"
MEM="$RTL/mem/openpif_sram_model.sv"
DATA_MEM="$RTL/mem/openpif_sram_l2_data.sv"
L2_ECC="$RTL/l2/openpif_l2_ecc.sv"
TAG_BANK="$RTL/l2/openpif_l2_tag_bank.sv"
DATA_BANK="$RTL/l2/openpif_l2_data_bank.sv"
MSHR="$RTL/l2/openpif_l2_mshr.sv"
EVICT="$RTL/l2/openpif_l2_evict.sv"
ARB="$RTL/l2/openpif_l2_arb.sv"
WB="$RTL/l2/openpif_l2_wb.sv"
FILL="$RTL/l2/openpif_l2_fill.sv"
CMO="$RTL/l2/openpif_l2_cmo.sv"
PF="$RTL/l2/openpif_l2_prefetch.sv"
L2_NC="$RTL/l2/openpif_l2_nc.sv"
L2_TOP="$RTL/l2/openpif_l2.sv"
BUS_PKG_SRC="$RTL/bus/pkg/openpif_bus_pkg.sv"
BUS_FIFO="$RTL/bus/openpif_bus_async_fifo.sv"
BUS_CDC="$RTL/bus/openpif_bus_cdc.sv"
BUS_SYNC_FIFO="$RTL/bus/openpif_bus_sync_fifo.sv"
BUS_ERR="$RTL/bus/openpif_bus_err_map.sv"
BUS_MST="$RTL/bus/openpif_bus_axi_master.sv"
BUS_TOP="$RTL/bus/openpif_bus.sv"
L2_SYS="$RTL/l2/openpif_l2_top.sv"
DCP_SLAVE="$RTL/bus/openpif_dcp_slave.sv"

BUILD="$HERE/build"
mkdir -p "$OUT" "$BUILD"

tb_sources() {
  case "$1" in
    tb_l2_ecc)      echo "$COMMON $PKGS $L2_ECC" ;;
    tb_l2_evict)    echo "$COMMON $PKGS $EVICT" ;;
    tb_l2_mshr_alloc) echo "$COMMON $PKGS $MSHR" ;;
    tb_l2_tag_bank) echo "$COMMON $PKGS $MEM $L2_ECC $TAG_BANK" ;;
    tb_l2_hit)      echo "$COMMON $PKGS $MEM $DATA_MEM $L2_ECC $TAG_BANK $DATA_BANK $MSHR $EVICT $ARB $WB $FILL $CMO $PF $L2_NC $L2_TOP $BUS_PKG_SRC $BUS_FIFO $BUS_CDC $BUS_SYNC_FIFO $BUS_ERR $BUS_MST $BUS_TOP $L2_SYS $DCP_SLAVE $HERE/l2_sync_check.sv" ;;
    tb_l2_miss)     echo "$COMMON $PKGS $MEM $DATA_MEM $L2_ECC $TAG_BANK $DATA_BANK $MSHR $EVICT $ARB $WB $FILL $CMO $PF $L2_NC $L2_TOP $BUS_PKG_SRC $BUS_FIFO $BUS_CDC $BUS_SYNC_FIFO $BUS_ERR $BUS_MST $BUS_TOP $L2_SYS $DCP_SLAVE $HERE/l2_sync_check.sv" ;;
    tb_l2_bus)      echo "$COMMON $PKGS $BUS_PKG_SRC $BUS_FIFO $BUS_CDC $BUS_SYNC_FIFO $BUS_ERR $BUS_MST $BUS_TOP" ;;
    tb_l2_bus_cdc)  echo "$COMMON $PKGS $BUS_PKG_SRC $BUS_FIFO $BUS_CDC $BUS_SYNC_FIFO $BUS_ERR $BUS_MST $BUS_TOP" ;;
    tb_l2_bus_fifo) echo "$COMMON $PKGS $BUS_PKG_SRC $BUS_FIFO" ;;
    tb_l2_bus_cdc_clken) echo "$COMMON $PKGS $BUS_PKG_SRC $BUS_FIFO $BUS_CDC $BUS_SYNC_FIFO" ;;
    tb_l2_nc)       echo "$COMMON $PKGS $MEM $DATA_MEM $L2_ECC $TAG_BANK $DATA_BANK $MSHR $EVICT $ARB $WB $FILL $CMO $PF $L2_NC $L2_TOP $BUS_PKG_SRC $BUS_FIFO $BUS_CDC $BUS_SYNC_FIFO $BUS_ERR $BUS_MST $BUS_TOP $L2_SYS $DCP_SLAVE $ROOT/verification/tb/core/openpif_core_axi_ram.sv $HERE/l2_sync_check.sv" ;;
    tb_l2_cmo_scan) echo "$COMMON $PKGS $MEM $DATA_MEM $L2_ECC $TAG_BANK $DATA_BANK $MSHR $EVICT $ARB $WB $FILL $CMO $PF $L2_NC $L2_TOP $BUS_PKG_SRC $BUS_FIFO $BUS_CDC $BUS_SYNC_FIFO $BUS_ERR $BUS_MST $BUS_TOP $L2_SYS $DCP_SLAVE $HERE/l2_sync_check.sv" ;;
    tb_l2_bus_axi_feat) echo "$COMMON $PKGS $BUS_PKG_SRC $BUS_MST" ;;
    tb_l2_dcp)      echo "$COMMON $DCP_SLAVE" ;;
    tb_l2_dcp_l2)   echo "$COMMON $PKGS $MEM $DATA_MEM $L2_ECC $TAG_BANK $DATA_BANK $MSHR $EVICT $ARB $WB $FILL $CMO $PF $L2_NC $L2_TOP $BUS_PKG_SRC $BUS_FIFO $BUS_CDC $BUS_SYNC_FIFO $BUS_ERR $BUS_MST $BUS_TOP $L2_SYS $DCP_SLAVE" ;;
    # FC-LB01：INIT 旁路窗口（l2_bp 让出 tag 写口）+ 窗口结束后续扫完成
    tb_l2_init_bypass) echo "$COMMON $PKGS $MEM $DATA_MEM $L2_ECC $TAG_BANK $DATA_BANK $MSHR $EVICT $ARB $WB $FILL $CMO $PF $L2_NC $L2_TOP $BUS_PKG_SRC $BUS_FIFO $BUS_CDC $BUS_SYNC_FIFO $BUS_ERR $BUS_MST $BUS_TOP $L2_SYS $DCP_SLAVE $HERE/l2_sync_check.sv $HERE/l2_init_bypass_check.sv" ;;
    # I-L2-WBDONE-WAY：wb 完成按 way 放行 AR（直接例化 L2 核，手写总线应答便于对 AW 设闸）
    tb_l2_wb_way)   echo "$COMMON $PKGS $MEM $DATA_MEM $L2_ECC $TAG_BANK $DATA_BANK $MSHR $EVICT $ARB $WB $FILL $CMO $PF $L2_NC $L2_TOP" ;;
    *)              echo "" ;;
  esac
}

# tb_l2_bus_cdc_clken_r<ratio>_m<0|1>：同一 TB 用 -G 覆盖 RATIO/USE_CLK_EN 的
# 10 个配置（RATIO∈{1,2,3,5,8} × {异步 FIFO, clk_en 采样}），对应 l2_cdc_ratio 类回归。
CLKEN_TB=""
for r in 1 2 3 5 8; do
  for m in 0 1; do CLKEN_TB="$CLKEN_TB tb_l2_bus_cdc_clken_r${r}_m${m}"; done
done
ALL_TB="tb_l2_ecc tb_l2_evict tb_l2_mshr_alloc tb_l2_tag_bank tb_l2_bus_fifo tb_l2_bus_cdc tb_l2_hit tb_l2_miss tb_l2_wb_way tb_l2_bus tb_l2_bus_axi4 tb_l2_nc tb_l2_cmo_scan tb_l2_bus_axi_feat tb_l2_dcp tb_l2_dcp_w64 tb_l2_dcp_w32 tb_l2_dcp_l2 tb_l2_init_off tb_l2_init_bypass$CLKEN_TB"
if [ $# -gt 0 ]; then
  LIST="$*"
else
  LIST="$ALL_TB"
fi

fail=0
report=""
for tb in $LIST; do
  top="$tb"
  src="$HERE/$tb.sv"
  gens=""
  case "$tb" in
    tb_l2_bus_cdc_clken_r*_m*)
      top="tb_l2_bus_cdc_clken"
      src="$HERE/tb_l2_bus_cdc_clken.sv"
      _cfg=${tb#tb_l2_bus_cdc_clken_r}
      _ratio=${_cfg%%_m*}
      _mode=${_cfg##*_m}
      gens="-GRATIO=$_ratio -GUSE_CLK_EN=$_mode"
      ;;
    tb_l2_bus_axi4)
      # 同一 TB 的纯 AXI4 档：ACE 专属属性必须恒 0（REQ-BUS-02/03）
      top="tb_l2_bus"
      src="$HERE/tb_l2_bus.sv"
      gens="-GBUSTYPE=0"
      ;;
    tb_l2_dcp_w64)
      top="tb_l2_dcp"; src="$HERE/tb_l2_dcp.sv"; gens="-GDATA_W=64"
      ;;
    tb_l2_dcp_w32)
      top="tb_l2_dcp"; src="$HERE/tb_l2_dcp.sv"; gens="-GDATA_W=32"
      ;;
    tb_l2_init_off)
      # SI-B6：L2 上电 INIT 旁路（静态参数 + 动态引脚两档都必须 n==0）
      top="tb_l2_hit"
      src="$HERE/tb_l2_hit.sv"
      gens="-GINIT_DISABLE=1 -GINIT_PIN=1"
      ;;
  esac
  srcs=$(tb_sources "$top")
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
        -j "$JOBS" --top-module "$top" -Mdir "$obj" -o "$tb" $gens \
        -I"$HERE" \
        $srcs "$src" > "$log" 2>&1; then
    echo "TB $tb: BUILD FAIL ($log)"
    fail=1
    continue
  fi
  if ! timeout 600 "$obj/$tb" >> "$log" 2>&1; then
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

# feature-level evidence: copy per-TB logs to build/ for the aggregator
for _tb in $LIST; do
  [ -f "$OUT/$_tb.log" ] && cp "$OUT/$_tb.log" "$BUILD/$_tb.log"
done

echo "---- L2/BUS TB summary ----"
printf '%s' "$report"
if [ "$fail" -eq 0 ]; then
  echo "RESULT: ALL PASS"
else
  echo "RESULT: FAILURES"
fi
exit "$fail"
