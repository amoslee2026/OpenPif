#!/usr/bin/env bash
# run_debug.sh (cluster) — JTAG → DTM → DMI → DM → 每核 hook 的 cluster 级端到端用例
#
# 为什么有 cluster 级版本
#   调试子系统（`openpif_dbg_top`）的例化点就在 `openpif_cluster` 里；SoC 顶层只做
#   JTAG pad 透传 + 复位分发。本用例在同一份接线（cluster 端口 ↔ dbg_top ↔ core hook）
#   上跑完整判据，规模比 `verification/tb/integration/soc/run_debug.sh`（SoC 顶层）小一个量级，
#   因此在 SoC 顶层构建被 Verilator 撑爆时仍可作日常回归。
#
# 用例（tb_cluster_debug.sv，逐条 ok/FAIL，末行 `RESULT tb_cluster_debug PASS`）
#   T0 ndmreset/hartreset pad 复位值
#   T1 DTMCS / IDCODE（TAP → DTM）
#   T2 dmactive / dmstatus.version
#   T3 haltreq → allhalted / haltsum0 / haltreq 自清
#   T4 抽象读 dcsr（xdebugver=4、cause=3）与 dpc（= 复位向量自环 PC）
#   T5 抽象写 GPR + PB `sw` 落 RAM（cmderr=0 且 RAM 回读一致）
#   T6 dmcontrol.hartreset → hartreset_n / 核复位
#   T7 dmcontrol.ndmreset → ndmreset_n / 核复位；DM 自身不被复位
#   T8 resume → anyresumeack、anyhalted=0、instret 继续增长
#   T9 dmactive=0 → haltsum0=0
#
# 注意：**不加 `--assert`**（Verilator 5.054 在本树开 --assert 会在 V3 阶段爆内存并
#   SIGSEGV；pristine 树同样复现）。判据全在 TB 侧 check()，RTL SVA 由 lint/VCS 覆盖。
#
# 用法: bash verification/tb/integration/cluster/run_debug.sh [--rebuild]
# 产物: $CLU_DBG_OUT（默认 build/cluster_debug）/{loop.hex,build.log,run.log,obj/}
# 退出码: 0 = PASS；1 = 判据失败；2 = 用法；3 = 构建失败。
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
OUT=${CLU_DBG_OUT:-$ROOT/build/cluster_debug}
JOBS=${JOBS:-16}
REBUILD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --rebuild) REBUILD=1; shift ;;
    -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: $0 [--rebuild]" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUT"

# 最小程序：0x8000_0000 = `jal x0, 0`（自环） = 0x0000006F，逐字节一行（$readmemh）
printf '6f\n00\n00\n00\n' > "$OUT/loop.hex"

PKGS=$(find "$ROOT/rtl" -name '*_pkg.sv' | sort)
SRCS=$(find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort)
TB_SRCS="$HERE/tb_cluster_debug.sv $HERE/cluster_axi_ram.sv"
OBJ="$OUT/obj"
FPFILE="$OUT/.src_fp"
FP=$( { for f in $PKGS $SRCS $TB_SRCS; do stat -c '%n %s' "$f"; done; } | md5sum | cut -d' ' -f1 )

if [ "$REBUILD" -eq 1 ] && [ -d "$OBJ" ]; then
  mv "$OBJ" "$OBJ.bak.$(date +%s)"
fi
if [ "$REBUILD" -eq 1 ] || [ ! -x "$OBJ/tb_cluster_debug" ] || \
   [ ! -f "$FPFILE" ] || [ "$(< "$FPFILE")" != "$FP" ]; then
  echo "[cluster_debug] verilator build (fp=$FP) ..."
  # shellcheck disable=SC2086
  verilator --binary --timing -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
      -I"$ROOT" --top-module tb_cluster_debug -j "$JOBS" \
      -Mdir "$OBJ" -o tb_cluster_debug \
      $TB_SRCS $PKGS $SRCS > "$OUT/build.log" 2>&1 || {
    echo "[cluster_debug] BUILD FAIL（见 $OUT/build.log）" >&2
    tail -40 "$OUT/build.log" >&2
    exit 3; }
  printf '%s\n' "$FP" > "$FPFILE"
else
  echo "[cluster_debug] reuse build (fp=$FP)"
fi

( cd "$OUT" && "$OBJ/tb_cluster_debug" +hex="$OUT/loop.hex" ) 2>&1 | tee "$OUT/run.log"
if grep -q "RESULT tb_cluster_debug PASS" "$OUT/run.log"; then
  echo "[cluster_debug] PASS（log: $OUT/run.log）"
  exit 0
fi
echo "[cluster_debug] FAIL（log: $OUT/run.log）" >&2
exit 1
