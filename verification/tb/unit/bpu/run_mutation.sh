#!/usr/bin/env bash
# verification/tb/unit/bpu/run_mutation.sh — O-02 变异演示：关掉 uBTB 写旁路或逐项删除，新用例必须 FAIL
#
# 用法: bash verification/tb/unit/bpu/run_mutation.sh [bypass|delete|both]
#   在 build-mut/<mut>/ 下复制 rtl/bpu/openpif_ubtb.sv 并做单点变异，编译
#   tb_openpif_ubtb 后运行；预期输出 `FAILED tb_openpif_ubtb`（证明新用例确实咬住该特性）。
#   退出码 0 = 变异被用例抓住（FAIL as expected）；1 = 变异未被抓住（用例失效）。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
if [ -n "${WBS_LOG_ID:-}" ]; then
  ID_SUFFIX="-$(printf '%s' "$WBS_LOG_ID" | tr -c 'A-Za-z0-9._-' '-')"
else
  ID_SUFFIX=""
fi
BUILD="${BUILD_DIR:-$HERE/build$ID_SUFFIX}/mut"
RTL_MEM="$ROOT/rtl/mem"
if [ "$#" -gt 0 ]; then
  MUTS=("$@")
else
  MUTS=(bypass delete i8dup i178)
fi

SIM_SRC=(
  "$ROOT/rtl/common/openpif_params_pkg.sv"
  "$ROOT/rtl/bpu/openpif_bpu_pkg.sv"
  "$RTL_MEM/openpif_sram_model.sv"
  "$RTL_MEM/openpif_sram_bpu_ubtb.sv"
)
BPU_SRC=("$ROOT/rtl/bpu/openpif_ubtb.sv")

rc=0
for mut in "${MUTS[@]}"; do
  d="$BUILD/$mut"
  mkdir -p "$d"
  cp "$ROOT/rtl/bpu/openpif_ubtb.sv"      "$d/openpif_ubtb.sv"
  cp "$ROOT/rtl/bpu/openpif_ubtb_wr.svh"  "$d/openpif_ubtb_wr.svh"
  cp "$ROOT/rtl/bpu/openpif_ubtb_arr.svh" "$d/openpif_ubtb_arr.svh"
  # `include 切片：副本内改成同目录段文件（-I"$d" 优先），单点变异才能落到段里。
  sed -i -E 's#`include "rtl/bpu/(openpif_ubtb_(wr|arr)\.svh)"#`include "\1"#' "$d/openpif_ubtb.sv"
  cp "$d/openpif_ubtb.sv" "$d/openpif_ubtb.orig.sv"   # cmp 基准（含改写后的 include 行）
  mut_files=("$d/openpif_ubtb.sv" "$d/openpif_ubtb_wr.svh" "$d/openpif_ubtb_arr.svh")
  case "$mut" in
    bypass)
      # 关掉写旁路：读数据恒取阵列输出 ⇒ 同拍写→读看不到新项
      sed -i -E 's/\(!inv_busy_q && rd_en\[b\]\[s\] && wr_en\[b\]\[s\] &&/(1'"'"'b0 \&\& rd_en[b][s] \&\& wr_en[b][s] \&\&/' "${mut_files[@]}"
      desc="bypass disabled"
      ;;
    delete)
      # 关掉逐项删除：删除请求不再产生写
      sed -i -E 's/if \(i_del_valid\[b\] && !i_del_soft\[b\] &&/if (1'"'"'b0 \&\& i_del_valid[b] \&\& !i_del_soft[b] \&\&/' "${mut_files[@]}"
      desc="per-entry delete disabled"
      ;;
    i178)
      # **I-178 修复自检**：把读侧 bank 旋转退回"端口 b ≡ bank b"（旧行为），
      # 定向用例（r=1、pc[5:4]=2 应命中端口 1）必须 FAIL。
      sed -i -E "s/blk_of_bank\[k\] = 2'\(k\) - i_rd_base;/blk_of_bank[k] = 2'(k);/" "${mut_files[@]}"
      sed -i -E "s/automatic logic \[1:0\] k = i_rd_base \+ 2'\(b\);/automatic logic [1:0] k = 2'(b);/" "${mut_files[@]}"
      desc="I-178 read-bank rotation reverted"
      ;;
    i8dup)
      # **断言自检**（I-8，2026-12-01）：把"同 off 优先落同一槽"改成"落另一槽"
      # ⇒ 同 off 被写进另一槽，人为造出**真重复**；posedge 采样的 I-8 断言必须报。
      # 证明"改成沿采样"没有丢掉真重复检测能力（不是靠改采样掩盖问题）。
      sed -i -E 's/if \(\|same\) return same & \(~same \+ \{\{/if (|same) return (same[0] ? SLOT1_OH : SLOT0_OH); if (|same) return same \& (~same + {{/' "${mut_files[@]}"
      desc="I-8 real duplicate injection"
      ;;
    *)
      echo "unknown mutation: $mut" >&2
      exit 2
      ;;
  esac
  if cmp -s "$d/openpif_ubtb.orig.sv" "$d/openpif_ubtb.sv" &&
     cmp -s "$ROOT/rtl/bpu/openpif_ubtb_wr.svh"  "$d/openpif_ubtb_wr.svh" &&
     cmp -s "$ROOT/rtl/bpu/openpif_ubtb_arr.svh" "$d/openpif_ubtb_arr.svh"; then
    echo "MUTATION-NOT-APPLIED $mut" >&2
    rc=1
    continue
  fi
  if ! verilator --binary --timing -j 0 -Wno-fatal -Wno-UNUSEDPARAM -DSIM \
        -I"$d" -I"$ROOT" \
        --top-module tb_openpif_ubtb -Mdir "$d/obj" \
        "${SIM_SRC[@]}" "$d/openpif_ubtb.sv" \
        "$HERE/tb_openpif_ubtb.sv" >"$d/build.log" 2>&1; then
    echo "BUILD-FAIL $mut (see $d/build.log)" >&2
    rc=1
    continue
  fi
  out=$("$d/obj/Vtb_openpif_ubtb" 2>&1)
  echo "$out" > "$d/run.log"
  first_fail=$(printf '%s\n' "$out" | grep -E '^FAIL ' | head -1)
  caught=0
  if printf '%s\n' "$out" | grep -q '^FAILED tb_openpif_ubtb$'; then caught=1; fi
  # i8dup 是**断言**自检：Verilator 的 $error 可能先于 TB 汇总行退出 ⇒ 认断言消息
  if [ "$mut" = "i8dup" ] && printf '%s\n' "$out" | grep -q 'two slots of block'; then
    caught=1
    first_fail="I-8 assertion fired: $(printf '%s\n' "$out" | grep -m1 'two slots of block')"
  fi
  if [ "$caught" = "1" ]; then
    echo "CAUGHT $mut ($desc): $first_fail"
  else
    echo "NOT-CAUGHT $mut ($desc)"
    rc=1
  fi
done
exit "$rc"
