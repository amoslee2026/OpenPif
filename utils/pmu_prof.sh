#!/usr/bin/env bash
# pmu_prof.sh — 用真核 PMU（mhpmcounter3..10）做性能瓶颈分析，并与 TB 探针交叉验证
#
# 一次运行做三件事：
#   1) 构建/运行 verification/testcases/directed/pmu_prof（CoreMark i<N> + PMU 编程/抓取，
#      同 models/model_v2/cmd/coremark 的 S-ELF 源与 flags，只换 crt0 与 --wrap 钩子）；
#   2) 解析 mhpmcounter3..10 + mcycle/minstret，输出「事件 / 计数 / 每千指令 / 每拍」；
#   3) 同轮打开 TB 探针 `+wh2 +fe3 +lu`，逐项对照 PMU 读数（见 utils/pmu_prof.py 判据）。
#
# 产物（默认 logs/perf/pmu/<UTC 时间戳>/；子代理可用 WBS_LOG_DIR 覆盖）:
#   pmu.csv          计数表（cm_window = CoreMark 计时窗口；full = 整轮）
#   pmu_xcheck.csv   交叉验证表（一致 / 语义不同 / 不一致）
#   run/sim.log      TB stdout（含 [pmu]/[wh2]/[lu]/[pmu-dedup]、UART 回显）
#   run/result.json  run_core_rtl 的 status/cycles/retired/crc
#   run/mem.dump     harness +dump（PMU 快照在 0x8000_1800 的 Device 页）
#
# 退出码: 0 = 8 个事件计数器都非 0 且无「不一致」；1 = 有 0 计数/不一致；2 = 用法或环境错误。
#
# 用法:
#   bash utils/pmu_prof.sh                       # 默认 CoreMark i10，真核 Verilator
#   bash utils/pmu_prof.sh --iters 1             # 快速档（探针口径不变）
#   bash utils/pmu_prof.sh --no-build            # 复用已有 ELF
#   bash utils/pmu_prof.sh --elf /path/x.elf     # 自带 ELF（不做构建；仍要求 0x8000_1800 快照）
#   bash utils/pmu_prof.sh --out DIR --trace     # 指定输出目录 / 保留退休 trace
#   bash utils/pmu_prof.sh --jobs 4 --threads 8  # Verilator 并行
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2

ITERS=${PMU_PROF_ITERS:-10}
MEM_LATENCY=${PMU_PROF_MEM_LATENCY:-1}
JOBS=${PMU_PROF_JOBS:-4}
THREADS=${PMU_PROF_THREADS:-8}
MAX_CYCLES=${PMU_PROF_MAX_CYCLES:-20000000}
ELF=""
NO_BUILD=0
TRACE=0
OUT=""
STAMP=$(date -u +%Y%m%dT%H%M%SZ)

usage() {
    awk 'NR==1{next} /^set -uo/{exit} {sub(/^# ?/,""); print}' "$0"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --coremark)   : ;;                    # 默认模式（保留显式开关）
        --elf)        ELF=$2; NO_BUILD=1; shift 2 ;;
        --iters)      ITERS=$2; shift 2 ;;
        --mem-latency) MEM_LATENCY=$2; shift 2 ;;
        --max-cycles) MAX_CYCLES=$2; shift 2 ;;
        --jobs)       JOBS=$2; shift 2 ;;
        --threads)    THREADS=$2; shift 2 ;;
        --out)        OUT=$2; shift 2 ;;
        --no-build)   NO_BUILD=1; shift ;;
        --trace)      TRACE=1; shift ;;
        --rebuild)    NO_BUILD=0; shift ;;
        -h|--help)    usage; exit 0 ;;
        *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
    esac
done
case "$ITERS" in ''|*[!0-9]*) echo "--iters 必须是非负整数" >&2; exit 2 ;; esac

[ -n "$OUT" ] || OUT=${WBS_LOG_DIR:-$ROOT/logs/perf/pmu/$STAMP}
mkdir -p "$OUT/run"

# ---- ELF：默认构建 pmu_prof（CoreMark i<ITERS> + PMU 钩子）-------------------
if [ "$NO_BUILD" -eq 0 ]; then
    echo "[pmu_prof] 构建 ELF（ITERATIONS=$ITERS）..."
    ITERATIONS=$ITERS bash verification/testcases/directed/pmu_prof/build.sh || exit 2
    ELF=$ROOT/verification/testcases/directed/pmu_prof/build/pmu_coremark_i$ITERS.elf
fi
[ -n "$ELF" ] || { echo "未指定 ELF" >&2; exit 2; }
[ -f "$ELF" ] || { echo "ELF 不存在: $ELF" >&2; exit 2; }

# ---- 真核 RTL 文件清单（包文件优先，其余按路径排序）------------------------
[ -f verification/tb/core/openpif_core_dut_rtl.sv ] || { echo "缺 verification/tb/core/openpif_core_dut_rtl.sv" >&2; exit 2; }
RTL_FILES=$( { find rtl -name '*_pkg.sv' | sort
               find rtl -name '*.sv' ! -name '*_pkg.sv' | sort; } )
[ -n "$RTL_FILES" ] || { echo "rtl/ 下没有 .sv" >&2; exit 2; }

RTL_FP=$(bash utils/rtl_fingerprint.sh 2>/dev/null | head -1 || true)
ELF_SHA=$(sha256sum "$ELF" | cut -d' ' -f1)
echo "[pmu_prof] iters=$ITERS elf=$ELF"
echo "[pmu_prof] elf_sha256=$ELF_SHA"
[ -n "$RTL_FP" ] && echo "[pmu_prof] rtl_fingerprint=$RTL_FP"
echo "[pmu_prof] out=$OUT"

# ---- 运行（同轮打开探针；PMU 快照靠 +dump 从 Device 页读回）----------------
ARGS=(--elf "$ELF" --max-cycles "$MAX_CYCLES" --mem-latency "$MEM_LATENCY"
      --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$RTL_FILES"
      --jobs "$JOBS" --threads "$THREADS"
      --tohost-expect "$((ITERS + 1))" --min-retired 10000
      --log-dir "$OUT/run" --dump "$OUT/run/mem.dump"
      --plusarg +wh2 --plusarg +fe3 --plusarg +lu)
[ "$TRACE" -eq 1 ] || ARGS+=(--no-trace)

if ! bash utils/run_core_rtl.sh "${ARGS[@]}"; then
    echo "[pmu_prof] REFUSE: 仿真未 pass（详见 $OUT/run/sim.log）" >&2
    exit 1
fi

# ---- 解析 + 交叉验证 -------------------------------------------------------
python3 utils/pmu_prof.py --sim "$OUT/run/sim.log" --result "$OUT/run/result.json" \
    --dump "$OUT/run/mem.dump" --iters "$ITERS" --outdir "$OUT" --csv "$OUT/pmu.csv" \
    --rtl-fp "$RTL_FP"
rc=$?
echo "[pmu_prof] 产物: $OUT/pmu.csv  $OUT/pmu_xcheck.csv  $OUT/run/{sim.log,result.json,mem.dump}"
exit $rc
