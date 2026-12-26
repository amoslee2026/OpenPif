#!/usr/bin/env bash
# coverage_report.sh — VCS 全树覆盖率（line+cond+tgl+fsm+branch）+ URG 合并报告。
#
# 做什么
#   1) 本机生成用例镜像（vendor19 用 verification/tb/vendor/build_case.sh；ext 用
#      run_vendor_ext.sh --build-only；act 用 verification/tb/vendor/elf2hex.py 展开既有 ELF）；
#   2) 一次 VCS `-cm` 编译（core 级 TB tb_vendor_core）+ 每例独立 `-cm_dir` 仿真；
#      csr 单元套件单独编译（不同 top）；
#   3) URG 按 design 分组合并（core：design vdb + 用例 vdb + unit vdb；csr：单元
#      TB 各自独立 design，单独一份报告），产出 HTML/dashboard 与文本报告；
#      多 design 合并用 `-lca -flex_merge modules`：模块定义级取并集，行/分支/FSM
#      按「任一 TB 覆盖即算覆盖」计，unit 只补覆盖、不因为新 design 改口径；
#   4) 解析 URG 文本报告生成 `uncovered.tsv`（file/line/type/count/item），供
#      「补 directed 用例」阶段直接消费。
#
# 套件（--suite，逗号分隔；all = vendor19+ext+act+directed）
#   csr         CSR 单元 6 个 TB（verification/tb/unit/csr）——独立 top/design，单独一份报告
#               （主报告目录下 csr/ 子报告）
#   vendor19  厂商 SMART 全量例（verification/tb/vendor/cases，crt0_hp.s + linker_hp.lcf）
#   ext         补充 10 例（verification/tb/vendor/ext_cases，XThead/RVV/CSR 边界）
#   act         riscv-tests ELF（默认 $QY_RISCV_TESTS/isa/*-p-*）；ACT4 生成集用
#               --act-elfs DIR 指定。核级 TB 不判 ACT PASS/FAIL，只收覆盖率。
#   directed    自研定向用例（verification/testcases/directed/<case>/*.elf，先跑各例
#               build.sh 刷新）。每例 plusarg 取 <case>/<elf>.args 或 <case>/args.txt
#               （PLIC/调试类用例靠它注入 +plic_src/+dbg_case，与 run.sh 同源）。
#   unit        verification/tb/unit/<block>/ 的单元 TB（默认 17 个 block 的既有用例，见
#               unit_tbs_for_block）。每个 TB 独立 VCS `-cm` 编译+仿真，vdb 与
#               core 报告 `-flex_merge modules` 合并：unit 覆盖过的行/分支/FSM
#               在模块定义级取并集。`--unit-blocks a,b` 只跑指定 block；
#               `--unit-all` 跑 block 下全部 tb_*.sv（默认是精选表，跳过只覆盖
#               core 未实例化模块、或 VCS 无法编译的 TB）。
#
# 用法
#   bash utils/coverage_report.sh --suite all,unit            # 全量 + unit 合并
#   bash utils/coverage_report.sh --suite vendor19 --max-cases 10
#   bash utils/coverage_report.sh --suite csr                 # 兼容旧默认
#   bash utils/coverage_report.sh --suite unit --unit-blocks bpu,frontend
#   bash utils/coverage_report.sh --suite act --act-elfs /path/to/act4-elfs
#   bash utils/coverage_report.sh --no-submit                 # 只生成 job.sh/用例表
#
# 关键环境变量
#   COV_RROOT      远端工作目录（默认 ${EDA_WORKROOT:-$HOME/eda/<EDA_USER>}/${EDA_PROJ_DIR:?set EDA_PROJ_DIR}/vcs/cov-<TS>；
#                  远端节点 的 /home 已满，不要指到 /home 下）
#   COV_JOBS       并行仿真实例数（默认 8）
#   COV_UNIT_JOBS  unit TB 并行编译数（默认 4；每个 VCS 编译独立 cwd）
#   COV_MAX_CYCLES official/ext 每例周期上限（默认 0x20000；-cm 下够覆盖稳态路径）
#   COV_ACT_MAX_CYCLES act 每例周期上限（默认 0x4000）
#   COV_WAIVERS    覆盖豁免台账（同 --waivers）；给出时额外产出 waiver_report.json
#                  （豁免前后两套 line/branch/fsm 百分比，口径见 utils/cov_waivers.py）
#   COV_EXCLUDE_MEM=0  不排除 rtl/mem/*（默认排除：那是仿真用 SRAM 行为模型，
#                      非可综合设计 RTL；其 toggle 会把全树口径淹没）
#
# 产物
#   logs/coverage/run-<TS>/{build,img,unit,cases.tsv,job.sh,*.log}
#   logs/coverage/run-<TS>/report/{index.html,dashboard.html,*.txt,summary.json,uncovered.tsv}
#   logs/coverage/latest/  ← report 的镜像（SC-1-08 入口：latest/index.html）
# 退出码: 0 = 报告生成；1 = 无 URG 报告；3 = 环境/提交失败。
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
[ -f "$SELF" ] || SELF=$0
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
. utils/paths.sh 2>/dev/null || true

HOST=${COV_HOST:-${EDA_NODE:-远端节点}}
QUEUE=${QUEUE:-rhel8}
N=${N:-2}
MEM=${MEM:-8000}
CM="line+cond+tgl+fsm+branch"
SUITES=${COV_SUITES:-csr}
JOBS=${COV_JOBS:-8}
UNIT_JOBS=${COV_UNIT_JOBS:-4}
UNIT_BLOCKS=${COV_UNIT_BLOCKS:-}
UNIT_ALL=${COV_UNIT_ALL:-0}
# 覆盖率口径的周期上限：TB 用 `%d` 解析 plusarg，0x 前缀会被当 0（= 默认 50M）。
# `-cm` 下核级仿真只有数百~数千 cycles/s，50M 跑不完；这里按「够走完绝大多数
# 用例的稳态路径」取值，PASS/FAIL 判定属于 run_vendor_tb.sh（见 summary limitations）。
MAX_CYCLES=${COV_MAX_CYCLES:-0x20000}
ACT_MAX_CYCLES=${COV_ACT_MAX_CYCLES:-0x4000}
# 自研定向用例的周期上限（比 official 略宽：PLIC/JTAG 调试序列要等注入/扫描）
DIRECTED_MAX_CYCLES=${COV_DIRECTED_MAX_CYCLES:-0x30000}
MAX_CASES=${COV_MAX_CASES:-0}
CASES_FILTER=${COV_CASES:-}
CASE_TIMEOUT=${COV_CASE_TIMEOUT:-900}
EXCLUDE_MEM=${COV_EXCLUDE_MEM:-1}
ACT_ELF_DIR=${COV_ACT_ELF_DIR:-}
TS=$(date +%Y%m%dT%H%M%SZ)
OUT=${OUT:-logs/coverage/run-$TS}
REPORT=$OUT/report
LATEST=logs/coverage/latest
OUT_SET=0
SUBMIT=1
WAIVERS=${COV_WAIVERS:-}
TIMEOUT=${COV_TIMEOUT:-7200}

