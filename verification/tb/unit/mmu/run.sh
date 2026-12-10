#!/usr/bin/env bash
# verification/tb/unit/mmu/run.sh — MMU/DTLB 单元 + 集成回归（Verilator --binary --timing，确定性）
#
# 用法: bash verification/tb/unit/mmu/run.sh [tb_name ...]
#   缺省跑 verification/tb/unit/mmu 下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/。
#   退出码 0 仅当所有 TB 打印 "TB <name>: PASS n, FAIL 0"。
#   证据: logs/mmu/latest/sv39.json（Sv39 覆盖面、A/D、权限故障、sfence 计数）。
#   落盘路径: 主 session 写 latest/（SC 读取点，路径与旧版逐字一致）；子代理设
#   WBS_LOG_SCOPE=W3 WBS_LOG_ID=T-MEM 时落 logs/mmu/W3/T-MEM/sv39.json；MMU_OUT 可显式覆盖。
#
# 依赖：verilator（>= 5.0，需 --binary 与 --timing）、python3（写 JSON）。
# 默认 build/log 目录在设 WBS_LOG_ID 时加 -<id> 后缀（并行 agent 互不覆盖）；BUILD_DIR 可显式覆盖。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
if [ -n "${WBS_LOG_ID:-}" ]; then
  ID_SUFFIX="-$(printf '%s' "$WBS_LOG_ID" | tr -c 'A-Za-z0-9._-' '-')"
else
  ID_SUFFIX=""
fi
BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX}"
RTL="$ROOT/rtl"
JOBS=$(nproc 2>/dev/null || echo 2)
if [ -n "${MMU_OUT:-}" ]; then
  LOGDIR=$MMU_OUT
else
  LOGDIR=$(python3 "$ROOT/utils/wbs_log.py" dir mmu --per-agent) || exit 2
fi
cd "$ROOT"    # utils/wbs_log.py 输出 repo-relative 路径，统一在仓根解析

COMMON=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
  "$RTL/mmu/openpif_mmu_pkg.sv"
)
MEM=(
  "$RTL/mem/openpif_sram_model.sv"
  "$RTL/mem/openpif_sram_l2tlb.sv"
)
# uTLB 项阵列由 rtl/mem 生成（MMU_ITLB / MMU_DTLB / MMU_L2TLB_SIZE）
MMU_UTLB=(
  "$RTL/mem/openpif_sram_itlb.sv"
  "$RTL/mem/openpif_sram_dtlb.sv"
  "$RTL/mmu/openpif_mmu_pma.sv"
  "$RTL/mmu/openpif_itlb.sv"
  "$RTL/mmu/openpif_dtlb.sv"
)
MMU_ALL=(
  "${MMU_UTLB[@]}"
  "$RTL/mem/openpif_sram_l2tlb_size.sv"
  "$RTL/mmu/openpif_l2tlb.sv"
  "$RTL/mmu/openpif_ptw.sv"
  "$RTL/mmu/openpif_tlb_inval.sv"
  "$RTL/mmu/openpif_mmu_top.sv"
)

if [ "$#" -gt 0 ]; then
  TBS=("$@")
else
  TBS=()
  for f in "$HERE"/tb_*.sv; do
    TBS+=("$(basename "$f" .sv)")
  done
  # 口径钉子（见 tb_ptw.sv 文件头）：同一份 tb_ptw 再用 `-DQY_MMU_NLAD_FAULT=1`
  # 编译一遍，钉住「非叶 A/D/U 报 fault」的开关态，防止有人按旧口径把断言改回去。
  TBS+=(tb_ptw_nlad)
fi

# TB 名 → 源文件 / top module / 编译期宏（默认与 TB 同名、无宏）
tb_file() {
  case "$1" in
    tb_ptw_nlad) echo "tb_ptw" ;;
    *)           echo "$1" ;;
  esac
}
tb_top() {
  case "$1" in
    tb_ptw_nlad) echo "tb_ptw" ;;
    *)           echo "$1" ;;
  esac
}
tb_defs() {
  case "$1" in
    tb_ptw_nlad) echo "-DQY_MMU_NLAD_FAULT=1" ;;
    *)           echo "" ;;
  esac
}

tb_sources() {
  case "$1" in
    tb_ptw|tb_ptw_nlad)
                 echo "${COMMON[*]} $RTL/mmu/openpif_ptw.sv" ;;
    tb_tlb)      echo "${COMMON[*]} $RTL/mem/openpif_sram_model.sv ${MMU_UTLB[*]}" ;;
    tb_l2tlb)    echo "${COMMON[*]} ${MEM[*]} $RTL/mem/openpif_sram_l2tlb_size.sv \
                       $RTL/mmu/openpif_l2tlb.sv" ;;
    tb_mmu_top)  echo "${COMMON[*]} ${MEM[*]} ${MMU_ALL[*]}" ;;
    tb_mmu_sv39) echo "${COMMON[*]} ${MEM[*]} ${MMU_ALL[*]}" ;;
    tb_mmu_priv) echo "${COMMON[*]} ${MEM[*]} ${MMU_ALL[*]}" ;;
    tb_dtlb_lsu) echo "${COMMON[*]} ${MEM[*]} ${MMU_ALL[*]} \
                       $RTL/mmu/openpif_lsu_dtlb_ports.sv" ;;
    *)           echo "" ;;
  esac
}

