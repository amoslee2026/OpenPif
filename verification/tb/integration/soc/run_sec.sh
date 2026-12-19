#!/usr/bin/env bash
# run_sec.sh — SoC 数据面安全接入段（IOPMP / Zone / TEE）用例的一键构建 + 运行
#
# 做什么
#   1) Verilator --binary 构建并运行 verification/tb/integration/soc/tb_soc_sec.sv，参数
#      IOPMP_EN=ZONE_EN=TEE_EXT=1（DUT = openpif_soc_fabric，N_CORES=1）→
#      Z/I/T/P 组检查（属性直通、IOPMP 允许/拒绝读写、ERRINFO/中断、TEE 调试/
#      S-U 鉴权、PIC TEE 篡改）；判据 `RESULT tb_soc_sec PASS`。
#   2) 默认参数（IOPMP_EN=ZONE_EN=TEE_EXT=0）只做 elaboration（--lint-only，
#      判据 0 个 %Error）：三级不例化、逐位直连的接线错误在这里拦截；该档的
#      --binary 构建在本树命中 Verilator 5.054 V3 病态（与 pristine main 的
#      verification/tb/integration/soc/run.sh、run_debug.sh 同类），故不纳入本脚本。TB 内仍
#      保留 B 组默认路径 check，需要时用 -G 覆盖单独构建。
#
# 用法:
#   bash verification/tb/integration/soc/run_sec.sh            # 增量构建（源码指纹不变则复用）
#   bash verification/tb/integration/soc/run_sec.sh --rebuild  # 强制重编
#
# 注意：与 run_debug.sh 一致**不加 `--assert`**（Verilator 5.054 在本树上开 --assert
#   会在 V3 阶段 SIGSEGV）；本用例判据全在 TB 侧 check()。
#
# 产物：$SOC_SEC_OUT（默认 build/soc_sec）/{build_sec.log, run_sec.log, elab_bypass.log, obj_sec}
# 退出码：0 = 仿真 PASS 且 elaboration 干净；1 = 仿真判据失败；2 = 用法；3 = 构建/elaboration 失败。
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
OUT=${SOC_SEC_OUT:-$ROOT/build/soc_sec}
JOBS=${JOBS:-8}
REBUILD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --rebuild) REBUILD=1; shift ;;
    -h|--help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: $0 [--rebuild]" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUT"

PKGS=$(find "$ROOT/rtl" -name '*_pkg.sv' | sort)
SRCS=$(find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort)
TB_SRCS="$HERE/tb_soc_sec.sv $ROOT/verification/tb/integration/cluster/cluster_axi_ram.sv"
BASE_FP=$( { for f in $PKGS $SRCS $TB_SRCS; do stat -c '%n %s' "$f"; done; } | md5sum | cut -d' ' -f1 )

build_run() { # <tag> <extra verilator args...>
  local tag=$1; shift
  local obj="$OUT/obj_$tag"
  local fpfile="$OUT/.src_fp_$tag"
  local flags="$*"
  local fp
  fp=$(printf '%s %s\n' "$BASE_FP" "$flags" | md5sum | cut -d' ' -f1)

  if [ "$REBUILD" -eq 1 ] && [ -d "$obj" ]; then
    mv "$obj" "$obj.bak.$(date +%s)"
  fi
  if [ "$REBUILD" -eq 1 ] || [ ! -x "$obj/tb_soc_sec" ] || \
     [ ! -f "$fpfile" ] || [ "$(< "$fpfile")" != "$fp" ]; then
    echo "[soc_sec:$tag] verilator build (fp=$fp flags=[$flags]) ..."
    # shellcheck disable=SC2086
    verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD \
        -Wno-DECLFILENAME -I"$ROOT" --top-module tb_soc_sec -j "$JOBS" \
        $flags -Mdir "$obj" -o tb_soc_sec \
        $TB_SRCS $PKGS $SRCS > "$OUT/build_$tag.log" 2>&1 || {
      echo "[soc_sec:$tag] BUILD FAIL（见 $OUT/build_$tag.log）" >&2
      tail -40 "$OUT/build_$tag.log" >&2
      return 3; }
    printf '%s\n' "$fp" > "$fpfile"
  else
    echo "[soc_sec:$tag] reuse build (fp=$fp)"
  fi
  ( cd "$OUT" && "$obj/tb_soc_sec" ) 2>&1 | tee "$OUT/run_$tag.log"
  if grep -q "RESULT tb_soc_sec PASS" "$OUT/run_$tag.log"; then
    echo "[soc_sec:$tag] PASS（log: $OUT/run_$tag.log）"
    return 0
  fi
  echo "[soc_sec:$tag] FAIL（log: $OUT/run_$tag.log）" >&2
  return 1
}

rc=0
build_run sec || rc=$?
[ "$rc" -ne 0 ] && exit "$rc"

# ---------------------------------------------------------------------------
# 默认参数（IOPMP_EN=ZONE_EN=TEE_EXT=0）档：只做 elaboration（--lint-only）。
#   理由：本树上「默认参数 + verification/tb/integration/soc/*」的 --binary 构建在 Verilator
#   5.054 会触发 V3 病态（verification/tb/integration/soc/run.sh 与 run_debug.sh 在 pristine
#   main 同样复现，见 run_debug.sh 头注释），与本改动无关；elaboration 已能覆盖
#   「三级不例化、逐位直连」的接线错误（多驱动/未解析引用/宽度），功能自检
#   （B 组 check）留在 TB 内，需要时用 -G 覆盖并独立构建。
# ---------------------------------------------------------------------------
echo "[soc_sec:bypass] elaboration (--lint-only, 默认参数) ..."
# shellcheck disable=SC2086
verilator --lint-only -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
    -I"$ROOT" --top-module tb_soc_sec \
    -GIOPMP_EN=0 -GZONE_EN=0 -GTEE_EXT=0 \
    $TB_SRCS $PKGS $SRCS > "$OUT/elab_bypass.log" 2>&1
elab_rc=$?
elab_err=$(rg -N '^%Error' "$OUT/elab_bypass.log" 2>/dev/null | wc -l)
if [ "$elab_rc" -ne 0 ] || [ "${elab_err:-1}" -ne 0 ]; then
  echo "[soc_sec:bypass] ELABORATION FAIL（见 $OUT/elab_bypass.log）" >&2
  tail -20 "$OUT/elab_bypass.log" >&2
  exit 3
fi
echo "[soc_sec:bypass] elaboration OK（log: $OUT/elab_bypass.log）"
exit 0
