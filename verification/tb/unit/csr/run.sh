#!/usr/bin/env bash
# run.sh — CSR/trap/PMP/sfence 单元 TB 运行器（自包含，不依赖 verification/tb/unit/run_all.sh）
#
# 用法：
#   ./run.sh                # 跑全部 TB
#   ./run.sh tb_csr tb_pmp  # 只跑指定 TB
#   ./run.sh --negative     # 负向自检：给 tb_csr 传 +negative，把 I-226 的
#                           # 「trap 保留 MPRV」期望翻成「清 0」，必须 FAIL
#                           # （证明该判据不是恒真；RTL 若回退到 trap 清 MPRV，
#                           #  正向跑就会红）
#   OUT_DIR="$QY_TMP/csr" ./run.sh
#
# 退出码：全部 PASS 为 0，否则为 1；--negative 模式反过来（出现 FAIL 才算 OK）。
# 默认 build/log 目录为 $QY_TMP/openpif_csr_tb<id>（可用 OUT_DIR 覆盖）；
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
OUT=${OUT_DIR:-$QY_TMP/openpif_csr_tb$ID_SUFFIX}
JOBS=$(nproc 2>/dev/null || echo 2)

RTL="$ROOT/rtl"
COMMON="$RTL/common/openpif_params_pkg.sv $RTL/common/openpif_types_pkg.sv"
CSR_PKG="$RTL/csr/pkg/openpif_csr_pkg.sv"     # pkg/ 目录排在 openpif_* 之前
CSR="$RTL/csr/openpif_csr.sv"
DBG_CSR="$RTL/csr/openpif_dbg_csr.sv"
TRIGGER="$RTL/csr/openpif_trigger.sv"
TRAP="$RTL/csr/openpif_trap.sv"
PMP="$RTL/csr/openpif_pmp.sv"
SFENCE="$RTL/csr/openpif_sfence.sv"
ECC="$RTL/csr/openpif_ecc_report.sv"
ZONE_ATTR="$RTL/csr/openpif_zone_attr.sv"
ZONE_AUTH="$RTL/csr/openpif_zone_auth.sv"

mkdir -p "$OUT"

tb_sources() {
  case "$1" in
    tb_csr)    echo "$COMMON $CSR_PKG $DBG_CSR $TRIGGER $CSR" ;;
    tb_dbg_csr) echo "$COMMON $CSR_PKG $DBG_CSR" ;;
    tb_trap)   echo "$COMMON $CSR_PKG $TRAP" ;;
    tb_pmp)    echo "$COMMON $CSR_PKG $PMP" ;;
    tb_sfence) echo "$COMMON $CSR_PKG $SFENCE" ;;
    tb_ecc_report) echo "$COMMON $CSR_PKG $ECC" ;;
    tb_zone)   echo "$COMMON $ZONE_ATTR $ZONE_AUTH" ;;
    *)         echo "" ;;
  esac
}

ALL_TB="tb_csr tb_dbg_csr tb_trap tb_pmp tb_sfence tb_ecc_report tb_zone"
NEG=0
ARGS=()
for a in "$@"; do
  case "$a" in
    --negative) NEG=1 ;;
    *) ARGS+=("$a") ;;
  esac
done
if [ "${#ARGS[@]}" -gt 0 ]; then
  LIST="${ARGS[*]}"
elif [ "$NEG" -eq 1 ]; then
  LIST="tb_csr"     # 只有 tb_csr 带 +negative 负向保护
else
  LIST="$ALL_TB"
fi
RUN_ARGS=""
[ "$NEG" -eq 1 ] && RUN_ARGS="+negative"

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
        -j "$JOBS" --top-module "$tb" -Mdir "$obj" -o "$tb" \
        $srcs "$HERE/$tb.sv" > "$log" 2>&1; then
    echo "TB $tb: BUILD FAIL ($log)"
    fail=1
    continue
  fi
  # shellcheck disable=SC2086
  if ! timeout 300 "$obj/$tb" $RUN_ARGS >> "$log" 2>&1; then
    # --negative 下 TB 会 $fatal（预期），结果行仍在 log 里，继续解析
    if [ "$NEG" -eq 0 ]; then
      echo "TB $tb: RUN FAIL ($log)"
      fail=1
      continue
    fi
  fi
  np=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\1/p' "$log" | tail -1)
  nf=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\2/p' "$log" | tail -1)
  if [ -z "$np" ] || [ -z "$nf" ]; then
    echo "TB $tb: NO RESULT LINE ($log)"
    fail=1
    continue
  fi
  line="TB $tb: PASS $np, FAIL $nf"
  if [ "$NEG" -eq 1 ]; then
    # 负向：必须至少 1 条 FAIL，否则判据恒真（无效）
    if [ "$nf" -ge 1 ]; then
      line="TB $tb (negative): PASS $np, FAIL $nf -> negative self-check OK"
    else
      line="TB $tb (negative): PASS $np, FAIL $nf -> negative self-check FAILED（判据恒真）"
      fail=1
    fi
    echo "$line"
    report="$report$line"$'\n'
    continue
  fi
  echo "$line"
  report="$report$line"$'\n'
  case "$line" in
    *"FAIL 0"*) : ;;
    *) fail=1 ;;
  esac
done

echo "---- CSR TB summary ----"
printf '%s' "$report"
if [ "$fail" -eq 0 ]; then
  echo "RESULT: ALL PASS"
else
  echo "RESULT: FAILURES"
fi
exit "$fail"
