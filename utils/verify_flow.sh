#!/usr/bin/env bash
# verify_flow.sh — CPU coverage-driven verification 的统一编排入口
#
# 文档：guides/coverage-driven-verification.md
#
# 用法:
#   bash utils/verify_flow.sh                     # 全量（static,unit,directed,official,legacy,act4,riscv_fp,integration,coverage,perf）
#   bash utils/verify_flow.sh --fast              # static,unit,directed,perf
#   bash utils/verify_flow.sh --stages unit,directed,coverage
#   bash utils/verify_flow.sh --with-boot         # integration 之后加 boot
#   JOBS=8 bash utils/verify_flow.sh
#
# 产物: logs/verify/<UTC>/{summary.md,summary.json,<stage>.log}
# 退出码: 0 = 所有门禁通过; 1 = 有门禁失败; 2 = 用法/环境; 8 = RTL 指纹中途变化（本轮作废）
set -uo pipefail

SRC=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SRC")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

ALL_STAGES="static,unit,directed,official,legacy,act4,riscv_fp,integration,coverage,perf"
STAGES=${VERIFY_STAGES:-$ALL_STAGES}
JOBS=${JOBS:-8}
WITH_BOOT=${WITH_BOOT:-0}
PERF_ST9_TARGET=${PERF_ST9_TARGET:-7.2}
PERF_SC_TARGET=${PERF_SC_TARGET:-9.0}
COV_SUITES=${COV_SUITES:-all,unit}
COV_JOBS=${COV_JOBS:-$JOBS}
ACT_RTL_JOBS=${ACT_RTL_JOBS:-$JOBS}
ACT_FP_JOBS=${ACT_FP_JOBS:-$JOBS}

while [ $# -gt 0 ]; do
  case "$1" in
    --fast) STAGES="static,unit,directed,perf"; shift ;;
    --stages) STAGES=$2; shift 2 ;;
    --stages=*) STAGES=${1#*=}; shift ;;
    --jobs) JOBS=$2; shift 2 ;;
    --jobs=*) JOBS=${1#*=}; shift ;;
    --with-boot) WITH_BOOT=1; shift ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
