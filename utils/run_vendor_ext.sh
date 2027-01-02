#!/usr/bin/env bash
# run_vendor_ext.sh — verification/tb/vendor/ext_cases 的补测用例一键回归（参考 TB 全量例之外）
#
# 做什么
#   1) 用 厂商 A 工具链直接编译 verification/tb/vendor/ext_cases/<case>/<case>.s（不经过厂商
#      tests/lib/Makefile，也不改厂商 全量例的候选表/期望/源码）；
#      启动文件/runtime 仍用官方 TB 的 verification/tb/vendor/crt0_hp.s + linker_hp.lcf，
#      因此 PASS/FAIL 判据与参考 TB 全量例逐字相同（crt0 __exit / __fail magic）；
#   2) 本机 Verilator 跑同一顶层 tb_vendor_core.sv（可复用 run_vendor_tb.sh
#      已构建且源码指纹一致的 vsim，否则自动重编）；
#   3) 除 RESULT 外还逐字节比对 printf 流（EXT_EXPECT），避免"PASS 但检查没跑到"。
#
# 用法
#   bash utils/run_vendor_ext.sh                 # 全部 ext 用例（本机 Verilator）
#   bash utils/run_vendor_ext.sh --list          # 列用例与期望流
#   bash utils/run_vendor_ext.sh --cases cust_ext_bit,rvv_illegal
#   bash utils/run_vendor_ext.sh --max-cycles 200000 --jobs 4
#   bash utils/run_vendor_ext.sh --iss           # 额外跑 ISS 对拍（xThead 用例）
#   bash utils/run_vendor_ext.sh --build-only --out DIR   # 只编译 ELF/hex（覆盖率工具复用）
#   OFFICIAL_SIM=/abs/path/sim bash utils/run_vendor_ext.sh   # 指定仿真二进制
#
# 判据
#   PASS = TB RESULT PASS **且** print.log 逐字节等于 EXT_EXPECT
#   FAIL = RESULT FAIL / print 流不符 / 仿真断言中止
#   BLOCKED = 工具链、链接或 Verilator 构建问题（非用例结论）
#
# 产物
#   logs/official_ext/run-<TS>/{<case>.elf,<case>.hex,<case>.sim.log,<case>.print.log,
#                               <case>.trace,summary.md}
#   logs/official_ext/latest/summary.md（复制）
#
# 覆盖矩阵入口：utils/isa_cov.py（本脚本的 --trace 产物可直接作为输入）。
set -uo pipefail

SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
. utils/paths.sh 2>/dev/null || true

TS=$(date +%Y%m%dT%H%M%SZ)
OUT=logs/official_ext/run-$TS
LATEST=logs/official_ext/latest
BUILDDIR=${EXT_BUILD:-logs/official_ext/build}
JOBS=${JOBS:-8}
MAX_CYCLES=${MAX_CYCLES:-0x3000000}
CASES=""
LIST=0
ISS=0
BUILD_ONLY=0

EXT_DIR=verification/tb/vendor/ext_cases
COMMON=$EXT_DIR/common
CRT0=verification/tb/vendor/crt0_hp.s
LCF=verification/tb/vendor/linker_hp.lcf
ELF2HEX=verification/tb/vendor/elf2hex.py

