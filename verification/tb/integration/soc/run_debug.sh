#!/usr/bin/env bash
# run_debug.sh — SoC 顶层调试子系统用例（tb_soc_debug）的一键构建 + 运行
#
# 做什么
#   1) 生成最小程序：0x8000_0000 处 `jal x0, 0`（自环），hex 是逐字节一行
#      （cluster_axi_ram 用 $readmemh 填 8 bit 数组）。**不需要 RISC-V 工具链**。
#   2) Verilator --binary 构建 tb_soc_debug（DUT = openpif_soc，N_CORES=1，
#      DEBUG_EN=1，DBG_HARTS=1）。
#   3) 跑一次并检查 `RESULT tb_soc_debug PASS`。
#
# 用法:
# 注意：**不加 `--assert`**。Verilator 5.054 在本树上开 --assert 会让 V3 阶段把内存
#   吃到 TB 级并 SIGSEGV（rc=139，`%Error: Verilator internal fault`）；同一份 RTL 用
#   现成 `verification/tb/integration/soc/run.sh`（带 --assert）在本机同样复现（2026-12-05 实测，
#   pristine main 与本次分支一致）。本用例的判据全在 TB 侧 check()，不依赖 RTL SVA；
#   RTL SVA 由 `utils/rtl_lint.sh`（误码门）与 VCS 编译覆盖。
#
#   bash verification/tb/integration/soc/run_debug.sh            # 增量构建（源码指纹不变则复用）
#   bash verification/tb/integration/soc/run_debug.sh --rebuild  # 强制重编
#
# 产物：$SOC_DBG_OUT（默认 build/soc_debug）/ {loop.hex, build.log, run.log, obj_*/tb_soc_debug}
# 退出码：0 = PASS；1 = 仿真判据失败；2 = 用法；3 = 构建失败。
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
OUT=${SOC_DBG_OUT:-$ROOT/build/soc_debug}
JOBS=${JOBS:-8}
REBUILD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --rebuild) REBUILD=1; shift ;;
    -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: $0 [--rebuild]" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUT"

# ---- 1) 最小程序：0x8000_0000 = jal x0, 0 = 0x0000006F（小端字节序）---------
printf '6f\n00\n00\n00\n' > "$OUT/loop.hex"

# ---- 2) Verilator 构建 ------------------------------------------------------
PKGS=$(find "$ROOT/rtl" -name '*_pkg.sv' | sort)
SRCS=$(find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort)
TB_SRCS="$HERE/tb_soc_debug.sv $ROOT/verification/tb/integration/cluster/cluster_axi_ram.sv"
OBJ="$OUT/obj"
FPFILE="$OUT/.src_fp"
FP=$( { for f in $PKGS $SRCS $TB_SRCS; do stat -c '%n %s' "$f"; done; } | md5sum | cut -d' ' -f1 )

if [ "$REBUILD" -eq 1 ] && [ -d "$OBJ" ]; then
  mv "$OBJ" "$OBJ.bak.$(date +%s)"
fi
if [ "$REBUILD" -eq 1 ] || [ ! -x "$OBJ/tb_soc_debug" ] || \
   [ ! -f "$FPFILE" ] || [ "$(< "$FPFILE")" != "$FP" ]; then
  echo "[soc_debug] verilator build (fp=$FP) ..."
  # shellcheck disable=SC2086
  verilator --binary --timing -fno-dfg -Wno-fatal -Wno-TIMESCALEMOD \
      -Wno-DECLFILENAME -I"$ROOT" --top-module tb_soc_debug -j "$JOBS" \
      -Mdir "$OBJ" -o tb_soc_debug \
      $TB_SRCS $PKGS $SRCS > "$OUT/build.log" 2>&1 || {
    echo "[soc_debug] BUILD FAIL（见 $OUT/build.log）" >&2
    tail -40 "$OUT/build.log" >&2
    exit 3; }
  printf '%s\n' "$FP" > "$FPFILE"
else
  echo "[soc_debug] reuse build (fp=$FP)"
fi

# ---- 3) 运行 ---------------------------------------------------------------
( cd "$OUT" && "$OBJ/tb_soc_debug" +hex="$OUT/loop.hex" ) 2>&1 | tee "$OUT/run.log"
if grep -q "RESULT tb_soc_debug PASS" "$OUT/run.log"; then
  echo "[soc_debug] PASS（log: $OUT/run.log）"
  exit 0
fi
echo "[soc_debug] FAIL（log: $OUT/run.log）" >&2
exit 1
