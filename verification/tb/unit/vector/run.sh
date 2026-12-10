#!/usr/bin/env bash
# verification/tb/unit/vector/run.sh — RVV 1.0 P1（vset 族 + 向量 CSR）单元回归
#
# 用法: bash verification/tb/unit/vector/run.sh [tb_name ...]
#   缺省跑本目录全部 tb_*.sv；每个 TB 独立编译到 build/<tb>/。
#   退出码 0 仅当所有 TB 打印 "RESULT: PASS"。
#
# 依赖：verilator（>= 5.0，需 --binary 与 --timing）。
# 默认 build/log 目录在设 WBS_LOG_ID 时加 -<id> 后缀（并行 agent 互不覆盖）。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
if [ -n "${WBS_LOG_ID:-}" ]; then
  ID_SUFFIX="-$(printf '%s' "$WBS_LOG_ID" | tr -c 'A-Za-z0-9._-' '-')"
else
  ID_SUFFIX=""
fi
BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX}"
RTL="${RTL_OVERRIDE:-$ROOT/rtl}"
JOBS=$(nproc 2>/dev/null || echo 2)

COMMON=(
  "$RTL/common/openpif_params_pkg.sv"
  "$RTL/common/openpif_types_pkg.sv"
)
VECTOR=(
  "$RTL/vector/openpif_vec_defs_pkg.sv"
  "$RTL/vector/openpif_vec_ctrl.sv"
  # P2a：向量寄存器堆 + busy 记分板（tb_vreg 用）
  "$RTL/vector/openpif_vregfile.sv"
  "$RTL/vector/openpif_vreg_scoreboard.sv"
  # P2b 切片 1：整数向量 ALU（tb_vec_alu 用）
  "$RTL/vector/openpif_vec_alu_pkg.sv"
  "$RTL/vector/openpif_vec_alu.sv"
  # G2a：XTheadVdot（S4 起被 openpif_vec_top 例化——pkg 必须先于使用者）
  "$RTL/vector/openpif_vdot_pkg.sv"
  "$RTL/vector/openpif_vdot.sv"
  # S3 基底：向量访存元素定序器（tb_vec_mem 用；接口基座，见 VectorMem 契约）
  "$RTL/vector/openpif_vec_mem.sv"
  # RVV 全形式定序器（strided/indexed/segment/FOF；tb_vec_mem_ext 用）
  "$RTL/vector/openpif_vec_mem_ext.sv"
  # S5：向量 FP（tb_vec_fp 用；复用 rtl/fpu 管道，fpu_pkg 先于使用者）
  "$RTL/fpu/pkg/openpif_fpu_pkg.sv"
  "$RTL/fpu/openpif_fp_unpack.sv"
  "$RTL/fpu/openpif_fp_add_pipe.sv"
  "$RTL/fpu/openpif_fp_mul_pipe.sv"
  "$RTL/fpu/openpif_fp_nr_pipe.sv"
  "$RTL/fpu/openpif_fp_fma_lane.sv"
  "$RTL/fpu/openpif_fp_fma_pipe.sv"
  "$RTL/fpu/openpif_fp_f2f_lane.sv"
  "$RTL/fpu/openpif_fp_f2i_lane.sv"
  "$RTL/fpu/openpif_fp_i2f_lane.sv"
  "$RTL/fpu/openpif_fp_cvt_pipe.sv"
  "$RTL/fpu/openpif_fp_sqrt_seq.sv"
  "$RTL/fpu/openpif_fdsu.sv"
  # FDSU/转换的生成核（rtl/gen，与 verification/tb/unit/fpu 同清单口径）
  "$RTL"/gen/Pif_fp_add_dr/*/*.sv
  "$RTL"/gen/Pif_fp_cmp/*/*.sv
  "$RTL"/gen/Pif_fp_max2/*/*.sv
  "$RTL"/gen/Pif_fp_mult_dr/*/*.sv
  "$RTL"/gen/Pif_fp_madd_dr/*/*.sv
  "$RTL"/gen/Pif_fp_div_seq_dr/*/*.sv
  "$RTL"/gen/Pif_piped_fp_sqrt_dr/*/*.sv
  "$RTL"/gen/Pif_fp_fp2fp_dr/*/*.sv
  "$RTL"/gen/Pif_fp_fxp2fp_dr/*/*.sv
  "$RTL/vector/openpif_vec_fp.sv"
  # P2b 切片 2a：向量执行核（tb_vec_top 用）
  "$RTL/vector/openpif_vec_top.sv"
  # S2/M4：向量执行簇（tb_vu_exec 用：vu_exec + vregfile/scoreboard/vec_top/alu）
  "$RTL/exec/pkg/openpif_exec_pkg.sv"
  "$RTL/vector/openpif_vu_exec.sv"
  # ex_sys（tb_ex_sys_i2_mut 用）：I-2 断言范围回归/变异
  "$RTL/csr/pkg/openpif_csr_pkg.sv"
  "$RTL/decode/openpif_decode_pkg.sv"
  "$RTL/exec/openpif_ex_sys.sv"
)

# --mut-i2：变异构建（-DQY_MUT_EX_SYS_I2）——真 CSR 的 rd 被扰动，I-2 必须报
MUT_I2=0
if [ "${1:-}" = "--mut-i2" ]; then MUT_I2=1; shift; fi
if [ "$#" -gt 0 ]; then
  TBS=("$@")
else
  TBS=()
  for f in "$HERE"/tb_*.sv; do
    TBS+=("$(basename "$f" .sv)")
  done
fi

mkdir -p "$BUILD"

pass=0
fail=0

for tb in "${TBS[@]}"; do
  src="$HERE/$tb.sv"
  if [ ! -f "$src" ]; then
    echo "MISSING $tb"
    fail=$((fail + 1))
    continue
  fi
  obj="$BUILD/$tb"
  log="$BUILD/$tb.log"
  mkdir -p "$obj"
  EXTRA=()
  [ "$MUT_I2" -eq 1 ] && EXTRA+=(-DQY_MUT_EX_SYS_I2)
  # tb_decode_vf 需要在 ENABLE_RVV=1 构建下才看得到数据类向量的合法路径
  [ "$tb" = "tb_decode_vf" ] && EXTRA+=(-DOPENPIF_RVV)
  if ! verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-UNUSEDPARAM \
        -Wno-DECLFILENAME -Wno-TIMESCALEMOD --language 1800-2017 \
        "${EXTRA[@]}" --top-module "$tb" -Mdir "$obj" -o "$tb" \
        "${COMMON[@]}" "${VECTOR[@]}" "$src" > "$log" 2>&1; then
    echo "BUILD-FAIL $tb (see $log)"
    fail=$((fail + 1))
    continue
  fi
  timeout 300 "$obj/$tb" >> "$log" 2>&1
  rc=$?
  # 变异构建下 $error 会让进程非零退出——这正是"断言触发"的信号，交给下面的 rg 判
  if [ "$MUT_I2" -eq 0 ] && [ "$rc" -ne 0 ]; then
    echo "RUN-FAIL $tb (see $log)"
    fail=$((fail + 1))
    continue
  fi
  if [ "$MUT_I2" -eq 1 ]; then
    if grep -qF "I-2" "$log"; then
      echo "PASS $tb (mut-i2)  [I-2 在真 CSR 被扰动时仍触发]"
      pass=$((pass + 1))
    else
      echo "FAIL $tb (mut-i2): I-2 未触发 => 判据被放宽"; fail=$((fail + 1))
    fi
    continue
  fi
  # 正常构建：I-2 消息不得出现（vset 不属该范围；真 CSR 的 rd 就是旧值）
  if grep -qF "rd must be the old CSR read value" "$log"; then
    echo "FAIL $tb: I-2 在正常构建被触发（收窄失效）"; fail=$((fail + 1)); continue
  fi
  if grep -q "^RESULT: PASS" "$log"; then
    line=$(grep "checks=" "$log" | tail -1)
    echo "PASS $tb  [$line]"
    pass=$((pass + 1))
  else
    echo "FAIL $tb (see $log)"
    fail=$((fail + 1))
    continue
  fi
  # vdot 合法性判据必须两端都钉（G2 判据 ④）：misa.V=0（-DOPENPIF_RVV_DIS）
  # 构建下 14 条全部非法、且不进向量执行账目。tb_vdot_dec 自带两端期望。
  if [ "$MUT_I2" -eq 0 ] && [ "$tb" = "tb_vdot_dec" ]; then
    objd="$BUILD/${tb}_rvvdis"
    logd="$BUILD/${tb}_rvvdis.log"
    mkdir -p "$objd"
    if verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-UNUSEDPARAM \
          -Wno-DECLFILENAME -Wno-TIMESCALEMOD --language 1800-2017 \
          -DOPENPIF_RVV_DIS --top-module "$tb" -Mdir "$objd" -o "$tb" \
          "${COMMON[@]}" "${VECTOR[@]}" "$src" > "$logd" 2>&1 \
       && timeout 300 "$objd/$tb" >> "$logd" 2>&1 \
       && grep -q "^RESULT: PASS" "$logd"; then
      line=$(grep "checks=" "$logd" | tail -1)
      echo "PASS $tb (rvv-dis)  [$line]"
      pass=$((pass + 1))
    else
      echo "FAIL $tb (rvv-dis: misa.V=0 必须全非法) (see $logd)"
      fail=$((fail + 1))
    fi
  fi
done

echo "vector unit: pass=$pass fail=$fail"
if [ "$fail" -ne 0 ]; then
  echo "RESULT: FAIL"
  exit 1
fi
echo "RESULT: ALL PASS"
exit 0