usage() { sed -n '2,36p' "$SELF" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --list) LIST=1 ;;
    --iss) ISS=1 ;;
    --cases) shift; CASES=$1 ;;
    --cases=*) CASES=${1#--cases=} ;;
    --max-cycles) shift; MAX_CYCLES=$1 ;;
    --max-cycles=*) MAX_CYCLES=${1#--max-cycles=} ;;
    --jobs) shift; JOBS=$1 ;;
    --jobs=*) JOBS=${1#--jobs=} ;;
    --build-only) BUILD_ONLY=1 ;;
    --out) shift; OUT=$1; LATEST=$OUT ;;
    --out=*) OUT=${1#--out=}; LATEST=$OUT ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg $1" >&2; usage; exit 2 ;;
  esac
  shift
done

# 稳定顺序（新增用例只往这里加；每个用例目录里恰好一个 <case>.s）
CASE_ORDER=(cust_ext_bit cust_ext_memidx_lr cust_ext_memidx_sr cust_ext_cmo
            cust_ext_arith cust_ext_mempair cust_ext_sync cust_ext_amo_lrsc
            rvv_illegal csr_exc_edge csr_vendor ecc_inject cust_ext_cmo_l2 pmp_matrix)
# 期望 print 流（严格逐字节；'!' 是失败诊断符，不会出现在期望里）
declare -A EXT_EXPECT=(
  [cust_ext_bit]="01234567"
  [cust_ext_memidx_lr]="ABCDEFG"
  [cust_ext_memidx_sr]="HIJK"
  [cust_ext_cmo]="mnopqrs"
  [cust_ext_arith]="0123456789A"
  [cust_ext_mempair]="01234"
  [cust_ext_sync]="0123"
  [cust_ext_amo_lrsc]="01234"
  [rvv_illegal]="MVCW"
  [csr_exc_edge]="CETG"
  [csr_vendor]="012345"
  [ecc_inject]="0123"
  [cust_ext_cmo_l2]="01234"
  [pmp_matrix]="012"
)
# 用例目的（summary 用一行）
declare -A EXT_PURPOSE=(
  [cust_ext_bit]="XTheadBit 8 条逐条语义（rev/revw/ff0/ff1/tst/tstnbz/ext/extu）"
  [cust_ext_memidx_lr]="XTheadMemIdx 索引 load 7 条（lrb/lrh/lrw/lrd + lrbu/lrhu/lrwu）"
  [cust_ext_memidx_sr]="XTheadMemIdx 索引 store 4 条（srb/srh/srw/srd）"
  [cust_ext_cmo]="XTheadCmo 7 条（call/ciall/iall/cpa/ipa/icache.iall/icache.iva）"
  [cust_ext_arith]="XTheadArith 11 条（mula..mulsh/addsl/srri/srriw/mveqz/mvnez）"
  [cust_ext_mempair]="XTheadMemPair 5 条（ldd/lwd/lwud/sdd/swd）"
  [cust_ext_sync]="XTheadSync 4 条（sync/sync.s/sync.i/sync.is）"
  [cust_ext_amo_lrsc]="A/M/C 缺口：LR.W/LR.D/SC.D、MULHSU、C.NOP"
  [rvv_illegal]="V=0 对照构建（-DOPENPIF_RVV_DIS）：全 V 编码 + 7 条向量 CSR 非法化（cause2/mepc/mtval）+ misa.V=0"
  [csr_exc_edge]="CSR/异常边界：ebreak/ecall/只读 CSR/未实现 CSR/非对齐访存/xThead 门控关闭"
  [csr_vendor]="扩展存储面/PMU 控制面/HPM 视图/fflags-frm 编址与掩码"
  [ecc_inject]="MEICR/MEICR2 注错→MCER/MCER2 记录→W0C 清除→MCIP 回落"
  [cust_ext_cmo_l2]="th.l2cache.call/iall/ciall 整表扫描引擎 + 跨 bank 脏行写回 + icache.ipa"
  [pmp_matrix]="PMP/mseccfg WARL 归一 + SMEPMP 表 19.1 全 16 行（load/store 极性）"
)

# ---- ENABLE_RVV=0 对照构建的用例 -------------------------------------------
# 用户决策 1-02 之后**默认构建**是 ENABLE_RVV=1（misa.V=1、V 指令合法），
# `rvv_illegal` 钉的是相反方向的契约（全 V 编码 + 向量 CSR 必须 cause 2、
# misa.V=0）。这份契约只能在 `-DOPENPIF_RVV_DIS` 构建上成立 ⇒ 把它单列到一份
# 独立仿真二进制上跑，而不是删掉对照组或放宽用例。
RVV_DIS_LIST="rvv_illegal"
RVV_DIS_DEF="-DOPENPIF_RVV_DIS"

if [ "$LIST" -eq 1 ]; then
  printf '%-22s %-12s %s\n' "case" "expect" "purpose"
  for c in "${CASE_ORDER[@]}"; do
    printf '%-22s %-12s %s\n' "$c" "${EXT_EXPECT[$c]}" "${EXT_PURPOSE[$c]}"
  done
  exit 0
fi

if [ -n "$CASES" ]; then
  IFS=',' read -r -a RUN_CASES <<< "$CASES"
else
  RUN_CASES=("${CASE_ORDER[@]}")
fi
for c in "${RUN_CASES[@]}"; do
  [ -n "${EXT_EXPECT[$c]+x}" ] || { echo "unknown ext case '$c'（--list）" >&2; exit 2; }
done

TC=${QY_TOOLCHAIN:-}
[ -n "$TC" ] || { echo "QY_TOOLCHAIN 未设置（source utils/paths.sh）" >&2; exit 3; }
GCC=$TC/bin/riscv64-unknown-elf-gcc
LD=$TC/bin/riscv64-unknown-elf-ld
[ -x "$GCC" ] || { echo "toolchain not found: $GCC" >&2; exit 3; }

# 厂商 tests/lib 只用于 crt0_hp.s 的 .include（core_init.h 宏表）；工作树无该树时回落主 checkout。
VENDOR=$ROOT/vendor_tb
LIB=$VENDOR/tests/lib
if [ ! -d "$LIB" ]; then
  _main_wt=$(git -C "$ROOT" worktree list --porcelain 2>/dev/null | awk 'NR==1{sub(/^worktree +/,""); print}')
  if [ -n "${_main_wt:-}" ] && [ -d "$_main_wt/vendor_tb/tests/lib" ]; then
    LIB=$_main_wt/vendor_tb/tests/lib
  fi
fi
[ -d "$LIB" ] || { echo "找不到厂商 tests/lib（crt0_hp.s 的 include 依赖）" >&2; exit 3; }

# xthead profile：必须能汇编 th.*/sync/CMO（与 verification/tb/vendor/build_case.sh 的 MARCH_XT 同源；
# 该文件只服务厂商用例表，这里复制一份并在此注释锚定）。
MARCH="-mno-ldi -mno-ldd -mno-ldr -mno-condmv -mno-ext -mno-rev -mno-mula \
 -mno-addsl -mno-addsluw -mno-srri -mno-srriw -mno-ipush -mno-fldr -mno-fclass \
 -mno-fmvhw32 -march=rv64imafdcv_zicbom_zicbop_zicboz_zicond1p0_zihintntl0p2_zihintpause_zawrs_zfa0p1_zfbfmin0p8_zfh_zca_zcd_zba_zbb_zbc_zbs_zvfbfmin0p8_zvfbfwma0p8_svinval_svpbmt_xtheadc_xtheadvdot -mabi=lp64d -mcmodel=medany"

log() { printf '[official_ext] %s\n' "$*" >&2; }

mkdir -p "$OUT" "$LATEST" "$BUILDDIR"

# ---- 1) 编译 ---------------------------------------------------------------
declare -A BUILD_RC
log "编译 ${#RUN_CASES[@]} 例（crt0=$(basename "$CRT0")）"
for c in "${RUN_CASES[@]}"; do
  src=$EXT_DIR/$c/$c.s
  ed=$BUILDDIR/$c
  mkdir -p "$ed"
  blog=$OUT/build-$c.log
  if [ ! -f "$src" ]; then
    echo "missing source $src" > "$blog"; BUILD_RC[$c]=1; continue
  fi
  {
    echo "== $GCC -c $CRT0"
    $GCC $MARCH -O2 -I "$LIB" -I "$COMMON" -c "$CRT0" -o "$ed/crt0.o" &&
    echo "== $GCC -c $src" &&
    $GCC $MARCH -O2 -I "$LIB" -I "$COMMON" -c "$src" -o "$ed/$c.o" &&
    echo "== link $c.elf"
    # 直接调 ld（不经 gcc driver）：linker_hp.lcf 用 `crt0.o (.text)` 按文件名取启动
    # 目标，必须在 $ed 为 cwd 且输入名恰为 crt0.o，否则 ld 会去 multilib 里找同名文件。
    ( cd "$ed" && $LD -T "$ROOT/$LCF" crt0.o "$c.o" -o "$c.elf" ) &&
    echo "== elf2hex" &&
    python3 "$ELF2HEX" "$ed/$c.elf" "$ed/$c.hex" --base 0x80000000 --json "$ed/$c.json"
  } > "$blog" 2>&1
  if [ -f "$ed/$c.elf" ] && [ -f "$ed/$c.hex" ]; then
    BUILD_RC[$c]=0
    cp -f "$ed/$c.elf" "$ed/$c.hex" "$OUT/" 2>/dev/null
  else
    BUILD_RC[$c]=1
    log "BUILD FAIL $c（$blog）"
  fi
done

# ---- 1b) build-only：只编译用例（供 utils/coverage_report.sh 复用）---------
if [ "$BUILD_ONLY" -eq 1 ]; then
  n_bad=0
  for c in "${RUN_CASES[@]}"; do
    [ "${BUILD_RC[$c]:-1}" = "0" ] || { n_bad=$((n_bad+1)); log "BUILD FAIL $c"; }
  done
  log "build-only: ${#RUN_CASES[@]} 例 -> $BUILDDIR（失败 $n_bad）"
  [ "$n_bad" -eq 0 ] || exit 1
  exit 0
fi

# ---- 2) 仿真器（与 run_vendor_tb.sh 同指纹口径；复用已构建的官方 vsim）----
if [ -n "${OFFICIAL_SIM:-}" ]; then
  SIMBIN=$OFFICIAL_SIM
else
  FILES="$(find rtl -name '*_pkg.sv' | sort) $(find rtl -name '*.sv' ! -name '*_pkg.sv' | sort)"
  VB_SRCS="verification/tb/vendor/tb_vendor_core.sv verification/tb/vendor/vendor_axi_ram.sv $FILES"
  VFP=$( { for f in $VB_SRCS; do stat -c '%n %s %Y' "$f"; done; } | md5sum | cut -d' ' -f1 )
  OFFICIAL_VSIM=$ROOT/logs/vendor_tb/build/vsim
  if [ -x "$OFFICIAL_VSIM/vendor_sim" ] && [ -f "$OFFICIAL_VSIM/.src_fp" ] \
     && [ "$(< "$OFFICIAL_VSIM/.src_fp")" = "$VFP" ]; then
    SIMBIN=$OFFICIAL_VSIM/vendor_sim
    log "复用官方 vsim（源码指纹 $VFP 一致）"
  else
    SIMBIN=$BUILDDIR/vsim/vendor_sim
    VFPF=$(dirname "$SIMBIN")/.src_fp
    mkdir -p "$(dirname "$SIMBIN")"
    if [ ! -x "$SIMBIN" ] || [ ! -f "$VFPF" ] || [ "$(< "$VFPF")" != "$VFP" ]; then
      log "Verilator 编译 official TB -> $(dirname "$SIMBIN")"
      verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
        --top-module tb_vendor_core -j 8 -Mdir "$(dirname "$SIMBIN")" -o vendor_sim \
        verification/tb/vendor/tb_vendor_core.sv verification/tb/vendor/vendor_axi_ram.sv $FILES \
        > "$OUT/verilator_build.log" 2>&1 \
        || { log "FATAL: Verilator 编译失败（$OUT/verilator_build.log）"; exit 3; }
      printf '%s\n' "$VFP" > "$VFPF"
    fi
  fi
fi
[ -x "$SIMBIN" ] || { log "FATAL: 仿真二进制不可执行：$SIMBIN"; exit 3; }

# ---- 2b) ENABLE_RVV=0 对照仿真器（只服务 RVV_DIS_LIST）----------------------
SIMBIN_DIS=""
need_dis=0
for c in "${RUN_CASES[@]}"; do
  case " $RVV_DIS_LIST " in *" $c "*) need_dis=1 ;; esac