while [ $# -gt 0 ]; do
    case "$1" in
        --suite|--suites) SUITES=${2//,/ }; shift 2 ;;
        --suite=*|--suites=*) SUITES=${1#*=}; SUITES=${SUITES//,/ }; shift ;;
        --cases) CASES_FILTER=$2; shift 2 ;;
        --cases=*) CASES_FILTER=${1#--cases=}; shift ;;
        --max-cases) MAX_CASES=$2; shift 2 ;;
        --max-cases=*) MAX_CASES=${1#--max-cases=}; shift ;;
        --max-cycles) MAX_CYCLES=$2; shift 2 ;;
        --max-cycles=*) MAX_CYCLES=${1#--max-cycles=}; shift ;;
        --act-max-cycles) ACT_MAX_CYCLES=$2; shift 2 ;;
        --act-max-cycles=*) ACT_MAX_CYCLES=${1#--act-max-cycles=}; shift ;;
        --act-elfs) ACT_ELF_DIR=$2; shift 2 ;;
        --act-elfs=*) ACT_ELF_DIR=${1#--act-elfs=}; shift ;;
        --jobs) JOBS=$2; shift 2 ;;
        --jobs=*) JOBS=${1#--jobs=}; shift ;;
        --unit-blocks) UNIT_BLOCKS=${2//,/ }; shift 2 ;;
        --unit-blocks=*) UNIT_BLOCKS=${1#*=}; UNIT_BLOCKS=${UNIT_BLOCKS//,/ }; shift ;;
        --unit-all) UNIT_ALL=1; shift ;;
        --out) OUT=$2; REPORT=$OUT/report; OUT_SET=1; shift 2 ;;
        --out=*) OUT=${1#--out=}; REPORT=$OUT/report; OUT_SET=1; shift ;;
        --timeout) TIMEOUT=$2; shift 2 ;;
        --timeout=*) TIMEOUT=${1#--timeout=}; shift ;;
        --waivers) WAIVERS=$2; shift 2 ;;
        --waivers=*) WAIVERS=${1#--waivers=}; shift ;;
        --no-submit) SUBMIT=0; shift ;;
        -h|--help) sed -n '2,54p' "$0"; exit 0 ;;
        *) echo "[coverage] 未知参数: $1" >&2; exit 2 ;;
    esac
done

# 自定义 --out 时不要把结果灌进共享的 logs/coverage/latest（避免覆盖正式统计）
[ "$OUT_SET" = 1 ] && LATEST=$OUT/latest

log(){ printf '[coverage] %s\n' "$*" >&2; }

# TB 用 `$value$plusargs("max_cycles=%d")` 解析：0x... 会被当成 0（= 默认 50M），
# 所以统一转十进制再写进用例表。
MAX_CYCLES=$(python3 -c "import sys; print(int(sys.argv[1], 0))" "$MAX_CYCLES") \
    || { log "非法 --max-cycles: $MAX_CYCLES"; exit 2; }
ACT_MAX_CYCLES=$(python3 -c "import sys; print(int(sys.argv[1], 0))" "$ACT_MAX_CYCLES") \
    || { log "非法 --act-max-cycles: $ACT_MAX_CYCLES"; exit 2; }

# ---- 套件规范化 -------------------------------------------------------------
SUITE_LIST=()
for s in $SUITES; do
    case "$s" in
        all) for x in vendor19 ext act directed; do SUITE_LIST+=("$x"); done ;;
        csr|vendor19|ext|act|directed|unit) SUITE_LIST+=("$s") ;;
        *) log "未知套件 '$s'（csr|vendor19|ext|act|directed|unit|all）"; exit 2 ;;
    esac
done
declare -A _seen=()
UNIQ=()
for s in "${SUITE_LIST[@]}"; do
    [ -n "${_seen[$s]+x}" ] && continue
    _seen[$s]=1; UNIQ+=("$s")
done
SUITE_LIST=("${UNIQ[@]}")
[ ${#SUITE_LIST[@]} -gt 0 ] || { log "套件为空"; exit 2; }
has_suite(){ local s; for s in "${SUITE_LIST[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }

CORE_SUITES=()
for s in "${SUITE_LIST[@]}"; do
    { [ "$s" = vendor19 ] || [ "$s" = ext ] || [ "$s" = act ] || [ "$s" = directed ]; } && CORE_SUITES+=("$s")
done
CSR=0; has_suite csr && CSR=1
UNIT=0; has_suite unit && UNIT=1

mkdir -p "$OUT" "$REPORT" "$OUT/img" "$OUT/args" "$OUT/unit" "$OUT/build" "$LATEST"
BUILD_T0=$(date +%s)

# ---- unit 套件：block -> 精选 TB ------------------------------------------
# 精选口径：优先选能覆盖 plan/coverage_waivers.tsv 中 (b) 类聚类（bpu/ras/
# rob/loopbuf/pc_gen/hist/btb/lsu/l2/mmu/...）的既有 TB；跳过只覆盖 core 未实例化
# 模块的 TB（如 tb_l2_ecc：openpif_l2_ecc 不在 core 设计里，VCS 还会拒绝其
# output 端口函数用于连续赋值），以及 mutation/等价性自检里不驱动 DUT 的副本。
unit_tbs_for_block(){
    case "$1" in
        bpu)      echo "tb_openpif_hist tb_openpif_btb tb_openpif_ras tb_openpif_tage tb_openpif_ittage tb_openpif_ubtb tb_openpif_fastjump tb_openpif_bpu_top" ;;
        frontend) echo "tb_pc_gen tb_loopbuf tb_ibuf tb_l1i_tagw tb_fetch_top tb_redirect tb_loop_fill tb_trap_split tb_fence_inval tb_icache_miss tb_ftq_kill" ;;
        rename)   echo "tb_openpif_rob tb_openpif_rename_top tb_openpif_rat tb_openpif_freelist tb_openpif_sq_fifo tb_r6_credit" ;;
        lsu)      echo "tb_lsu_top tb_lq tb_l1d tb_l1d_cmo tb_l1d_ecc tb_amo tb_st_fwd" ;;
        l2)       echo "tb_l2_hit tb_l2_miss tb_l2_cmo_scan tb_l2_nc tb_l2_evict tb_l2_tag_bank tb_l2_mshr_alloc" ;;
        mmu)      echo "tb_mmu_sv39 tb_mmu_top tb_l2tlb tb_ptw tb_tlb tb_dtlb_lsu tb_mmu_priv" ;;
        core)     echo "tb_openpif_ftq tb_openpif_suq tb_openpif_wb_arb tb_openpif_wake_domain tb_core_dbg" ;;
        exec)     echo "tb_exec_top tb_prf tb_branch tb_branch_canon tb_agu tb_alu tb_prod_cons_link tb_load_use_bypass" ;;
        fpu)      echo "tb_fpu_top tb_fpu_add_equiv tb_fpu_mul_equiv tb_fpu_cvt_equiv tb_fp_req_sideband" ;;
        vector)   echo "tb_vec_top tb_vec_alu tb_vreg tb_vec_ctrl tb_vdot tb_vdot_dec" ;;
        issue)    echo "tb_openpif_issue_top tb_iq_dispatch_credit tb_iq_store_order tb_iq_nc_order" ;;
        csr)      echo "tb_csr tb_trap tb_pmp tb_sfence tb_dbg_csr tb_ecc_report" ;;
        decode)   echo "tb_decode" ;;
        debug)    echo "tb_openpif_debug" ;;
        common)   echo "tb_openpif_rst_sync" ;;
        pmu_evt)  echo "tb_openpif_pmu_evt" ;;
        pic)      echo "tb_openpif_pic_top" ;;
        *)        echo "" ;;
    esac
}
UNIT_BLOCK_ALL="bpu frontend rename lsu l2 mmu core exec fpu vector issue decode debug common pmu_evt pic csr"