mkdir -p "$BUILD" "$LOGDIR"

pass=0
fail=0
total_checks=0
declare -a FAILED

# 每个 TB 的 CASE 计数落到 build/<tb>.cases（name=value 行）
for tb in "${TBS[@]}"; do
  src="$HERE/$(tb_file "$tb").sv"
  if [ ! -f "$src" ]; then
    echo "MISSING $tb"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  srcs=$(tb_sources "$tb")
  if [ -z "$srcs" ]; then
    echo "SKIP $tb (unknown TB)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  obj="$BUILD/$tb"
  log="$BUILD/$tb.log"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  if ! verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-UNUSEDPARAM \
        -I"$ROOT" \
        -Wno-DECLFILENAME -Wno-TIMESCALEMOD --language 1800-2017 \
        --top-module "$(tb_top "$tb")" -Mdir "$obj" -o "$tb" \
        $(tb_defs "$tb") $srcs "$src" > "$log" 2>&1; then
    echo "BUILD-FAIL $tb (see $log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  if ! timeout 300 "$obj/$tb" >> "$log" 2>&1; then
    echo "RUN-FAIL $tb (see $log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  np=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\1/p' "$log" | tail -1)
  nf=$(sed -nE 's/.*PASS ([0-9]+), FAIL ([0-9]+).*/\2/p' "$log" | tail -1)
  if [ -z "$np" ] || [ -z "$nf" ]; then
    echo "NO-RESULT $tb (see $log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  sed -nE 's/^CASE ([a-zA-Z0-9_]+)=([0-9]+)$/\1=\2/p' "$log" > "$BUILD/$tb.cases"
  if grep -q '^FAIL ' "$log"; then
    grep '^FAIL ' "$log" | sed "s/^/  [$tb] /"
  fi
  total_checks=$((total_checks + np + nf))
  echo "TB $tb: PASS $np, FAIL $nf"
  if [ "$nf" -ne 0 ]; then
    fail=$((fail + 1))
    FAILED+=("$tb")
  else
    pass=$((pass + 1))
  fi
done

echo "mmu unit: pass=$pass fail=$fail checks=$total_checks"

# ---- 证据 JSON：logs/mmu/latest/sv39.json ----------------------------------
if [ "$fail" -eq 0 ]; then STATUS="pass"; else STATUS="fail"; fi
MMU_BUILD="$BUILD" MMU_LOGDIR="$LOGDIR" MMU_STATUS="$STATUS" \
MMU_PASS="$pass" MMU_FAIL="$fail" MMU_CHECKS="$total_checks" \
python3 - "$@" <<'PY'
import json, os, glob

build = os.environ["MMU_BUILD"]
outdir = os.environ["MMU_LOGDIR"]
agg_keys = ["pages_4k", "pages_2m", "pages_1g", "ad_update",
            "permission_faults", "sfence_asid", "pte_reads", "pte_amos"]

tbs = {}
cases = {}
for path in sorted(glob.glob(os.path.join(build, "*.cases"))):
    name = os.path.basename(path)[:-6]
    c = {}
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or "=" not in line:
                continue
            k, v = line.split("=", 1)
            c[k] = int(v)
    cases[name] = c

for path in sorted(glob.glob(os.path.join(build, "*.log"))):
    name = os.path.basename(path)[:-4]
    np = nf = None
    with open(path, errors="replace") as f:
        for line in f:
            if "PASS " in line and ", FAIL " in line:
                try:
                    seg = line.split("PASS ", 1)[1]
                    np = int(seg.split(",", 1)[0])
                    nf = int(seg.split("FAIL ", 1)[1].split()[0])
                except (IndexError, ValueError):
                    pass
    if np is not None:
        tbs[name] = {"pass": np, "fail": nf}

doc = {
    "status": os.environ["MMU_STATUS"],
    "generated_by": "verification/tb/unit/mmu/run.sh",
    "nominal_period_ps": 667,
    "totals": {
        "tbs": len(tbs),
        "pass": int(os.environ["MMU_PASS"]),
        "fail": int(os.environ["MMU_FAIL"]),
        "checks": int(os.environ["MMU_CHECKS"]),
    },
    "tbs": tbs,
    "cases": cases,
}
for k in agg_keys:
    doc[k] = sum(c.get(k, 0) for c in cases.values())

os.makedirs(outdir, exist_ok=True)
with open(os.path.join(outdir, "sv39.json"), "w") as f:
    json.dump(doc, f, indent=2, sort_keys=True)
    f.write("\n")
print("wrote", os.path.join(outdir, "sv39.json"))
PY

if [ "$fail" -ne 0 ]; then
  printf 'failed: %s\n' "${FAILED[*]}"
  echo "RESULT: FAILURES"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