done
if [ "$need_dis" -eq 1 ]; then
  if [ -n "${OFFICIAL_SIM_DIS:-}" ]; then
    SIMBIN_DIS=$OFFICIAL_SIM_DIS
  else
    FILES_D="$(find rtl -name '*_pkg.sv' | sort) $(find rtl -name '*.sv' ! -name '*_pkg.sv' | sort)"
    VFP_D=$( { for f in verification/tb/vendor/tb_vendor_core.sv verification/tb/vendor/vendor_axi_ram.sv $FILES_D; do
                 stat -c '%n %s %Y' "$f"; done; printf '%s\n' "$RVV_DIS_DEF"; } | md5sum | cut -d' ' -f1 )
    SIMBIN_DIS=$BUILDDIR/vsim_dis/vendor_sim
    VFPF_D=$(dirname "$SIMBIN_DIS")/.src_fp
    mkdir -p "$(dirname "$SIMBIN_DIS")"
    if [ ! -x "$SIMBIN_DIS" ] || [ ! -f "$VFPF_D" ] || [ "$(< "$VFPF_D")" != "$VFP_D" ]; then
      log "Verilator 编译 V=0 对照 TB（$RVV_DIS_DEF）-> $(dirname "$SIMBIN_DIS")"
      verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
        $RVV_DIS_DEF --top-module tb_vendor_core -j 8 \
        -Mdir "$(dirname "$SIMBIN_DIS")" -o vendor_sim \
        verification/tb/vendor/tb_vendor_core.sv verification/tb/vendor/vendor_axi_ram.sv $FILES_D \
        > "$OUT/verilator_build_dis.log" 2>&1 \
        || { log "FATAL: V=0 对照 Verilator 编译失败（$OUT/verilator_build_dis.log）"; exit 3; }
      printf '%s\n' "$VFP_D" > "$VFPF_D"
    fi
  fi
  [ -x "$SIMBIN_DIS" ] || { log "FATAL: V=0 对照仿真二进制不可执行：$SIMBIN_DIS"; exit 3; }