STAGES=${STAGES//,/ }

STAMP=$(date -u +%Y%m%dT%H%M%SZ)
OUT=${VERIFY_OUT:-logs/verify/$STAMP}
mkdir -p "$OUT" || exit 2
LOCK=${VERIFY_LOCK_DIR:-/tmp/openpif_verify.lock}
if ! mkdir "$LOCK" 2>/dev/null; then
  pid=$(sed -n '2p' "$LOCK/info" 2>/dev/null || true)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    echo "[verify] another instance holds $LOCK (pid $pid)" >&2; exit 2
  fi
  mv "$LOCK" "${LOCK}.stale.$$" 2>/dev/null || true
  mkdir "$LOCK" 2>/dev/null || { echo "[verify] cannot acquire lock" >&2; exit 2; }
fi
printf '%s\n%s\n%s\n' "${AGENT_TAG:-verify}" "$$" "$(date -Iseconds)" > "$LOCK/info"
cleanup(){ mv "$LOCK" "${LOCK}.done.$$" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

fp_now(){ bash utils/rtl_fingerprint.sh 2>/dev/null | head -1; }
FP0=$(fp_now)
echo "[verify] root=$ROOT stages='$STAGES' jobs=$JOBS fp=$FP0 out=$OUT"

declare -a ROWS=()
FAILED=0
STATUS_WORST=0

# row <stage> <status> <detail>
row(){ ROWS+=("$1"$'\t'"$2"$'\t'"$3"); echo "[verify] $1: $2 — $3"; }
gate_fail(){ FAILED=1; [ "$STATUS_WORST" -lt 1 ] && STATUS_WORST=1; }
check_fp(){
  local fp; fp=$(fp_now)
  if [ "$fp" != "$FP0" ]; then
    row "fingerprint" "ABORT" "RTL 指纹变化 $FP0 -> $fp；本轮作废"
    write_summary; exit 8
  fi
}

# ---------- static ----------
stage_static(){
  local log="$OUT/static.log" rc=0
  : >"$log"
  bash utils/rtl_lint.sh >>"$log" 2>&1; local lrc=$?
  local warn errs
  warn=$(grep -oE 'warnings=[0-9]+' logs/lint/latest/report.md 2>/dev/null | tail -1 | cut -d= -f2)
  errs=$(grep -oE 'errors=[0-9]+' logs/lint/latest/report.md 2>/dev/null | tail -1 | cut -d= -f2)
  [ "$lrc" -le 1 ] && [ "${errs:-1}" = "0" ] || { rc=1; }
  bash utils/loop_check.sh >>"$log" 2>&1 || rc=1
  local loops; loops=$(grep -oE 'loops=[0-9]+' logs/loop/latest/report.md 2>/dev/null | tail -1 | cut -d= -f2)
  [ "${loops:-1}" = "0" ] || rc=1
  uv run --no-project python utils/spec_width_check.py >>"$log" 2>&1 || rc=1
  uv run --no-project python utils/timing_budget_check.py >>"$log" 2>&1 || rc=1
  uv run --no-project python utils/gen_sram.py --check >>"$log" 2>&1 || rc=1
  uv run --no-project python utils/check_use_before_decl.py >>"$log" 2>&1 || rc=1
  uv run --no-project python utils/rtl_fwdref_scan.py >>"$log" 2>&1 || rc=1
  local detail="lint errors=${errs:-?} warnings=${warn:-?}; loops=${loops:-?}"
  if [ "$rc" -eq 0 ]; then row static PASS "$detail"; else row static FAIL "$detail"; gate_fail; fi
}

# ---------- unit ----------
stage_unit(){
  local log="$OUT/unit.log"
  bash utils/unit_summary.sh >"$log" 2>&1; local rc=$?
  local tot; tot=$(grep -E '^TOTAL ' logs/unit/latest/summary.txt 2>/dev/null | tail -1)
  local suites pass fail
  suites=$(sed -E 's/.*suites=([0-9]+).*/\1/' <<<"$tot")
  pass=$(sed -E 's/.*PASS=([0-9]+).*/\1/' <<<"$tot")
  fail=$(sed -E 's/.*FAIL=([0-9]+).*/\1/' <<<"$tot")
  local detail="suites=${suites:-?} pass=${pass:-?} fail=${fail:-?}"
  if [ "$rc" -eq 0 ] && [ "${fail:-1}" = "0" ] && [ "${suites:-0}" -ge 51 ]; then
    row unit PASS "$detail"
  else
    row unit FAIL "$detail"; gate_fail
  fi
}

# ---------- directed ----------
stage_directed(){
  local log="$OUT/directed.log"
  bash verification/testcases/directed/run_all.sh --jobs "$JOBS" >"$log" 2>&1; local rc=$?
  local line; line=$(grep -E '\[directed\] PASS=[0-9]+ FAIL=[0-9]+' "$log" | tail -1)
  local pass fail
  pass=$(sed -E 's/.*PASS=([0-9]+).*/\1/' <<<"$line")
  fail=$(sed -E 's/.*FAIL=([0-9]+).*/\1/' <<<"$line")
  local detail="pass=${pass:-?} fail=${fail:-?}"
  if [ "$rc" -eq 0 ] && [ "${fail:-1}" = "0" ] && [ "${pass:-0}" -ge 21 ]; then
    row directed PASS "$detail"
  else
    row directed FAIL "$detail"; gate_fail
  fi
}

# ---------- official (reference only) ----------
stage_official(){
  local log="$OUT/official.log"
  bash utils/run_vendor_tb.sh --local --jobs "$JOBS" >"$log" 2>&1; local rc=$?
  local detail; detail=$(grep -E 'PASS=|FAIL=|BLOCKED=' "$log" | tail -3 | tr '\n' ' ')
  if [ "$rc" -eq 0 ]; then row official PASS "${detail:-rc=0}"; else row official WARN "${detail:-rc=$rc}"; fi
}

# ---------- legacy ----------
stage_legacy(){
  local log="$OUT/legacy.log"
  bash utils/regress_legacy.sh --rebuild --jobs "$JOBS" --vjobs 2 >"$log" 2>&1; local rc=$?
  uv run --no-project python utils/regress_check.py --file logs/regress/latest/regress.md \
      --min-cases 96 --exclusions verification/testcases/legacy/scope_excluded.tsv >>"$log" 2>&1
  local crc=$?
  local detail; detail=$(grep -E 'defects=|cases=' "$log" | tail -1)
  if [ "$crc" -eq 0 ]; then row legacy PASS "${detail:-defects=0}"; else row legacy FAIL "${detail:-rc=$crc}"; gate_fail; fi
}

# ---------- ACT4 ----------
stage_act4(){
  local log="$OUT/act4.log"
  ACT_RTL_JOBS="$ACT_RTL_JOBS" bash verification/testcases/riscv/act4/run_rtl.sh >"$log" 2>&1; local rc=$?
  local sj total fail
  sj=$(find logs/act/rtl -name summary.json -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)
  total=$(jq -r '.total // empty' "$sj" 2>/dev/null)
  fail=$(jq -r '.fail // empty' "$sj" 2>/dev/null)
  local detail="summary=${sj:-none} total=${total:-?} fail=${fail:-?}"
  if [ "$rc" -eq 0 ] && [ "${total:-0}" -ge 246 ] && [ "${fail:-1}" = "0" ]; then
    row act4 PASS "$detail"
  else
    row act4 FAIL "$detail"; gate_fail
  fi
}

# ---------- official RISC-V FP (riscv-tests rv64uf/rv64ud/rv64uzfh) ----------
stage_riscv_fp(){
  local log="$OUT/riscv_fp.log"
  ACT_FP_JOBS="$ACT_FP_JOBS" bash verification/testcases/riscv/fp/run_rtl.sh >"$log" 2>&1; local rc=$?
  local fp_out="${ACT_FP_OUT:-logs/act/rtl/fp}"
  case "$fp_out" in /*) ;; *) fp_out="$ROOT/$fp_out" ;; esac
  local sj="$fp_out/latest/summary.json"
  if [ ! -f "$sj" ]; then
    sj=$(find logs/act/rtl/fp -name summary.json -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)
  fi
  local total fail unsupported
  total=$(jq -r '.total // empty' "$sj" 2>/dev/null)
  fail=$(jq -r '.fail // empty' "$sj" 2>/dev/null)
  unsupported=$(jq -r '.unsupported // empty' "$sj" 2>/dev/null)
  local detail="summary=${sj:-none} total=${total:-?} fail=${fail:-?} unsupported=${unsupported:-?}"
  if [ "$rc" -eq 0 ] && [ "${total:-0}" -ge 34 ] && [ "${fail:-1}" = "0" ] && [ "${unsupported:-1}" = "0" ]; then
    row riscv_fp PASS "$detail"
  else
    row riscv_fp FAIL "$detail"; gate_fail
  fi
}

# ---------- integration ----------
stage_integration(){
  local rc=0 detail=""
  run_case(){ local name=$1 log="$OUT/intg-$1.log"; shift
    local trc=0
    timeout "${INTG_TIMEOUT:-3600}" "$@" >"$log" 2>&1 || trc=$?
    if [ "$trc" -eq 0 ]; then detail+="$name:PASS "
    elif [ "$trc" -eq 124 ]; then rc=1; detail+="$name:TIMEOUT "
    else rc=1; detail+="$name:FAIL "; fi
  }
  run_case cluster  bash verification/tb/integration/cluster/run.sh --no-trace
  run_case cluster_dbg bash verification/tb/integration/cluster/run_debug.sh
  run_case soc_smoke bash verification/tb/integration/soc_smoke/run.sh
  run_case soc      bash verification/tb/integration/soc/run.sh
  run_case soc_sec  bash verification/tb/integration/soc/run_sec.sh
  run_case soc_dbg  bash verification/tb/integration/soc/run_debug.sh
  if [ "$WITH_BOOT" = "1" ]; then
    run_case boot bash utils/run_boot.sh --stage init --max-cycles 150000000
  fi
  if [ "$rc" -eq 0 ]; then row integration PASS "$detail"; else row integration FAIL "$detail"; gate_fail; fi
}

# ---------- coverage ----------
stage_coverage(){
  local log="$OUT/coverage.log" rc=0
  uv run --no-project python utils/functional_coverage.py >>"$log" 2>&1 || rc=1
  local fcov; fcov=$(jq -r '(.covered|tostring)+"/"+(.total|tostring)' verification/coverage/report.json 2>/dev/null)
  COV_SUITES="$COV_SUITES" bash utils/coverage_report.sh --suite "$COV_SUITES" --jobs "$COV_JOBS" >>"$log" 2>&1 || rc=1
  local sj line branch toggle score
  sj=$(find logs/coverage -name summary.json -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)
  score=$(jq -r '.coverage_pct_module_def.score // .coverage_pct.score // empty' "$sj" 2>/dev/null)
  line=$(jq -r '.coverage_pct_module_def.line // empty' "$sj" 2>/dev/null)
  branch=$(jq -r '.coverage_pct_module_def.branch // empty' "$sj" 2>/dev/null)
  toggle=$(jq -r '.coverage_pct_module_def.toggle // empty' "$sj" 2>/dev/null)
  local detail="functional=${fcov:-?} line=${line:-?} branch=${branch:-?} toggle=${toggle:-?} score=${score:-?}"
  # 门：functional 100%，line 100，branch>=95，toggle>=90（waiver 后口径另见 cov_waivers）
  local fnum fden
  fnum=$(cut -d/ -f1 <<<"${fcov:-0/?}"); fden=$(cut -d/ -f2 <<<"${fcov:-0/?}")
  if [ "$rc" -eq 0 ] && [ "${fnum:-0}" = "${fden:-x}" ] && \
     awk -v l="${line:-0}" -v b="${branch:-0}" -v t="${toggle:-0}" 'BEGIN{exit !(l>=100 && b>=95 && t>=90)}'; then
    row coverage PASS "$detail"
  else
    row coverage FAIL "$detail"; gate_fail
  fi
}

# ---------- perf ----------
stage_perf(){
  local log="$OUT/perf.log"
  CORE_MARK_OUT="$OUT/perf" bash utils/run_coremark.sh --dut rtl --iters 10 --no-trace >"$log" 2>&1; local rc=$?
  local cj="$OUT/perf/coremark.json"
  [ -f "$cj" ] || cj=$(find logs/perf/rtl -name coremark.json -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)
  local cycles score crc
  cycles=$(jq -r '.cycles // empty' "$cj" 2>/dev/null)
  score=$(jq -r '.score // .mhz // empty' "$cj" 2>/dev/null)
  crc=$(jq -r '.crc_ok // empty' "$cj" 2>/dev/null)
  local detail="cycles=${cycles:-?} score=${score:-?} crc_ok=${crc:-?} ST9>=${PERF_ST9_TARGET} SC-1-11>=${PERF_SC_TARGET}"
  if [ "$rc" -eq 0 ] && [ "${crc:-false}" = "true" ] && \
     awk -v s="${score:-0}" -v t="$PERF_ST9_TARGET" 'BEGIN{exit !(s>=t)}'; then
    row perf PASS "$detail"
  else
    row perf FAIL "$detail"; gate_fail
  fi
}

write_summary(){
  local md="$OUT/summary.md" js="$OUT/summary.json"
  {
    echo "# verification summary — $STAMP"
    echo
    echo "- root: \`$ROOT\`"
    echo "- stages: \`$STAGES\`"
    echo "- rtl_fingerprint: \`$FP0\`"
    echo "- overall: $([ "$FAILED" -eq 0 ] && echo PASS || echo FAIL)"
    echo
    echo "| stage | status | detail |"
    echo "|---|---|---|"
    local r; for r in "${ROWS[@]}"; do
      IFS=$'\t' read -r s st d <<<"$r"
      printf '| %s | %s | %s |\n' "$s" "$st" "${d//|/\\|}"
    done
    echo
    echo "日志目录: \`$OUT\`"
  } >"$md"
  {
    printf '{\n  "stamp": "%s",\n  "rtl_fingerprint": "%s",\n  "overall": %s,\n  "stages": [\n' \
      "$STAMP" "$FP0" "$([ "$FAILED" -eq 0 ] && echo true || echo false)"
    local first=1 r; for r in "${ROWS[@]}"; do
      IFS=$'\t' read -r s st d <<<"$r"
      [ $first -eq 0 ] && printf ',\n'; first=0
      jq -cn --arg s "$s" --arg st "$st" --arg d "$d" '{stage:$s,status:$st,detail:$d}'
    done
    printf '\n  ]\n}\n'
  } >"$js"
  echo "[verify] summary: $md"
}

for s in $STAGES; do
  case "$s" in
    static)      stage_static ;;
    unit)        stage_unit ;;
    directed)    stage_directed ;;
    official)    stage_official ;;
    legacy)      stage_legacy ;;
    act4)        stage_act4 ;;
    riscv_fp)    stage_riscv_fp ;;
    integration) stage_integration ;;
    coverage)    stage_coverage ;;
    perf)        stage_perf ;;
    *) echo "[verify] unknown stage: $s" >&2; exit 2 ;;
  esac
  check_fp
done

write_summary
exit "$FAILED"
