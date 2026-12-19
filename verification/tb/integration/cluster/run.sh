#!/usr/bin/env bash
# run.sh — 多 hart（I-168）可行性验证：汇编微基准 → Verilator 构建 → 跑 2 核 TB
#
# 用法:
#   bash verification/tb/integration/cluster/run.sh                 # 增量构建 + 跑
#   bash verification/tb/integration/cluster/run.sh --rebuild       # 丢掉旧 obj 重编
#   bash verification/tb/integration/cluster/run.sh --max-cycles 2000000
#   bash verification/tb/integration/cluster/run.sh --no-trace      # 不写每核退休 trace
#
# 产物（不入库）: logs/cluster_2hart/{dual_core.elf,dual_core.hex,build.log,sim.log,
#                                  cluster_hart0.trace,cluster_hart1.trace}
#
# 说明：本机没有 VCS（VCS 在 远端节点 上跑），可行性验证用 Verilator 5.x 的 --binary --timing；
# 与 `utils/run_vendor_tb.sh` 的 Verilator 分支同一套开关，判据/观测口径完全一致。
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../" && pwd) || exit 2
HERE="$ROOT/verification/tb/integration/cluster"
OUT="${CLUSTER_OUT:-$ROOT/logs/cluster_2hart}"
OBJ="$OUT/obj"
JOBS=${JOBS:-8}
MAX_CYCLES=${MAX_CYCLES:-600000}
# 可选额外 Verilator 开关（例：VFLAGS_EXTRA="-CFLAGS -O0" 加快大型 TB 的 C++ 编译）
VFLAGS_EXTRA=${VFLAGS_EXTRA:-}
REBUILD=0
TRACE=1
WAVE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --rebuild)    REBUILD=1; shift ;;
    --max-cycles) MAX_CYCLES=$2; shift 2 ;;
    --no-trace)   TRACE=0; shift ;;
    --wave)       WAVE=1; shift ;;
    -h|--help)    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$OUT"

# ---- 工具链（唯一路径来源 utils/paths.sh）----------------------------------
. "$ROOT/utils/paths.sh" 2>/dev/null || true
TC=${QY_TOOLCHAIN:-}
[ -x "$TC/bin/riscv64-unknown-elf-gcc" ] || {
  echo "toolchain not found: $TC (source utils/paths.sh / set QY_TOOLCHAIN)" >&2; exit 3; }

MARCH="-march=rv64imafdc_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64d -mcmodel=medany"
CFLAGS="$MARCH -O2 -nostdlib -nostartfiles -T$HERE/link.ld"

# ---- 1) 汇编 + 链接 --------------------------------------------------------
"$TC/bin/riscv64-unknown-elf-gcc" $CFLAGS -o "$OUT/dual_core.elf" "$HERE/dual_core.S" \
    > "$OUT/build_asm.log" 2>&1 || { echo "ASM FAIL（见 $OUT/build_asm.log）" >&2;
                                     tail -20 "$OUT/build_asm.log" >&2; exit 1; }

"$TC/bin/riscv64-unknown-elf-objdump" -d "$OUT/dual_core.elf" > "$OUT/dual_core.dis" 2>/dev/null
python3 "$ROOT/verification/tb/vendor/elf2hex.py" "$OUT/dual_core.elf" "$OUT/dual_core.hex" \
    --base 0x80000000 --json "$OUT/dual_core.json" >> "$OUT/build_asm.log" 2>&1 || {
  echo "ELF2HEX FAIL（见 $OUT/build_asm.log）" >&2; exit 1; }

# ---- 2) Verilator 构建 ----------------------------------------------------
PKGS=$(find "$ROOT/rtl" -name '*_pkg.sv' | sort)
SRCS=$(find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort)
TB_SRCS="$HERE/tb_cluster_2hart.sv $HERE/cluster_axi_ram.sv"
FP=$( { for f in $PKGS $SRCS $TB_SRCS; do stat -c '%n %s' "$f"; done; } | md5sum | cut -d' ' -f1 )
FPF="$OUT/.src_fp$([ "$WAVE" -eq 1 ] && echo _wave)"

if [ "$REBUILD" -eq 1 ] && [ -d "$OBJ" ]; then mv "$OBJ" "$OBJ.bak.$(date +%s)"; fi
[ "$WAVE" -eq 1 ] && OBJ="$OUT/obj_wave"
if [ "$REBUILD" -eq 1 ] || [ ! -x "$OBJ/cluster_sim" ] || [ ! -f "$FPF" ] || [ "$(< "$FPF")" != "$FP" ]; then
  echo "[cluster] verilator build (fp=$FP) ..."
  verilator --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
      -I"$ROOT" \
      --top-module tb_cluster_2hart -j "$JOBS" $VFLAGS_EXTRA \
      $([ "$WAVE" -eq 1 ] && echo "--trace --trace-structs") \
      -Mdir "$OBJ" -o cluster_sim \
      $TB_SRCS $PKGS $SRCS > "$OUT/build.log" 2>&1 || {
    echo "BUILD FAIL（见 $OUT/build.log）" >&2; tail -40 "$OUT/build.log" >&2; exit 1; }
  printf '%s\n' "$FP" > "$FPF"
else
  echo "[cluster] reuse build (fp=$FP)"
fi

# ---- 3) 跑 ---------------------------------------------------------------
ARGS=("+hex=$OUT/dual_core.hex" "+max_cycles=$MAX_CYCLES")
[ -n "${QY_CLUSTER_ARGS:-}" ] && ARGS+=($QY_CLUSTER_ARGS)
[ "$TRACE" -eq 1 ] && ARGS+=("+trace=1")
[ "$WAVE" -eq 1 ] && ARGS+=("+wave=1")
( builtin cd "$OUT" && "$OBJ/cluster_sim" "${ARGS[@]}" ) 2>&1 | tee "$OUT/sim.log"
rc=${PIPESTATUS[0]}

if rg -q "RESULT cluster_2hart PASS" "$OUT/sim.log"; then exit 0; fi
exit 1