fi

run_one() {
  local c=$1
  local ed=$BUILDDIR/$c
  local boot=0x80000000 hbase=0x80000000
  if [ -f "$ed/$c.json" ]; then
    read -r boot hbase < <(python3 -c \
      'import json,sys; m=json.load(open(sys.argv[1])); print(hex(m["entry"]), hex(m["base"]))' "$ed/$c.json")
  fi
  local sim=$SIMBIN
  if [ -n "$SIMBIN_DIS" ]; then
    case " $RVV_DIS_LIST " in *" $c "*) sim=$SIMBIN_DIS ;; esac
  fi
  "$sim" +case="$c" +hex="$ed/$c.hex" +report="$OUT/$c.report" \
      +print="$OUT/$c.print.log" +max_cycles="$MAX_CYCLES" +latency=1 \
      +boot_pc="$boot" +hex_base="$hbase" +no_shadow_prf \
      +trace="$OUT/$c.trace" +fault_trace="$OUT/$c.fault" > "$OUT/$c.sim.log" 2>&1
  echo $? > "$OUT/$c.rc"
}
export -f run_one
export SIMBIN SIMBIN_DIS RVV_DIS_LIST BUILDDIR OUT MAX_CYCLES

list=""
for c in "${RUN_CASES[@]}"; do
  if [ "${BUILD_RC[$c]:-1}" != "0" ]; then echo "RESULT $c BLOCKED 0" > "$OUT/$c.sim.log"; continue; fi
  list="$list $c"
