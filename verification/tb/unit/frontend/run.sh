#!/usr/bin/env bash
# run.sh — frontend 单元 TB 运行器（自包含，不依赖 verification/tb/unit/run_all.sh）
#
# 用法：
#   ./run.sh              # 跑全部 TB
#   ./run.sh tb_ibuf      # 只跑指定 TB
#   OUT_DIR="$QY_TMP/fe" ./run.sh
#
# 退出码：全部 PASS 为 0，否则为 1。
# 默认 build/log 目录为 $QY_TMP/openpif_fe_tb<id>（可用 OUT_DIR 覆盖）；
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
OUT=${OUT_DIR:-$QY_TMP/openpif_fe_tb$ID_SUFFIX}
JOBS=$(nproc 2>/dev/null || echo 2)

RTL="${RTL_OVERRIDE:-$ROOT/rtl}"
COMMON="$RTL/common/openpif_params_pkg.sv $RTL/common/openpif_types_pkg.sv"
MEM="$RTL/mem/openpif_sram_model.sv"
FE="$RTL/frontend"

mkdir -p "$OUT" "$HERE/build"

# 所有 frontend 源（fe_types_pkg 必须排在前面：Verilator 按文件序解析 $unit，
# 包必须先于使用者出现；`$FE/*.sv` 的字典序会把 fe_align.sv 排到 pkg 之前）。
FE_ALL="$FE/openpif_fe_types_pkg.sv"
for _f in $FE/*.sv; do
  [ "$_f" = "$FE/openpif_fe_types_pkg.sv" ] || FE_ALL="$FE_ALL $_f"
done

tb_sources() {
  case "$1" in
    tb_pc_gen)          echo "$COMMON $FE/openpif_fe_types_pkg.sv $FE/openpif_pc_gen.sv" ;;
    tb_ibuf)            echo "$COMMON $MEM $RTL/mem/openpif_sram_fe_ibuf.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_ibuf.sv" ;;
    tb_loopbuf)         echo "$COMMON $MEM $RTL/mem/openpif_sram_fe_loopbuf.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_loopbuf.sv" ;;
    tb_l1i_tagw)        echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_fe_align.sv $FE/openpif_fe_bmap.sv $FE/openpif_fe_rank.sv $FE/openpif_fe_scan.sv $FE/openpif_fe_sel.sv $FE/openpif_fe_emit.sv $FE/openpif_l1i_inval.sv $FE/openpif_fetch_pipe.sv" ;;
    tb_fetch_align)     echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_fe_align.sv $FE/openpif_fe_bmap.sv $FE/openpif_fe_rank.sv $FE/openpif_fe_scan.sv $FE/openpif_fe_sel.sv $FE/openpif_fe_emit.sv $FE/openpif_l1i_inval.sv $FE/openpif_fetch_pipe.sv" ;;
    tb_fetch_a3)        echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_fe_align.sv $FE/openpif_fe_bmap.sv $FE/openpif_fe_rank.sv $FE/openpif_fe_scan.sv $FE/openpif_fe_sel.sv $FE/openpif_fe_emit.sv $FE/openpif_l1i_inval.sv $FE/openpif_fetch_pipe.sv" ;;
    tb_icache_miss)     echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_fe_align.sv $FE/openpif_fe_bmap.sv $FE/openpif_fe_rank.sv $FE/openpif_fe_scan.sv $FE/openpif_fe_sel.sv $FE/openpif_fe_emit.sv $FE/openpif_l1i_inval.sv $FE/openpif_fetch_pipe.sv" ;;
    tb_f1_pred)         echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_fe_align.sv $FE/openpif_fe_bmap.sv $FE/openpif_fe_rank.sv $FE/openpif_fe_scan.sv $FE/openpif_fe_sel.sv $FE/openpif_fe_emit.sv $FE/openpif_pc_gen.sv $FE/openpif_f1_pred_sel.sv $FE/openpif_l1i_inval.sv $FE/openpif_fetch_pipe.sv" ;;
    tb_f1_pred_mut)     echo "$COMMON $FE/openpif_f1_pred_sel.sv" ;;
    tb_fence_inval)     echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_fe_align.sv $FE/openpif_fe_bmap.sv $FE/openpif_fe_rank.sv $FE/openpif_fe_scan.sv $FE/openpif_fe_sel.sv $FE/openpif_fe_emit.sv $FE/openpif_l1i_inval.sv $FE/openpif_fetch_pipe.sv" ;;
    tb_f3_pred)         echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_fe_align.sv $FE/openpif_fe_bmap.sv $FE/openpif_fe_rank.sv $FE/openpif_fe_scan.sv $FE/openpif_fe_sel.sv $FE/openpif_fe_emit.sv $FE/openpif_l1i_inval.sv $FE/openpif_fetch_pipe.sv" ;;
    tb_f3_stitch)       echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_fe_align.sv $FE/openpif_fe_bmap.sv $FE/openpif_fe_rank.sv $FE/openpif_fe_scan.sv $FE/openpif_fe_sel.sv $FE/openpif_fe_emit.sv $FE/openpif_l1i_inval.sv $FE/openpif_fetch_pipe.sv" ;;
    tb_f3_snap)         echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_fe_align.sv $FE/openpif_fe_bmap.sv $FE/openpif_fe_rank.sv $FE/openpif_fe_scan.sv $FE/openpif_fe_sel.sv $FE/openpif_fe_emit.sv $FE/openpif_l1i_inval.sv $FE/openpif_fetch_pipe.sv" ;;
    tb_fetch_top)       echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $RTL/mem/openpif_sram_fe_ibuf.sv $RTL/mem/openpif_sram_fe_loopbuf.sv $RTL/core/openpif_ftq.sv $FE_ALL" ;;
    tb_redirect)        echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $RTL/mem/openpif_sram_fe_ibuf.sv $RTL/mem/openpif_sram_fe_loopbuf.sv $RTL/core/openpif_ftq.sv $FE_ALL" ;;
    tb_loop_fill)       echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $RTL/mem/openpif_sram_fe_ibuf.sv $RTL/mem/openpif_sram_fe_loopbuf.sv $RTL/core/openpif_ftq.sv $FE_ALL" ;;
    tb_trap_split)      echo "$COMMON $MEM $RTL/mem/openpif_sram_l1i_tagw.sv $RTL/mem/openpif_sram_l1i_data.sv $RTL/mem/openpif_sram_fe_ibuf.sv $RTL/mem/openpif_sram_fe_loopbuf.sv $RTL/core/openpif_ftq.sv $FE_ALL" ;;
    tb_dbg_pb)          echo "$COMMON $RTL/csr/pkg/openpif_csr_pkg.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_dbg_pb.sv" ;;
    tb_fe_stream_check) echo "$COMMON $FE/openpif_fe_types_pkg.sv $ROOT/verification/tb/core/fe_stream_check.sv" ;;
    tb_align_equiv)     echo "$COMMON $FE/openpif_fe_types_pkg.sv $FE/openpif_fe_depth_cfg_pkg.sv $FE/openpif_fe_align.sv $FE/openpif_fe_bmap.sv $FE/openpif_fe_rank.sv $FE/openpif_fe_scan.sv $FE/openpif_fe_sel.sv $FE/openpif_fe_emit.sv" ;;
    tb_ftq_kill)        echo "$COMMON $RTL/core/openpif_ftq.sv" ;;
    tb_loop_fill_equiv) echo "$COMMON $FE/openpif_fe_types_pkg.sv $FE/openpif_loop_fill_win.sv" ;;
    tb_loop_fill_pipe)  echo "$COMMON $FE/openpif_fe_types_pkg.sv $FE/openpif_loop_fill_win.sv $FE/openpif_loop_fill_pipe.sv" ;;
    tb_l1i_mshr)        echo "$COMMON $FE/openpif_l1i_mshr.sv" ;;
    tb_fe_sfence_lpe)   echo "$COMMON $MEM $RTL/mem/openpif_sram_fe_loopbuf.sv $FE/openpif_fe_types_pkg.sv $FE/openpif_loopbuf.sv $RTL/csr/pkg/openpif_csr_pkg.sv $RTL/csr/openpif_csr.sv $RTL/csr/openpif_dbg_csr.sv" ;;
    *)                  echo "" ;;
  esac
}

ALL_TB="tb_l1i_mshr tb_loop_fill_equiv tb_loop_fill_pipe tb_dbg_pb tb_pc_gen tb_ibuf tb_loopbuf tb_l1i_tagw tb_fetch_align tb_fetch_a3 tb_icache_miss tb_fence_inval tb_fetch_top tb_redirect tb_loop_fill tb_trap_split tb_f1_pred tb_f1_pred_mut tb_f3_pred tb_f3_stitch tb_f3_snap tb_fe_stream_check tb_ftq_kill tb_align_equiv tb_fe_sfence_lpe"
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
  # 变异用例必须开 SIM（断言在 `ifdef SIM 内）；其余 TB 保持原编译口径
  tb_defs=""
  [ "$tb" = "tb_f1_pred_mut" ] && tb_defs="-DSIM"
  # A/B 用 RTL 宏注入（如 QY_RTL_DEFINES="-DIBUF_BYPASS=1 -DFTQ_FLOW_REG=1"）
  if ! verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
        ${QY_RTL_DEFINES:-} $tb_defs \
        -j "$JOBS" --top-module "$tb" -Mdir "$obj" -o "$tb" \
        $srcs "$HERE/$tb.sv" > "$log" 2>&1; then
    echo "TB $tb: BUILD FAIL ($log)"
    fail=1
    continue
  fi
  # 定向变异用例：MUTANT=1 必须让时钟化断言触发（非 0 退出 + 断言文本）⇒ 记为 PASS
  if [ "$tb" = "tb_f1_pred_mut" ]; then
    if timeout ${QY_TB_TIMEOUT:-300} "$obj/$tb" >> "$log" 2>&1; then
      echo "TB $tb: RUN FAIL (assertion did not fire) ($log)"
      fail=1
      continue
    fi
    if ! grep -qF "branch PC behind the fetch PC escaped the filter" "$log"; then
      echo "TB $tb: RUN FAIL (wrong error) ($log)"
      fail=1
      continue
    fi
    line="TB $tb: PASS 1, FAIL 0"
    echo "$line"
    report="$report$line"$'\n'
    continue
  fi
  if ! timeout ${QY_TB_TIMEOUT:-300} "$obj/$tb" ${QY_TB_PLUS:-} >> "$log" 2>&1; then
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
  [ -f "$OUT/$_tb.log" ] && cp "$OUT/$_tb.log" "$HERE/build/$_tb.log"
done

echo "---- frontend TB summary ----"
printf '%s' "$report"
if [ "$fail" -eq 0 ]; then
  echo "RESULT: ALL PASS"
else
  echo "RESULT: FAILURES"
fi
exit "$fail"