CASES=$OUT/cases.tsv
: > "$CASES"
FAILED_BUILD=()

# 单套件的用例选择：--cases/--max-cases 只作用于 vendor19 与 ext（act 由 ELF 目录决定）
pick_cases(){
    local -n _all=$1
    local -a out=()
    if [ -n "$CASES_FILTER" ]; then
        local IFS=','; read -r -a want <<< "$CASES_FILTER"
        local w c found
        for w in "${want[@]}"; do
            [ -z "$w" ] && continue
            found=0
            for c in "${_all[@]}"; do [ "$c" = "$w" ] && { out+=("$c"); found=1; break; }; done
            [ "$found" -eq 0 ] && log "WARN: 用例 '$w' 不在官方/ext 表中，忽略"
        done
    else
        out=("${_all[@]}")
    fi
    if [ "${MAX_CASES:-0}" -gt 0 ] 2>/dev/null && [ ${#out[@]} -gt "$MAX_CASES" ]; then
        out=("${out[@]:0:$MAX_CASES}")
    fi
    printf '%s\n' "${out[@]}"
}

json_arg(){ # $1 json -> "entry base"（hex 字符串）
    python3 - "$1" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
print(hex(m["entry"]), hex(m["base"]))
PY
}

stage_hex(){ # $1 src hex, $2 suite, $3 case
    mkdir -p "$OUT/img/$2"
    cp -f "$1" "$OUT/img/$2/$3.hex"
}

# ---- vendor19 -------------------------------------------------------------
if has_suite vendor19; then
    # 用例表/plusarg 的唯一来源仍是 run_vendor_tb.sh（避免双份漂移）
    eval "$(sed -n '/^CASE_ORDER=(/,/^)/p' utils/run_vendor_tb.sh)"
    eval "$(sed -n '/^declare -A CASE_ARGS=(/,/^)/p' utils/run_vendor_tb.sh)"
    [ ${#CASE_ORDER[@]} -gt 0 ] || { log "无法从 run_vendor_tb.sh 提取 CASE_ORDER"; exit 3; }
    mapfile -t OCS < <(pick_cases CASE_ORDER)
    log "vendor19: ${#OCS[@]} 例"
    for c in "${OCS[@]}"; do
        d=$OUT/build/official/$c
        mkdir -p "$d"
        if ! bash verification/tb/vendor/build_case.sh "$c" --crt0=hp --out="$d" > "$d/build.log" 2>&1; then
            log "BUILD FAIL vendor19/$c（$d/build.log）"; FAILED_BUILD+=("vendor19/$c"); continue
        fi
        [ -f "$d/$c.hex" ] && [ -f "$d/$c.json" ] || { FAILED_BUILD+=("vendor19/$c"); continue; }
        read -r boot hbase < <(json_arg "$d/$c.json")
        stage_hex "$d/$c.hex" vendor19 "$c"
        printf 'vendor19\t%s\t%s\t%s\t%s\n' "$c" "$boot" "$hbase" "$MAX_CYCLES" >> "$CASES"
        mkdir -p "$OUT/args/vendor19"
        printf '%s' "${CASE_ARGS[$c]-}" > "$OUT/args/vendor19/$c.txt"
    done
fi

# ---- ext --------------------------------------------------------------------
if has_suite ext; then
    eval "$(sed -n '/^CASE_ORDER=(/,/^)/p' utils/run_vendor_ext.sh)"
    [ ${#CASE_ORDER[@]} -gt 0 ] || { log "无法从 run_vendor_ext.sh 提取 CASE_ORDER"; exit 3; }
    mapfile -t ECS < <(pick_cases CASE_ORDER)
    log "ext: ${#ECS[@]} 例"
    ext_out=$OUT/build/ext
    csv=$(IFS=','; echo "${ECS[*]}")
    if ! EXT_BUILD="$ext_out" bash utils/run_vendor_ext.sh --build-only --out="$ext_out" \
            ${csv:+--cases="$csv"} > "$OUT/build/ext.log" 2>&1; then
        log "WARN: ext 构建有失败（$OUT/build/ext.log）"
    fi
    for c in "${ECS[@]}"; do
        d=$ext_out/$c
        [ -f "$d/$c.hex" ] && [ -f "$d/$c.json" ] || { FAILED_BUILD+=("ext/$c"); continue; }
        read -r boot hbase < <(json_arg "$d/$c.json")
        stage_hex "$d/$c.hex" ext "$c"
        printf 'ext\t%s\t%s\t%s\t%s\n' "$c" "$boot" "$hbase" "$MAX_CYCLES" >> "$CASES"
    done
fi

# ---- act --------------------------------------------------------------------
if has_suite act; then
    ADIR=${ACT_ELF_DIR:-$([ -d logs/act/work/act-elfs-v3 ] && echo logs/act/work/act-elfs-v3 || echo "$QY_RISCV_TESTS/isa")}
    if [ ! -d "$ADIR" ]; then
        log "act: ELF 目录不存在 $ADIR"; FAILED_BUILD+=("act/<dir>")
    else
        mapfile -t AELFS < <(find "$ADIR" -maxdepth 1 -type f -name '*-p-*' \
            ! -name '*.dump' ! -name '*.hex' ! -name '*.out' | sort)
        if [ ${#AELFS[@]} -eq 0 ]; then
            mapfile -t AELFS < <(find "$ADIR" -maxdepth 1 -type f -name '*.elf' | sort)
        fi
        if [ "${MAX_CASES:-0}" -gt 0 ] 2>/dev/null && [ ${#AELFS[@]} -gt "$MAX_CASES" ]; then
            AELFS=("${AELFS[@]:0:$MAX_CASES}")
        fi
        log "act: ${#AELFS[@]} 例（$ADIR）"
        conv_one(){
            local elf=$1 out=$2
            local c; c=$(basename "$elf"); c=${c%.elf}
            mkdir -p "$out/$c"
            [ -f "$out/$c/$c.hex" ] && [ -f "$out/$c/$c.json" ] && return 0
            python3 verification/tb/vendor/elf2hex.py "$elf" "$out/$c/$c.hex" --base 0x80000000 \
                --json "$out/$c/$c.json" > "$out/$c/conv.log" 2>&1
        }
        export -f conv_one
        printf '%s\n' "${AELFS[@]}" | xargs -P "$JOBS" -I{} \
            bash -c 'conv_one "$1" "$2"' _ {} "$OUT/build/act"
        for elf in "${AELFS[@]}"; do
            c=$(basename "$elf"); c=${c%.elf}
            d=$OUT/build/act/$c
            [ -f "$d/$c.hex" ] && [ -f "$d/$c.json" ] || { FAILED_BUILD+=("act/$c"); continue; }
            read -r boot hbase < <(json_arg "$d/$c.json")
            stage_hex "$d/$c.hex" act "$c"
            printf 'act\t%s\t%s\t%s\t%s\n' "$c" "$boot" "$hbase" "$ACT_MAX_CYCLES" >> "$CASES"
        done
    fi
fi

# ---- directed（自研定向用例）------------------------------------------------
# 语料 = verification/testcases/directed/<case>/ 下的 *.elf；先跑该目录的 build.sh
# 刷新（build.sh 是唯一构建真源）。plusarg 以 `<case>/<elf>.args` → `<case>/args.txt`
# 的顺序取第一个存在的文件：PLIC/调试类用例的自检必须与 run.sh 用同一份注入串。
if has_suite directed; then
    DDIR=verification/testcases/directed
    DMAX=$(python3 -c "import sys; print(int(sys.argv[1],0))" "$DIRECTED_MAX_CYCLES") 2>/dev/null \
        || DMAX=$DIRECTED_MAX_CYCLES
    mapfile -t DBUILDS < <(find "$DDIR" -mindepth 2 -maxdepth 2 -name 'build.sh' | sort)
    log "directed: 构建 ${#DBUILDS[@]} 个用例目录"
    build_directed(){
        local b=$1 d n
        d=$(dirname "$b"); n=$(basename "$d")
        mkdir -p "$OUT/build/directed/$n"
        if ! bash "$b" > "$OUT/build/directed/$n/build.log" 2>&1; then
            echo "$n" >> "$OUT/build/directed/_failed.txt"
        fi
    }
    export -f build_directed
    export OUT
    if [ ${#DBUILDS[@]} -gt 0 ]; then
        printf '%s\n' "${DBUILDS[@]}" | xargs -P "$JOBS" -I{} bash -c 'build_directed "$@"' _ {}
    fi
    # 基准/微基准语料不是定向用例（pmu_prof 会构建 i10 CoreMark，单例就能跑满超时），
    # 排除在覆盖语料外：它们的产物在 build/ 下、且没有 args.txt 判据。
    mapfile -t DELFS < <(find "$DDIR" -mindepth 2 -maxdepth 3 -name '*.elf' \
        ! -path '*/microbench/*' ! -path '*/pmu_prof/*' | sort)
    log "directed: ${#DELFS[@]} 个 ELF"
    declare -A _dn=()
    for elf in "${DELFS[@]}"; do
        cdir=$(dirname "$elf"); dname=$(basename "$cdir"); c=$(basename "$elf" .elf)
        # 产物在 <case>/build/ 下时，用例名与 args 查找都回到 <case>（否则 args.txt 找不到，
        # PLIC/调试类用例会拿不到注入串 → 空跑到 max_cycles）
        if [ "$dname" = "build" ]; then
            cdir=$(dirname "$cdir"); dname=$(basename "$cdir")
        fi
        # build/ 子目录里的产物与用例目录同名时只跑一次（+case 只是 TB 报告标签）
        if [ -n "${_dn[$c]+x}" ]; then continue; fi
        _dn[$c]=1
        d=$OUT/build/directed/$dname/$c
        mkdir -p "$d"
        python3 verification/tb/vendor/elf2hex.py "$elf" "$d/$c.hex" --base 0x80000000 \
            --json "$d/$c.json" > "$d/conv.log" 2>&1 \
            || { log "WARN: directed/$c elf2hex 失败（$d/conv.log）"; FAILED_BUILD+=("directed/$c"); continue; }
        read -r boot hbase < <(json_arg "$d/$c.json")
        stage_hex "$d/$c.hex" directed "$c"
        printf 'directed\t%s\t%s\t%s\t%s\n' "$c" "$boot" "$hbase" "$DMAX" >> "$CASES"
        mkdir -p "$OUT/args/directed"
        : > "$OUT/args/directed/$c.txt"
        for af in "$cdir/$(basename "$elf" .elf).args" "$cdir/args.txt"; do
            if [ -f "$af" ]; then cp -f "$af" "$OUT/args/directed/$c.txt"; break; fi
        done
    done
fi

# ---- unit 套件：逐 TB 提取 VCS 参数 ---------------------------------------
UNIT_LIST=$OUT/unit/list.txt
: > "$UNIT_LIST"
if [ "$UNIT" = 1 ]; then
    : > "$UNIT_LIST"
    if [ -n "$UNIT_BLOCKS" ]; then BLOCKS=$UNIT_BLOCKS; else BLOCKS=$UNIT_BLOCK_ALL; fi
    for b in $BLOCKS; do
        [ -d "verification/tb/unit/$b" ] || { log "WARN: unit block '$b' 不存在，忽略"; continue; }
        if [ "$UNIT_ALL" = 1 ]; then
            tbs=$(find "verification/tb/unit/$b" -maxdepth 1 -name 'tb*.sv' -printf '%f\n' \
                  | sed 's/\.sv$//' | sort)
        else
            tbs=$(unit_tbs_for_block "$b")
        fi
        for t in $tbs; do
            [ -f "verification/tb/unit/$b/$t.sv" ] || { log "WARN: unit TB 缺源文件 $b/$t"; continue; }
            if bash utils/unit_cov_extract.sh --root "$ROOT" --out "$OUT" \
                    --block "$b" --tb "$t" >/dev/null 2>&1; then
                printf '%s/%s\n' "$b" "$t" >> "$UNIT_LIST"
            else
                log "WARN: unit 参数提取失败 $b/$t（见 $OUT/unit/$b/$t.log）"
                FAILED_BUILD+=("unit/$b/$t")
            fi
        done
    done
    log "unit: $(wc -l < "$UNIT_LIST") 个 TB（blocks: $BLOCKS）"
fi

CASE_TOTAL=$(grep -c . "$CASES" 2>/dev/null || true)
CASE_TOTAL=${CASE_TOTAL:-0}
log "用例表: $CASE_TOTAL 例（构建失败 ${#FAILED_BUILD[@]}）"

# ---- 远端文件表/cm_hier ------------------------------------------------------
FILELIST=$OUT/filelist.f
if [ ${#CORE_SUITES[@]} -gt 0 ]; then
    python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop \
        --include-debug --out "$OUT/filelist.raw.f" > "$OUT/gen_filelist.log" 2>&1 \
        || { log "gen_filelist FAIL"; exit 3; }
    awk '/openpif_sram_model_stub\.sv/ { print "rtl/mem/openpif_sram_model.sv"; next } { print }' \
        "$OUT/filelist.raw.f" > "$FILELIST"
    [ -s "$FILELIST" ] || { log "filelist 空"; exit 3; }

    # cm_hier：只对 DUT 子树收覆盖；默认再排除 rtl/mem（SRAM 行为模型，非设计 RTL）。
    # 以模块名排除（-file 的相对路径在 VCS -cm_hier 里匹配不到，会报 VCM-HFUFF）。
    : > "$OUT/cm_hier.f"
    echo "+tree tb_vendor_core.u_dut" >> "$OUT/cm_hier.f"
    if [ "$EXCLUDE_MEM" != 0 ]; then
        sed -n 's/^module[[:space:]]\{1,\}\([A-Za-z_][A-Za-z0-9_$]*\).*/\1/p' rtl/mem/*.sv \
            | sort -u | sed 's/^/-module /' >> "$OUT/cm_hier.f"
    fi
    log "cm_hier: $(wc -l < "$OUT/cm_hier.f") 行（exclude_mem=$EXCLUDE_MEM）"
fi

# unit：cm_hier 先只排除 rtl/mem；job.sh 在 core 编译后用 design.vdb 的模块表
# 追加「core 未实例化的模块」排除项，避免 unit-only 模块稀释模块定义级覆盖率。
if [ "$UNIT" = 1 ]; then
    : > "$OUT/cm_hier_unit.f"
    if [ "$EXCLUDE_MEM" != 0 ]; then
        sed -n 's/^module[[:space:]]\{1,\}\([A-Za-z_][A-Za-z0-9_$]*\).*/\1/p' rtl/mem/*.sv \
            | sort -u | sed 's/^/-module /' >> "$OUT/cm_hier_unit.f"
    fi
    { find rtl -type f \( -name '*.sv' -o -name '*.svh' \) -print0 \
        | xargs -0 sed -n 's/^[[:space:]]*module[[:space:]]\{1,\}\([A-Za-z_][A-Za-z0-9_$]*\).*/\1/p' ; } \
        | LC_ALL=C sort -u > "$OUT/all_rtl_modules.txt"
    log "cm_hier_unit: $(wc -l < "$OUT/cm_hier_unit.f") 行；all_rtl_modules: $(wc -l < "$OUT/all_rtl_modules.txt") 个"
fi

# ---- 远端作业脚本 -----------------------------------------------------------
cat > "$OUT/params.sh" <<EOF
CM='$CM'
JOBS=$JOBS
UNIT_JOBS=$UNIT_JOBS
CASE_TIMEOUT=$CASE_TIMEOUT
SUITES_CORE='${CORE_SUITES[*]}'
CSR=$CSR
UNIT=$UNIT
UNIT_LIST='$(tr '\n' ' ' < "$UNIT_LIST" | sed 's/ *$//')'
CSR_TBS='tb_csr tb_trap tb_pmp tb_sfence tb_dbg_csr tb_ecc_report'
CSR_RTLS='rtl/common/openpif_params_pkg.sv rtl/common/openpif_types_pkg.sv rtl/csr/pkg/openpif_csr_pkg.sv rtl/csr/*.sv'
EOF

cat > "$OUT/job.sh" <<'EOS'
#!/bin/bash
# 由 utils/coverage_report.sh 生成：core -cm 编译 + 每例独立 vdb + URG 合并。
set -uo pipefail
D=$(cd "$(dirname "$0")" && pwd); cd "$D" || exit 90
. ./params.sh
source /eda_tools/bashrc_sample >/dev/null 2>&1 || true
module load vcs/V-2023.12-SP2 >/dev/null 2>&1 || { echo '[eda] module load failed'; exit 90; }
command -v vcs >/dev/null || { echo '[eda] vcs missing'; exit 91; }
echo "[job] host=$(hostname) pwd=$D vcs=$(vcs -ID 2>&1 | head -1)"
mkdir -p cov run urgReport
T0=$(date +%s)

# VCS 视图：rtl/mem 的行为模型用 initial 预置，与 always_ff 同驱动同一数组会 ICPD；
# 只在远端副本把 always_ff 降级为 always（语义等价，不改仓库 RTL）。
# 与 run_vendor_tb.sh 的 VCS_VIEW_MEM=all 同口径。
if [ -n "$SUITES_CORE" ] || [ "$UNIT" = 1 ]; then
    for f in rtl/mem/*.sv; do [ -f "$f" ] && sed -i 's/\balways_ff\b/always/g' "$f"; done
fi
if [ -n "$SUITES_CORE" ]; then
    echo "=== core compile $(date +%T)"
    vcs -sverilog -full64 -timescale=1ns/1ps -lca -debug_access+pp +define+SIM \
        +nospecify +notimingchecks +lint=TFIPC-L +error+50 \
        -cm "$CM" -cm_hier cm_hier.f -cm_dir cov/design -cm_name design \
        -f filelist.f tb/official/tb_vendor_core.sv tb/official/vendor_axi_ram.sv \
        -top tb_vendor_core -o simv -l compile.log
    echo $? > compile_rc
    echo "core compile rc=$(cat compile_rc)"
    T1=$(date +%s); echo "compile_s=$((T1-T0))" > timing.env

    if [ "$(cat compile_rc)" = "0" ]; then
        run_one(){
            local suite=$1 c=$2 boot=$3 hbase=$4 maxc=$5
            local d="$D/run/$suite/$c"
            mkdir -p "$d"
            (
                cd "$d" || exit 1
                extra=$(cat "$D/args/$suite/$c.txt" 2>/dev/null || true)
                timeout "$CASE_TIMEOUT" "$D/simv" +vcs+initreg+0 +case="$c" \
                    +hex="$D/img/$suite/$c.hex" +report=run_case.report +print=print.log \
                    +max_cycles="$maxc" +boot_pc="$boot" +hex_base="$hbase" $extra \
                    -cm "$CM" -cm_dir "$D/cov/$suite/$c" -cm_name "$c" > sim.log 2>&1
                echo $? > rc
            )
        }
        export -f run_one
        export D CM CASE_TIMEOUT
        echo "=== core run $(date +%T)"
        awk -F'\t' '$1!="csr"' cases.tsv | xargs -P "$JOBS" -L 1 bash -c 'run_one "$@"' _
        T2=$(date +%s); echo "run_s=$((T2-T1))" >> timing.env
    else
        grep -n 'Error-' compile.log | head -20 || true
        echo "run_s=0" >> timing.env
    fi
else
    echo "compile_s=0" > timing.env
    echo "run_s=0" >> timing.env
fi

# ---- unit 套件（每个 TB 独立 top / 独立 cwd / 独立 -cm_dir）-----------------
# 合并前先把「core 未实例化的模块」加进 -cm_hier，避免 unit-only 模块进入
# 模块定义级分母（例如 openpif_l2_ecc 只在单元 TB 里存在）。
if [ "$UNIT" = 1 ]; then
    echo "=== unit compile+run $(date +%T)"
    if [ -s all_rtl_modules.txt ] && [ -d cov/design.vdb ]; then
        first_cv=$(find cov/vendor19 cov/ext cov/act cov/directed -maxdepth 1 -type d -name '*.vdb' 2>/dev/null | sort | head -1)
        if [ -n "$first_cv" ]; then
            urg -full64 -dir cov/design.vdb "$first_cv" -format text -report urgDesign >/dev/null 2>&1
        fi
        sed -n 's/^Module : \(.*\)$/\1/p' urgDesign/modinfo.txt 2>/dev/null | LC_ALL=C sort -u > core_modules.txt
        if [ -s core_modules.txt ]; then
            # design-only 报告口径：只保留 core 实际实例化的 RTL 模块定义（mdf 汇总
            # 不含 rtl/mem 行为模型、也不含 TB 模块），用于跨 design 的模块定义并集。
            sed -n 's/^-module //p' cm_hier_unit.f | LC_ALL=C sort -u > mem_modules.txt
            LC_ALL=C comm -12 all_rtl_modules.txt core_modules.txt > core_rtl_all.txt
            LC_ALL=C comm -23 core_rtl_all.txt mem_modules.txt | sed 's/^/+module /' > hier_design.f
            echo "hier_design: $(wc -l < hier_design.f) 个 RTL 模块（design-only 合并口径）"
            LC_ALL=C comm -23 all_rtl_modules.txt core_modules.txt | sed "s/^/-module /" >> cm_hier_unit.f
            echo "unit cm_hier: $(wc -l < cm_hier_unit.f) 行（unit-only 模块 $(comm -23 all_rtl_modules.txt core_modules.txt | wc -l) 个被排除）"
        else
            echo "WARN: core design 模块表为空，不追加 unit-only 排除（unit 覆盖率可能含单元独有模块）" | tee -a rc.txt
        fi
    fi
    : > unit_rc.txt
    : > unit_compile_rc.txt
    unit_one(){
        local rel=$1
        local block=${rel%%/*} tb=${rel##*/}
        local d="$D/build/unit/$block/$tb"
        mkdir -p "$d"
        local -a arr=() ra=()
        local a top rc
        while IFS= read -r a; do
            [ -z "$a" ] && continue
            case "$a" in
                -I*) arr+=("+incdir+$D/${a#-I}") ;;
                -D*|-G*|+define+*|+incdir+*|-P*) arr+=("$a") ;;
                *) arr+=("$D/$a") ;;
            esac
        done < "$D/unit/$rel.src"
        top=$(cat "$D/unit/$rel.top")
        env -C "$d" vcs -sverilog -full64 -timescale=1ns/1ps -lca -debug_access+pp \
            +define+SIM "+incdir+$D" +nospecify +notimingchecks +lint=TFIPC-L +error+50 \
            -ignore initializer_driver_checks \
            -cm "$CM" -cm_hier "$D/cm_hier_unit.f" \
            -cm_dir "$D/cov/unit/$block/$tb" -cm_name "$tb" \
            -o "$d/simv" -top "$top" "${arr[@]}" -l "$d/compile.log" \
            > "$d/compile.out" 2>&1
        rc=$?
        echo "$block/$tb compile rc=$rc" >> "$D/unit_compile_rc.txt"
        if [ "$rc" != 0 ]; then
            # VCS 即使编译失败也会建 -cm_dir；移到 cov/unit_failed，避免半成品
            # design 混进 URG 合并把口径拉低。
            mkdir -p "$D/cov/unit_failed"
            mv "$D/cov/unit/$block/$tb" "$D/cov/unit_failed/${block}_${tb}" 2>/dev/null || true
            return 0
        fi
        while IFS= read -r a; do
            [ -z "$a" ] && continue
            case "$a" in
                +*=/*) ra+=("$a") ;;
                +*=*)  ra+=("${a%%=*}=$D/${a#*=}") ;;
                *)     ra+=("$a") ;;
            esac
        done < "$D/unit/$rel.run"
        env -C "$d" timeout "$CASE_TIMEOUT" "$d/simv" "${ra[@]}" \
            -cm "$CM" -cm_dir "$D/cov/unit/$block/$tb" -l "$d/run.log" \
            > "$d/sim.out" 2>&1
        rc=$?
        echo "unit/$block/$tb rc=$rc" >> "$D/unit_rc.txt"
    }
    export -f unit_one
    export D CM CASE_TIMEOUT
    if [ -n "$UNIT_LIST" ]; then
        printf '%s\n' $UNIT_LIST | xargs -P "$UNIT_JOBS" -I{} \
            bash -c 'unit_one "$@"' _ {}
    fi
    echo "unit compile rc: $(sed -n '/rc=[1-9]/p' unit_compile_rc.txt | wc -l) 个失败 / $(wc -l < unit_compile_rc.txt) 个"
fi

# ---- csr 单元套件（独立 top）------------------------------------------------
if [ "$CSR" = "1" ]; then
    echo "=== csr compile+run $(date +%T)"
    for tb in $CSR_TBS; do
        # 每个 TB 独立编译目录：避免与 core 编译共用 csrc/ 与 daidir
        mkdir -p "build/csr/$tb"
        abs=""
        for f in $CSR_RTLS; do abs="$abs $D/$f"; done
        (
            cd "build/csr/$tb" || exit 1
            vcs -full64 -sverilog -timescale=1ns/1ps -DSYNTHESIS -cm "$CM" \
                -cm_dir "$D/cov/csr/$tb" -cm_name "$tb" -o "$D/simv_$tb" $abs \
                "$D/tb/unit/csr/$tb.sv" -top "$tb" -l "$D/compile_$tb.log"
        )
        rc=$?
        echo "csr/$tb compile rc=$rc" | tee -a "$D/csr_rc.txt"
        if [ "$rc" = "0" ]; then
            timeout "$CASE_TIMEOUT" "$D/simv_$tb" -cm "$CM" -cm_dir "$D/cov/csr/$tb" \
                -l "$D/run_$tb.log"
            echo "csr/$tb run rc=$?" | tee -a "$D/csr_rc.txt"
        fi
    done
fi

# ---- URG 合并 ---------------------------------------------------------------
# 两组 design 必须分开合并：core 级（design.vdb + 用例 vdb，同一 design）与
# csr 单元套件（每个 TB 是独立 top/独立 design）。跨 design 混在一个 URG 里会把
# toggle 的实例/位宽口径算乱（实测 53% → 1.5%），所以 core 报告是主报告，
# csr 报告单独落在 urgReport_csr/（summary.json 里单列）。
echo "=== urg $(date +%T)"
T3=$(date +%s)
urg_run(){
    local rep=$1; shift
    [ $# -gt 0 ] || return 1
    local try
    for try in 1 2 3; do
        if urg -full64 $URG_FLAGS $HIER -dir "$@" -format both -show brief -report "$rep" >> urg.log 2>&1; then
            echo "urg $rep rc=0 (${#} dirs)" | tee -a rc.txt
            return 0
        fi
        echo "urg $rep try $try failed"; sleep 5
    done
    echo "urg $rep rc=1" | tee -a rc.txt
    return 1
}
: > urg.log
: > rc.txt
core_rc=1; csr_rc=1
URG_FLAGS=""
HIER=""
mapfile -t CV < <(find cov/vendor19 cov/ext cov/act cov/directed -maxdepth 1 -type d -name '*.vdb' 2>/dev/null | sort)
mapfile -t UV < <(find cov/unit -maxdepth 3 -type d -name '*.vdb' 2>/dev/null | sort)
# 多 design（unit TB 各自 top）合并需要 `-flex_merge modules`：按模块定义取并集，
# 只把「任一 TB 覆盖过」的行/分支/FSM 记为已覆盖，不把不同 top 的实例混算。
# 同时用 -hier 限定到 core 的 RTL 模块定义，避免 TB 模块把模块定义汇总抬高。
if [ ${#UV[@]} -gt 0 ]; then
    URG_FLAGS="-lca -flex_merge modules"
    [ -s hier_design.f ] && HIER="-hier $D/hier_design.f"
    echo "urg: 合并 ${#UV[@]} 个 unit vdb（flex_merge modules${HIER:+，design-only hier}）" | tee -a rc.txt
fi
if [ -d cov/design.vdb ] && { [ ${#CV[@]} -gt 0 ] || [ ${#UV[@]} -gt 0 ]; }; then
    urg_run urgReport_core cov/design.vdb "${CV[@]}" "${UV[@]}"
    core_rc=$?
elif [ ${#UV[@]} -gt 0 ]; then
    urg_run urgReport_core "${UV[@]}"
    core_rc=$?
fi
mapfile -t SV < <(find cov/csr -maxdepth 1 -type d -name '*.vdb' 2>/dev/null | sort)
if [ ${#SV[@]} -gt 0 ]; then
    urg_run urgReport_csr "${SV[@]}"
    csr_rc=$?
fi
echo "urg core=$core_rc csr=$csr_rc after $(( $(date +%s) - T3 ))s" | tee -a rc.txt
T4=$(date +%s); echo "urg_s=$((T4-T3))" >> timing.env

# ---- 每例结果表 -------------------------------------------------------------
: > case_rc.txt
for f in $(find run -name rc 2>/dev/null | sort); do
    d=${f%/rc}; suite=${d#run/}; suite=${suite%%/*}; c=${d##*/}
    r=$(cat "$f" 2>/dev/null)
    res=$(grep -oE 'RESULT [^ ]+ (PASS|FAIL|BLOCKED)' "$d/sim.log" 2>/dev/null | tail -1)
    echo "$suite/$c rc=$r $res" >> case_rc.txt
done
[ -f unit_rc.txt ] && cat unit_rc.txt >> case_rc.txt
echo "=== done $(date +%T) total_s=$(( $(date +%s) - T0 ))" | tee -a timing.env
exit 0
EOS
chmod +x "$OUT/job.sh"
LOCAL_BUILD_S=$(( $(date +%s) - BUILD_T0 ))

if [ "$SUBMIT" -eq 0 ]; then
    log "no-submit: 已生成 $OUT/job.sh / $OUT/cases.tsv / $OUT/cm_hier.f"
    exit 0
fi

# ---- 同步 + 提交 ------------------------------------------------------------
UCASES=$(wc -l < "$UNIT_LIST" 2>/dev/null || true); UCASES=${UCASES:-0}
{ [ "$CASE_TOTAL" -gt 0 ] || [ "$UCASES" -gt 0 ]; } \
    || { log "没有可跑用例（构建全失败？）"; exit 3; }
REMOTE_HOME=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" 'echo $HOME' 2>/dev/null || true)
[ -z "$REMOTE_HOME" ] && { log "cannot resolve remote HOME"; exit 3; }
RREL=${COV_RROOT:-${EDA_RROOT_BASE:+${EDA_RROOT_BASE}/vcs/cov-$TS}}; [ -n "$RREL" ] || { log "set COV_RROOT or EDA_RROOT_BASE"; exit 3; }
case "$RREL" in /*) RABS=$RREL ;; *) RABS=$REMOTE_HOME/$RREL ;; esac
log "sync -> $HOST:$RABS"
ssh "$HOST" "mkdir -p '$RABS/rtl' '$RABS/tb/official' '$RABS/tb/unit' '$RABS/tb/core' '$RABS/verification/tb/unit' '$RABS/verification/tb/core' '$RABS/img' '$RABS/args' '$RABS/unit'" \
    >/dev/null 2>&1 || { log "ssh failed"; exit 3; }
rsync -az --delete rtl/ "$HOST:$RABS/rtl/" >/dev/null || { log "rsync rtl failed"; exit 3; }
rsync -az verification/tb/vendor/ "$HOST:$RABS/tb/official/" >/dev/null || { log "rsync tb failed"; exit 3; }
rsync -az verification/tb/unit/csr/ "$HOST:$RABS/tb/unit/csr/" >/dev/null 2>&1 || true
if [ "$UNIT" = 1 ]; then
    rsync -az --exclude='build*' --exclude='obj*' --exclude='*.vcd' \
        verification/tb/unit/ "$HOST:$RABS/verification/tb/unit/" >/dev/null || { log "rsync verification/tb/unit failed"; exit 3; }
    rsync -az --exclude='build*' --exclude='obj*' \
        verification/tb/core/ "$HOST:$RABS/verification/tb/core/" >/dev/null 2>&1 || true
    rsync -az "$OUT/unit/" "$HOST:$RABS/unit/" >/dev/null || { log "rsync unit args failed"; exit 3; }
    rsync -az "$OUT/cm_hier_unit.f" "$OUT/all_rtl_modules.txt" "$HOST:$RABS/" \
        >/dev/null 2>&1 || true
fi
rsync -az "$OUT/img/" "$HOST:$RABS/img/" >/dev/null || { log "rsync img failed"; exit 3; }
rsync -az "$OUT/args/" "$HOST:$RABS/args/" >/dev/null 2>&1 || true
rsync -az "$CASES" "$OUT/job.sh" "$OUT/params.sh" "$HOST:$RABS/" >/dev/null || { log "rsync job failed"; exit 3; }
if [ -f "$FILELIST" ]; then
    rsync -az "$FILELIST" "$OUT/cm_hier.f" "$HOST:$RABS/" >/dev/null || { log "rsync filelist failed"; exit 3; }
fi

jid=$(ssh "$HOST" "chmod +x '$RABS/job.sh'; source /eda_tools/bashrc_sample >/dev/null 2>&1; bsub -q $QUEUE -n $N -R 'span[hosts=1]' -R 'rusage[mem=$MEM]' -cwd $RABS -J openpif_CovTool_$(echo "${SUITE_LIST[*]}" | tr ' ' '_') -o $RABS/job.out -e $RABS/job.err ./job.sh" 2>&1 \
      | sed -n 's/Job <\([0-9]*\)>.*/\1/p')
[ -z "$jid" ] && { log "bsub failed"; exit 3; }
log "job $jid submitted ($RABS)"
echo "$jid" > "$OUT/job_id"

state(){ ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bjobs -noheader $jid 2>/dev/null | awk '{print \$3}'" 2>/dev/null; }
start=$(date +%s)
while :; do
    st=$(state)
    case "$st" in ""|DONE|EXIT) break ;; esac
    [ $(( $(date +%s) - start )) -gt "$TIMEOUT" ] && { log "timeout"; break; }
    sleep 15
done
ssh "$HOST" "source /eda_tools/bashrc_sample >/dev/null 2>&1; bhist -l $jid" > "$OUT/job_$jid.hist" 2>/dev/null || true

# ---- 回收 -------------------------------------------------------------------
mkdir -p "$REPORT/csr"
rsync -a "$HOST:$RABS/urgReport_core/" "$REPORT/" >/dev/null 2>&1 || true
rsync -a "$HOST:$RABS/urgReport_csr/" "$REPORT/csr/" >/dev/null 2>&1 || true
# 只有 csr 套件时，csr 报告就是主报告
if [ ! -f "$REPORT/dashboard.html" ] && [ -f "$REPORT/csr/dashboard.html" ]; then
    # csr 报告提升为主报告（csr/index.html 一并带过来，若存在）
    rsync -a "$REPORT/csr/" "$REPORT/" >/dev/null 2>&1 || true
fi
for d in "$REPORT" "$REPORT/csr"; do
    [ -f "$d/dashboard.html" ] && [ ! -f "$d/index.html" ] && cp -f "$d/dashboard.html" "$d/index.html"
done
rsync -a "$HOST:$RABS/compile.log" "$HOST:$RABS/compile_rc" "$HOST:$RABS/timing.env" \
    "$HOST:$RABS/case_rc.txt" "$HOST:$RABS/csr_rc.txt" "$HOST:$RABS/rc.txt" \
    "$HOST:$RABS/unit_rc.txt" "$HOST:$RABS/unit_compile_rc.txt" \
    "$HOST:$RABS/urg.log" "$HOST:$RABS/job.out" "$HOST:$RABS/job.err" \
    "$HOST:$RABS"/compile_*.log "$OUT/" >/dev/null 2>&1 || true
[ -f "$REPORT/dashboard.html" ] || log "URG report missing；见 $OUT/compile.log / $OUT/urg.log"

# ---- uncovered.tsv ----------------------------------------------------------
UNCOV_N=0
if [ -f "$REPORT/modinfo.txt" ]; then
    python3 utils/cov_uncovered.py "$REPORT/modinfo.txt" "$REPORT/uncovered.tsv" > "$OUT/uncovered.log" 2>&1 \
        && log "$(cat "$OUT/uncovered.log")" || log "WARN: uncovered.tsv 生成失败"
    [ -f "$REPORT/uncovered.tsv" ] && UNCOV_N=$(( $(wc -l < "$REPORT/uncovered.tsv") - 1 ))
fi

# ---- summary.json -----------------------------------------------------------
WALL_S=$(( $(date +%s) - BUILD_T0 ))
SUITES_CSV="${SUITE_LIST[*]}"
python3 - "$REPORT" "$OUT" "$SUITES_CSV" "$CM" "$CASE_TOTAL" "$UNCOV_N" "$LOCAL_BUILD_S" "$WALL_S" "$LATEST" \
          "${FAILED_BUILD[*]:-}" <<'PY' || true
import json, re, sys
from pathlib import Path
rep, out, suites, cm, ncase, nouncov, local_build_s, wall_s, latest, failed = sys.argv[1:11]
rep = Path(rep); out = Path(out)
COV_BODY = (r'\s*\n\s*SCORE\s+LINE\s+COND\s+TOGGLE\s+FSM\s+BRANCH\s*\n'
            r'\s*([0-9.]+|--)\s+([0-9.]+|--)\s+([0-9.]+|--)\s+([0-9.]+|--)'
            r'\s+([0-9.]+|--)\s+([0-9.]+|--)')
COV_RE = re.compile(r'Total Coverage Summary' + COV_BODY)
COV_MDEF_RE = re.compile(r'Total Module Definition Coverage Summary' + COV_BODY)
def parse_cov(d, kind='total'):
    txt = ''
    for name in ('dashboard.txt', 'hierarchy.txt'):
        p = d / name
        if p.is_file():
            txt += p.read_text(errors='replace')
    m = (COV_MDEF_RE if kind == 'mdef' else COV_RE).search(txt)
    if not m:
        return {}
    return dict(zip(('score', 'line', 'cond', 'toggle', 'fsm', 'branch'),
                    [None if v == '--' else float(v) for v in m.groups()]))
cov = parse_cov(rep)
cov_mdef = parse_cov(rep, 'mdef')
unit_merged = 'unit' in suites.split()
metric = 'module-definition' if (unit_merged and cov_mdef) else 'top'
cov_reported = cov_mdef if metric == 'module-definition' else cov
cov_csr = parse_cov(rep / 'csr') if (rep / 'csr' / 'dashboard.txt').is_file() else {}
def kv(path):
    d = {}
    if path.is_file():
        for line in path.read_text(errors='replace').splitlines():
            if '=' in line:
                k, v = line.split('=', 1)
                if k.strip() in ('compile_s', 'run_s', 'urg_s'):
                    d[k.strip()] = int(v.strip() or 0)
    return d
timing = kv(out / 'timing.env')
rc_lines = []
for name in ('case_rc.txt', 'csr_rc.txt', 'rc.txt'):
    p = out / name
    if p.is_file():
        rc_lines += [l for l in p.read_text(errors='replace').splitlines() if l.strip()]
case_lines = [l for l in rc_lines if re.match(r'^[A-Za-z0-9_]+/[^ ]+ rc=', l)]
ok = sum(1 for l in case_lines if re.search(r'rc=0\b', l))
bad = [l for l in case_lines if re.search(r'rc=[1-9]', l)]
uncov = {'total': int(nouncov or 0), 'by_type': {}}
ut = rep / 'uncovered.tsv'
if ut.is_file():
    for line in ut.read_text(errors='replace').splitlines()[1:]:
        f = line.split('\t')
        if len(f) >= 3:
            uncov['by_type'][f[2]] = uncov['by_type'].get(f[2], 0) + 1
lim = [
    'core 套件使用 verification/tb/vendor/tb_vendor_core.sv（vendor19/ext/act ELF 共用同一 simv）；csr 单元套件单独编译。',
    'unit 套件把 verification/tb/unit/<block> 的既有 TB 各自 VCS -cm 编译/仿真，vdb 与 core 报告 -lca -flex_merge modules 合并；模块定义级「任一 TB 覆盖即覆盖」，unit-only 模块（core 未实例化）先经 -cm_hier 排除，避免改口径。',
    'unit 合并后的 coverage_pct 取 `Total Module Definition Coverage Summary`（design-only -hier 限定到 core 的 RTL 模块定义），与 core 顶层实例口径不同；两者都写入 summary.json（coverage_pct_module_def / coverage_pct_top）。不同 top 的实例层次无法并入 core 实例树，这是 URG 的合并语义。',
    'act 仅收覆盖率，不判 PASS/FAIL（ACT ELF 的 tohost 判据属于 act_run/run_core_rtl 通道；TB 的 crt0 magic 判据不适用，故 RESULT 多为 FAIL）。',
    'vendor19/coremark 在覆盖率口径的周期上限内跑不完，RESULT FAIL 属预期；PASS/FAIL 以 run_vendor_tb.sh 为准。',
    '远端把 rtl/mem/*.sv 的 always_ff 降级为 always（仅远端副本；避免 SIM 初值 + always_ff 的 ICPD）。',
    '默认 -cm_hier 排除 rtl/mem 的 SRAM 行为模型（非可综合设计 RTL，COV_EXCLUDE_MEM=0 可关闭）。',
]
if failed.strip():
    lim.append('构建失败用例：' + failed.strip())
payload = {
    'suites': suites.split(),
    'cm': cm,
    'ur_report': str(Path(latest) / 'index.html'),
    'ur_report_csr': str(Path(latest) / 'csr' / 'index.html')
                     if (rep / 'csr' / 'index.html').is_file() else None,
    'coverage_pct': cov_reported,
    'coverage_pct_top': cov,
    'coverage_pct_module_def': cov_mdef,
    'coverage_metric': metric,
    'coverage_pct_csr': cov_csr,
    'uncovered': uncov,
    'cases': {'total': int(ncase or 0), 'rc_ok': ok, 'rc_bad': bad},
    'timing_s': dict(timing, local_build_s=int(local_build_s), wall_s=int(wall_s),
                     total=int(wall_s)),
    'tb_status': rc_lines,
    'limitations': lim,
}
(rep / 'summary.json').write_text(json.dumps(payload, ensure_ascii=False, indent=2) + '\n')
print('[coverage] summary:', json.dumps(cov, ensure_ascii=False))
PY

# ---- 豁免核算（可选）--------------------------------------------------------
if [ -n "$WAIVERS" ]; then
    if [ -f "$WAIVERS" ]; then
        python3 utils/cov_waivers.py --report "$REPORT" --waivers "$WAIVERS" \
            --out "$REPORT/waiver_report.json" > "$OUT/waiver.log" 2>&1 \
            && sed -n 's/^\[waivers\] /[coverage] waiver: /p' "$OUT/waiver.log" >&2 \
            || log "WARN: 豁免核算失败（$OUT/waiver.log）"
    else
        log "WARN: --waivers 文件不存在：$WAIVERS"
    fi
fi

rsync -a --delete --exclude 'run-*' "$REPORT/" "$LATEST/" >/dev/null 2>&1 \
    || cp -f "$REPORT"/* "$LATEST/" 2>/dev/null || true

if [ -f "$LATEST/index.html" ] && [ -f "$LATEST/summary.json" ]; then
    log "report: $LATEST/index.html"
    log "uncovered: $LATEST/uncovered.tsv ($UNCOV_N rows)"
    exit 0
fi
log "no URG index.html; failing"
exit 1