done
log "Verilator 并行运行（jobs=$JOBS, max_cycles=$MAX_CYCLES）"
printf '%s\n' $list | xargs -P "$JOBS" -I{} bash -c 'run_one {}'

# ---- 2b) 可选 ISS 对拍（同一份 main，ISS 专用最小 crt0）---------------------
#   只对 xThead 语义用例做：RVV 用例的期望是"当前 RTL 非法化"，与 ISS（RVV 模型
#   已实现）本来就不同；CSR 用例依赖 RTL 的 as-built 异常口径，也不进 ISS。
ISS_CASES=(cust_ext_bit cust_ext_memidx_lr cust_ext_memidx_sr cust_ext_cmo cust_ext_arith cust_ext_mempair cust_ext_sync)
declare -A ISS_STATUS ISS_NOTE
n_iss_pass=0; n_iss_fail=0; n_iss_skip=0
if [ "$ISS" -eq 1 ]; then
  if ! command -v go >/dev/null 2>&1; then
    log "--iss: 未找到 go，跳过 ISS 对拍"
    for c in "${ISS_CASES[@]}"; do ISS_STATUS[$c]="SKIP"; ISS_NOTE[$c]="go not found"; n_iss_skip=$((n_iss_skip+1)); done
  else
    iss_one() {
      local c=$1 ed=$2
      local d="$ed/iss"; mkdir -p "$d"
      local dabs; dabs=$(realpath "$d")
      $GCC $MARCH -O2 -I "$COMMON" -c "$ROOT/verification/tb/vendor/ext_cases/common/crt0_iss.s" -o "$d/crt0.o" &&
      $GCC $MARCH -O2 -Wa,--defsym,ISS_BUILD=1 -I "$COMMON" -c "$ROOT/verification/tb/vendor/ext_cases/$c/$c.s" -o "$d/$c.o" &&
      env -C "$d" $LD -T "$ROOT/$LCF" crt0.o "$c.o" -o "$c.elf" || { echo "BUILD_FAIL"; return 1; }
      go -C "$ROOT/models/iss" run ./cmd/openpifiss --elf "$dabs/$c.elf" --tohost 0x8000f000 \
         --max-insn 2000000 > "$d/iss.log" 2>&1
      echo "rc=$?"
    }
    export -f iss_one
    export ROOT MARCH COMMON LCF GCC LD
    for c in "${ISS_CASES[@]}"; do
      if [ "${BUILD_RC[$c]:-1}" != "0" ]; then
        ISS_STATUS[$c]="SKIP"; ISS_NOTE[$c]="RTL build failed"; n_iss_skip=$((n_iss_skip+1)); continue
      fi
      r=$(iss_one "$c" "$BUILDDIR/$c")
      if echo "$r" | grep -qE '^rc=0$' && grep -qE 'exited=true' "$BUILDDIR/$c/models/iss/iss.log"; then
        ISS_STATUS[$c]="PASS"; n_iss_pass=$((n_iss_pass+1))
      else
        ISS_STATUS[$c]="FAIL"; ISS_NOTE[$c]="$(echo "$r" | tail -1)"
        n_iss_fail=$((n_iss_fail+1))
      fi
    done
    log "ISS: PASS=$n_iss_pass FAIL=$n_iss_fail SKIP=$n_iss_skip"
  fi
