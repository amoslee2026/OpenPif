#!/usr/bin/env bash
# verification/tb/unit/fpu/run.sh — FPU（F/D/Zfh 标量浮点）单元回归（Verilator --binary --timing，确定性）
#
# 用法: bash verification/tb/unit/fpu/run.sh [tb_name ...]
#   缺省跑 verification/tb/unit/fpu 下全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/。
#   编译前先用 verification/tb/unit/fpu/gen_vectors.py 生成 build/vectors_top.txt（不把派生
#   期望值入库）；生成器的期望值来自独立参考模型 fp_ref.py（Fraction 精确运算），
#   不调用 rtl/gen 里任何 Pif 模型，因此是一次真正的「双实现对拍」。
#   退出码 0 仅当所有 TB 打印 "TB <name>: PASS n, FAIL 0"。
#
# 依赖：verilator（>= 5.0，需 --binary 与 --timing）、python3（>= 3.6，仅标准库）。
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

COMMON=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
)
# tb_fp_req_sideband 直接调用 decode/issue 的包级函数（I-10 的字段所有权边界），
# 两个包都只依赖 common，编译代价可忽略，故对所有 TB 一起带上。
FP_SB_PKGS=(
  "$RTL/decode/openpif_decode_pkg.sv"
  "$RTL/issue/pkg/openpif_issue_pkg.sv"
)
FPU_PKG="$RTL/fpu/pkg/openpif_fpu_pkg.sv"
FPU_RTL=(
  "$RTL"/fpu/openpif_fp_unpack.sv
  "$RTL"/fpu/openpif_fp_f2f_lane.sv
  "$RTL"/fpu/openpif_fp_i2f_lane.sv
  "$RTL"/fpu/openpif_fp_f2i_lane.sv
  "$RTL"/fpu/openpif_fp_add_pipe.sv
  "$RTL"/fpu/openpif_fp_mul_pipe.sv
  "$RTL"/fpu/openpif_fp_nr_pipe.sv
  "$RTL"/fpu/openpif_fp_fma_lane.sv
  "$RTL"/fpu/openpif_fp_fma_pipe.sv
  "$RTL"/fpu/openpif_fp_cvt_pipe.sv
  "$RTL"/fpu/openpif_fp_sqrt_seq.sv
  "$RTL"/fpu/openpif_fdsu.sv
  "$RTL"/fpu/openpif_fpu_top.sv
)
# tb_fpu_add_equiv 的 golden：从 main 原样拷来的旧加法通道（只改模块名 ref_*），
# 用于「旧 RTL vs 1-05 迭代单元」双门对拍（见该 TB 头部说明）。
REF_ADD=(
  "$HERE"/ref_fp_add_lane.sv
  "$HERE"/ref_fp_add_pipe.sv
)
# tb_fpu_mul_equiv 的 golden：从 main 原样拷来的旧乘法通道（模块名改 ref_*）。
REF_MUL=(
  "$HERE"/ref_fp_mul_lane.sv
  "$HERE"/ref_fp_mul_pipe.sv
)
# tb_fpu_cvt_equiv 的 golden：从 main 原样拷来的「18 条生成核并联」转换实现（模块名改 ref_*）
REF_CVT=(
  "$HERE"/ref_fp_cvt_pipe.sv
)
# rtl/gen：只取本 block 实际实例化的生成核（H/S/D 三套配置）
GEN=(
  "$RTL"/gen/Pif_fp_add_dr/*/*.sv
  "$RTL"/gen/Pif_fp_cmp/*/*.sv
  "$RTL"/gen/Pif_fp_max2/*/*.sv
  "$RTL"/gen/Pif_fp_mult_dr/*/*.sv
  "$RTL"/gen/Pif_fp_madd_dr/*/*.sv
  "$RTL"/gen/Pif_fp_div_seq_dr/*/*.sv
  "$RTL"/gen/Pif_piped_fp_sqrt_dr/*/*.sv
  "$RTL"/gen/Pif_fp_fp2fp_dr/*/*.sv
  "$RTL"/gen/Pif_fp_fxp2fp_dr/*/*.sv
  "$RTL"/gen/Pif_fp_fp2fxp_dr/*/*.sv
)

if [ "$#" -gt 0 ]; then
  TBS=("$@")
else
  TBS=()
  for f in "$HERE"/tb_*.sv; do
    TBS+=("$(basename "$f" .sv)")
  done
fi

# 向量表路径：tb_fpu_top 的缺省值是相对本目录的 "build/vectors_top.txt"
# （因此仍然 cd 到 $HERE 启动）；构建目录被 BUILD_DIR / WBS_LOG_ID 改写时，
# 用 +vectors= 传绝对路径，避免隔离构建读到别的目录（假红）。
mkdir -p "$BUILD"

echo "== 生成向量表（独立参考模型）=="
if ! ( cd "$HERE" && python3 gen_vectors.py --out "$BUILD" ); then
  echo "GEN-FAIL (gen_vectors.py)"
  exit 1
fi

pass=0
fail=0
total_checks=0
declare -a FAILED

for tb in "${TBS[@]}"; do
  src="$HERE/$tb.sv"
  if [ ! -f "$src" ]; then
    echo "MISSING $tb"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  obj="$BUILD/$tb"
  log="$BUILD/$tb.log"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  if ! verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-UNUSEDPARAM \
        -Wno-DECLFILENAME -Wno-TIMESCALEMOD --language 1800-2017 \
        --top-module "$tb" -Mdir "$obj" -o "$tb" \
        "${COMMON[@]}" "${FP_SB_PKGS[@]}" "$FPU_PKG" "${FPU_RTL[@]}" "${GEN[@]}" \
        "${REF_ADD[@]}" "${REF_MUL[@]}" "${REF_CVT[@]}" "$src" > "$log" 2>&1; then
    echo "BUILD-FAIL $tb (see $log)"
    fail=$((fail + 1))
    FAILED+=("$tb")
    continue
  fi
  if ! ( cd "$HERE" && timeout 600 "$obj/$tb" +vectors="$BUILD/vectors_top.txt" ) >> "$log" 2>&1; then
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
  total_checks=$((total_checks + np + nf))
  if [ "$nf" -ne 0 ]; then
    echo "TB $tb: PASS $np, FAIL $nf"
    fail=$((fail + 1))
    FAILED+=("$tb")
  else
    echo "TB $tb: PASS $np, FAIL $nf"
    pass=$((pass + 1))
  fi
done

echo "fpu unit: pass=$pass fail=$fail checks=$total_checks"
if [ "$fail" -ne 0 ]; then
  echo "FAILED: ${FAILED[*]}"
  echo "RESULT: FAIL"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
