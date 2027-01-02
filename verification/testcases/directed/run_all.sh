#!/usr/bin/env bash
# run_all.sh — 定向用例回归（verification/testcases/directed 的自研用例）
#
# 每个用例目录自带 <case>.s + build.sh + run.sh + args.txt：
#   · build.sh：官方口径构建（crt0_hp.s + linker_hp.lcf，见 utils/build_vendor_case.sh）
#   · run.sh  ：utils/run_directed_case.sh → official TB（本机 Verilator，与 coverage 通道同一 TB）
#   · args.txt：PLIC/调试类用例的 plusarg 注入串（coverage 通道读同一份）
#
# 用法:
#   bash verification/testcases/directed/run_all.sh              # 默认 21 例（见 GATE_CASES）
#   bash verification/testcases/directed/run_all.sh --jobs 4
#   bash verification/testcases/directed/run_all.sh --cases "plic_meip wfi_wake"
#   bash verification/testcases/directed/run_all.sh --all        # 目录下所有带 run.sh 的用例
# 退出码: 0 = 全 PASS；1 = 有 FAIL；2 = 用法。
#
# 说明：这里的 CASES 是**门**口径（sanity_merge.sh 的 directed 分支读同一个列表），
# 新增用例要同时出现在这里；`--all` 只用于人工全量跑，不作为门。
set -uo pipefail
SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/../../.." && pwd) || exit 2
cd "$ROOT" || exit 2
DIR=verification/testcases/directed

# 门内清单（按参考 TB 全量例域对齐，见 reports/experiment/coverage-extend-20261208.md）
#   plic_meip : plic_int（M context）
#   plic_seip : plic_int（S context + mideleg 委托）
#   wfi_wake  : sleep（WFI + 外部中断唤醒）
#   debug_dm  : debug（JTAG→DTM→DMI→DM 全链路自检）
#   csr_hpm   : CSR 边界（HPM 计数器 + counteren 授权链）
#   csr_ro_matrix : CSR 整表读矩阵（架构 + 厂商 CSR 逐个读，等价官方 `csr` 用例）
#   fp_matrix : F/D 浮点整族（add/fma/mul/div/sqrt/cvt/比较/访存/舍入，等价官方 `ISA_FP`）
#   mmu_ad    : MMU 边界（Sv39 A/D 缺失 page fault）
#   l2cmo     : cache_op / ISA_THEAD（th.*cache.* 三级维护 + 数据回读）
#   l2_evict  : L2 满组淘汰（同 set 17 行 = 16 路 + 1 次强制淘汰；脏行写回后回读）
#   l2_evict_bd : 同上边界（18 路 + 混合读写）
#   zawrs_svinval : Zawrs（wrs.nto/sto 正/负向、S 态）+ Svinval（sinval.vma 旧映射
#                   失效、sfence.w.inval/sfence.inval.ir、TVM=1 ⇒ cause 2）
#   vf_illegal    : OPFVV/OPFVF 未实现 ⇒ cause 2 + mtval=编码 + 无副作用（整数向量回归）
GATE_CASES="plic_meip plic_seip wfi_wake debug_dm csr_hpm csr_ro_matrix mmu_ad l2cmo l2_evict l2_evict_bd fp_matrix exc_matrix csr_illegal csr_edge cache_pressure bpu_recovery amo_sc_fail rvv_alu fsm_sweep fp_special zawrs_svinval vf_illegal"

CASES=$GATE_CASES
JOBS=${DIRECTED_JOBS:-4}
ALL=0
while [ $# -gt 0 ]; do
    case "$1" in
        --cases) CASES=$2; shift 2 ;;
        --cases=*) CASES=${1#*=}; shift ;;
        --jobs) JOBS=$2; shift 2 ;;
        --jobs=*) JOBS=${1#*=}; shift ;;
        --all) ALL=1; shift ;;
        -h|--help) sed -n '2,20p' "$SELF"; exit 0 ;;
        *) echo "usage: $0 [--cases \"a b\"] [--jobs N] [--all]" >&2; exit 2 ;;
    esac
done
if [ "$ALL" = 1 ]; then
    CASES=$(find "$DIR" -mindepth 2 -maxdepth 2 -name run.sh -printf '%h\n' | xargs -n1 basename | sort | tr '\n' ' ')
fi

OUT=${DIRECTED_OUT:-logs/directed/run-$(date +%Y%m%dT%H%M%SZ)}
mkdir -p "$OUT"
echo "[directed] cases=[$CASES] jobs=$JOBS out=$OUT"

run_one(){
    local c=$1
    local log="$OUT_DIR/$c.log"
    if bash "verification/testcases/directed/$c/run.sh" > "$log" 2>&1; then
        echo "PASS $c"
    else
        echo "FAIL $c（$log）"
    fi
}
export -f run_one
OUT_DIR=$OUT
export OUT_DIR

printf '%s\n' $CASES | xargs -P "$JOBS" -I{} bash -c 'run_one "$@"' _ {} | tee "$OUT/summary.txt"
n_pass=$(grep -c '^PASS ' "$OUT/summary.txt" || true)
n_fail=$(grep -c '^FAIL ' "$OUT/summary.txt" || true)
echo "[directed] PASS=$n_pass FAIL=$n_fail（$OUT）"
# 覆盖统计随回归一起做：功能覆盖点按最新 directed 日志自动判定。
if [ "$n_fail" = 0 ] && [ -f utils/functional_coverage.py ]; then
    if command -v uv >/dev/null 2>&1; then
        uv run --no-project python utils/functional_coverage.py --no-fail | tee "$OUT/functional_coverage.txt" || true
    else
        python3 utils/functional_coverage.py --no-fail | tee "$OUT/functional_coverage.txt" || true
    fi
    cp -f verification/coverage/report.md "$OUT/functional_coverage.md" 2>/dev/null || true
fi
[ "$n_fail" = 0 ] || exit 1
exit 0