fi

# ---- 3) 汇总 ---------------------------------------------------------------
declare -A STATUS CYC NOTE GOT
n_pass=0; n_fail=0; n_block=0
for c in "${RUN_CASES[@]}"; do
  CYC[$c]="—"
  if [ "${BUILD_RC[$c]:-1}" != "0" ]; then
    STATUS[$c]=BLOCKED; NOTE[$c]="build: $OUT/build-$c.log"; n_block=$((n_block+1)); continue
  fi
  simlog=$OUT/$c.sim.log
  line=$(grep -oE "RESULT $c (PASS|FAIL) [0-9]+" "$simlog" 2>/dev/null | tail -1 || true)
  GOT[$c]=$( [ -f "$OUT/$c.print.log" ] && printf '%s' "$(< "$OUT/$c.print.log")" || printf '<missing>' )
  if [ -z "$line" ]; then
    if grep -qE "Assertion failed" "$simlog" 2>/dev/null; then
      STATUS[$c]=FAIL; NOTE[$c]="RTL assert: $(grep -oE 'Assertion failed.*' "$simlog" | head -1 | cut -c1-150)"
      n_fail=$((n_fail+1))
    else
      STATUS[$c]=BLOCKED; NOTE[$c]="无 RESULT 行（$simlog）"; n_block=$((n_block+1))
    fi
    continue
  fi
  st=$(echo "$line" | awk '{print $3}'); CYC[$c]=$(echo "$line" | awk '{print $4}')
  if [ "$st" = PASS ] && [ "${GOT[$c]}" = "${EXT_EXPECT[$c]}" ]; then
    STATUS[$c]=PASS; n_pass=$((n_pass+1))
  elif [ "$st" = PASS ]; then
    STATUS[$c]=FAIL; NOTE[$c]="print 流不符（期望 '${EXT_EXPECT[$c]}'）"; n_fail=$((n_fail+1))
  else
    STATUS[$c]=FAIL
    NOTE[$c]=$(grep -oE '^REASON .*' "$simlog" | tail -1 | cut -c8-120 || true)
    tr=$(grep -oE 'fault_pc=[0-9a-f]+ cause=[0-9a-f]+' "$simlog" | head -1 || true)
    [ -n "$tr" ] && NOTE[$c]="${NOTE[$c]:-} $tr"
    n_fail=$((n_fail+1))
  fi
