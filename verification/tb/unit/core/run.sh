#!/usr/bin/env bash
# run.sh — core 集成胶合单元 TB 运行器（自包含，不依赖 verification/tb/unit/run_all.sh）
#
# 用法：
#   ./run.sh                    # 跑全部 core TB
#   ./run.sh tb_openpif_ftq     # 只跑指定 TB
#   OUT_DIR="$QY_TMP/core" ./run.sh
#
# 退出码：全部 PASS 为 0，否则为 1。
# 默认 build/log 目录为 $QY_TMP/openpif_core_tb<id>（可用 OUT_DIR 覆盖）；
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
OUT=${OUT_DIR:-$QY_TMP/openpif_core_tb$ID_SUFFIX}
JOBS=$(nproc 2>/dev/null || echo 2)

RTL="$ROOT/rtl"
COMMON="$RTL/common/openpif_params_pkg.sv $RTL/common/openpif_types_pkg.sv"
CORE="$RTL/core"

mkdir -p "$OUT"

# 全核级 TB：需要全部 RTL（包优先序与 utils/rtl_lint.sh 一致）+ AXI RAM 模型
core_all_srcs() {
  shopt -s globstar nullglob
  local ordered=( "$ROOT"/rtl/**/*_pkg.sv "$ROOT"/rtl/*/pkg/*.sv "$ROOT"/rtl/**/*.sv "$ROOT"/rtl/**/*.v )
  printf '%s\n' "${ordered[@]}" | awk 'NF && !seen[$0]++' | tr '\n' ' '
}

tb_sources() {
  case "$1" in
    tb_core_dbg)        echo "$(core_all_srcs) $ROOT/verification/tb/core/openpif_core_axi_ram.sv" ;;
    tb_core_wfi_sleep)  echo "$(core_all_srcs) $ROOT/verification/tb/core/openpif_core_axi_ram.sv" ;;
    tb_core_tee_pwr)    echo "$(core_all_srcs)" ;;
    tb_core_vmem)       echo "$(core_all_srcs) $ROOT/verification/tb/core/openpif_core_axi_ram.sv" ;;
    tb_openpif_ftq)     echo "$COMMON $CORE/openpif_ftq.sv" ;;
    tb_openpif_suq)     echo "$COMMON $CORE/openpif_suq.sv" ;;
    tb_openpif_wb_arb)  echo "$COMMON $CORE/openpif_wb_arb.sv" ;;
    tb_gold_taint)      echo "$ROOT/verification/tb/core/gold_taint_track.sv" ;;
    tb_openpif_wake_domain) echo "$COMMON $RTL/exec/pkg/openpif_exec_pkg.sv" ;;
    tb_openpif_retire)  echo "$COMMON $CORE/openpif_retire.sv" ;;
    tb_openpif_flush_ctrl) echo "$COMMON $CORE/openpif_retire.sv $CORE/openpif_flush_ctrl.sv" ;;
    *)                  echo "" ;;
  esac
}

# 退休/flush 语义层 TB 放在 retire/ 子目录（自带一个只跑这两项的 run.sh）
tb_dir() {
  case "$1" in
    tb_openpif_retire|tb_openpif_flush_ctrl) echo "$HERE/retire" ;;
    *)                                       echo "$HERE" ;;
  esac
}

# -DSIM：打开 RTL 仿真断言（flush_ctrl pending 溢出、retire CSR 单口契约、
# ftq redir_stale 策略）。断言失败会以非 0 退出码结束，从而让 TB 失败。
tb_defs() {
  local d=""
  case "$1" in
    tb_openpif_ftq|tb_openpif_suq|tb_openpif_retire|tb_openpif_flush_ctrl|tb_core_dbg|tb_core_wfi_sleep) d="-DSIM" ;;
    *)                                                       d="" ;;
  esac
  # A/B 用 RTL 宏注入（如 QY_RTL_DEFINES="-DFTQ_FLOW_REG=1"）
  [ -n "${QY_RTL_DEFINES:-}" ] && d="$d $QY_RTL_DEFINES"
  echo "$d"
}

ALL_TB="tb_openpif_ftq tb_openpif_suq tb_openpif_wb_arb tb_openpif_wake_domain tb_openpif_retire tb_openpif_flush_ctrl tb_core_dbg tb_core_wfi_sleep tb_core_vmem tb_core_tee_pwr tb_gold_taint"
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
  if ! verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
        -I"$ROOT" \
        $(tb_defs "$tb") \
        -j "$JOBS" --top-module "$tb" -Mdir "$obj" -o "$tb" \
        $srcs "$(tb_dir "$tb")/$tb.sv" > "$log" 2>&1; then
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

echo "---- core TB summary ----"
printf '%s' "$report"
if [ "$fail" -eq 0 ]; then
  echo "RESULT: ALL PASS"
else
  echo "RESULT: FAILURES"
fi
exit "$fail"