done

SUM=$OUT/summary.md
{
  echo "# official_ext @ OPENPIF — $TS（${#RUN_CASES[@]} 例）"
  echo
  echo "- 入口：\`bash utils/run_vendor_ext.sh$( [ -n "$CASES" ] && echo " --cases $CASES" )\`"
  echo "- 仿真器：Verilator · 二进制 \`$SIMBIN\`"
  echo "- TB：\`verification/tb/vendor/tb_vendor_core.sv\` + \`vendor_axi_ram.sv\`（与参考 TB 全量例同一顶层）"
  echo "- 镜像：\`verification/tb/vendor/linker_hp.lcf\`（0x8000_0000）+ \`crt0_hp.s\`"
  echo "- 判据：RESULT PASS **且** print.log == 期望流"
  echo
  echo "PASS=$n_pass"
  echo "FAIL=$n_fail"
  echo "BLOCKED=$n_block"
  if [ "$ISS" -eq 1 ]; then
    echo "ISS_PASS=$n_iss_pass"
    echo "ISS_FAIL=$n_iss_fail"
    echo "ISS_SKIP=$n_iss_skip"
  fi
  echo
  echo "| case | status | cycles | print(期望/实际) | ISS | purpose | note |"
  echo "|---|---|---|---|---|---|---|"
  for c in "${RUN_CASES[@]}"; do
    echo "| $c | ${STATUS[$c]} | ${CYC[$c]} | \`${EXT_EXPECT[$c]}\` / \`${GOT[$c]:-—}\` | ${ISS_STATUS[$c]:-—} | ${EXT_PURPOSE[$c]} | ${NOTE[$c]:-—} |"
  done
  echo
  echo "- RTL fp: \`$(bash utils/rtl_fingerprint.sh 2>/dev/null | tail -1)\`"
} > "$SUM"
cp -f "$SUM" "$LATEST/summary.md"
mkdir -p "$LATEST/evidence"
for c in "${RUN_CASES[@]}"; do
  for f in "$OUT/$c.sim.log" "$OUT/$c.report" "$OUT/$c.print.log"; do
    [ -f "$f" ] && cp -f "$f" "$LATEST/evidence/$(basename "$f" | sed "s/^/${c}./")"
  done
done

log "PASS=$n_pass FAIL=$n_fail BLOCKED=$n_block -> $LATEST/summary.md"
[ "$n_fail" -eq 0 ] && [ "$n_block" -eq 0 ] || exit 1
[ "$ISS" -eq 1 ] && [ "$n_iss_fail" -ne 0 ] && exit 1
exit 0
