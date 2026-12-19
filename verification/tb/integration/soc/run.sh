#!/usr/bin/env bash
# run.sh — SoC 顶层三场景（hello boot / PLIC 唤醒 / 双核 rvba）
#
# 用法:
#   bash verification/tb/integration/soc/run.sh                 # 增量构建 + 跑三场景
#   bash verification/tb/integration/soc/run.sh --rebuild       # 丢掉两个 obj 重编
#   bash verification/tb/integration/soc/run.sh --max-cycles N  # 周期上限（默认 400000）
#
# 构建三档（同一 TB，Verilator -GN_CORES / -D 覆盖顶层参数）：
#   obj_n1：N_CORES=1 → 场景 0 hello / 场景 1 plic
#   obj_n2：N_CORES=2 → 场景 2 dual
#   obj_n1_obs0：-DQY_OBS_TRACE_OFF -DQY_BOOT_PC_4K → hello 的 IP 参数档
#                （retire trace 恒 0 + boot_pc 4 KiB 对齐断言）
#   obj_n1_lpm ：仅 QY_LPM_TEE=1 时构建：-DQY_CORE_PWR_TEE -GLPM_EN=1 -GTEE_EN=1
#                → 场景 3（WFI/lpmd、中断唤醒、L2 flush 握手、TEE zoneid）
#
# 调试子系统另有专用用例（不依赖工具链）：`bash verification/tb/integration/soc/run_debug.sh`
#   —— tb_soc_debug：JTAG 经 SoC pad → DTM → DMI → DM → hart0 hook，抽象读 dcsr/dpc、
#     抽象命令 + PB 访存落 RAM、ndmreset/hartreset pad 语义、resume。
#
# 产物（默认 /tmp/soc/soc_intg，可用 SOC_OUT 覆盖）: {hello,plic,dual,lpm_tee}.{elf,hex} 与 *.log
# 判据: 场景日志均含 `RESULT tb_soc PASS`（默认四个；QY_LPM_TEE=1 加 lpm_tee）。
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../../" && pwd)
. "$ROOT/utils/paths.sh" 2>/dev/null || true
OUT=${SOC_OUT:-/tmp/soc/soc_intg}
JOBS=${JOBS:-8}
MAX_CYCLES=400000
REBUILD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --rebuild)    REBUILD=1; shift ;;
    --max-cycles) MAX_CYCLES=$2; shift 2 ;;
    -h|--help)    sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUT"

TC=${QY_TOOLCHAIN:-}
[ -x "$TC/bin/riscv64-unknown-elf-gcc" ] || {
  echo "toolchain not found: $TC" >&2; exit 3; }

MARCH="-march=rv64imafdc_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64d -mcmodel=medany"
BASE_FLAGS="$MARCH -O2 -nostdlib -nostartfiles"

SMOKE="$ROOT/verification/tb/integration/soc_smoke"

# ---- 1) 三个程序：汇编 + 链接 + hex --------------------------------------
build_case() {
  local name=$1 src=$2 ld=$3
  "$TC/bin/riscv64-unknown-elf-gcc" $BASE_FLAGS -T"$ld" -o "$OUT/$name.elf" "$src" \
      > "$OUT/${name}_asm.log" 2>&1 || {
    echo "ASM FAIL $name（见 $OUT/${name}_asm.log）" >&2; tail -20 "$OUT/${name}_asm.log" >&2; return 1; }
  "$TC/bin/riscv64-unknown-elf-objdump" -d "$OUT/$name.elf" > "$OUT/$name.dis" 2>/dev/null
  python3 "$ROOT/verification/tb/vendor/elf2hex.py" "$OUT/$name.elf" "$OUT/$name.hex" \
      --base 0x80000000 --json "$OUT/$name.json" >> "$OUT/${name}_asm.log" 2>&1 || {
    echo "ELF2HEX FAIL $name（见 $OUT/${name}_asm.log）" >&2; return 1; }
  return 0
}

build_case hello "$HERE/hello.S"        "$SMOKE/link.ld"    || exit 1
build_case plic  "$SMOKE/pic_smoke.S"   "$SMOKE/link.ld"    || exit 1
build_case dual  "$HERE/dual.S"         "$HERE/link_dual.ld" || exit 1
LPM_TEE=${QY_LPM_TEE:-0}
if [ "$LPM_TEE" = 1 ]; then
  build_case lpm_tee "$HERE/lpm_tee.S"  "$SMOKE/link.ld"    || exit 1
fi

# ---- 2) Verilator 两档构建 ------------------------------------------------
PKGS=$(find "$ROOT/rtl" -name '*_pkg.sv' | sort)
SRCS=$(find "$ROOT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort)
TB_SRCS="$HERE/tb_soc.sv $ROOT/verification/tb/integration/cluster/cluster_axi_ram.sv"

build_sim() {
  local n=$1
  local tag=${2:-n$1}
  local defs=${3:-}
  local obj="$OUT/obj_$tag"
  local fp fpfile="$OUT/.src_fp_$tag"
  fp=$( { for f in $PKGS $SRCS $TB_SRCS; do stat -c '%n %s' "$f"; done; echo "$defs"; } | md5sum | cut -d' ' -f1 )
  if [ "$REBUILD" -eq 1 ] && [ -d "$obj" ]; then mv "$obj" "$obj.bak.$(date +%s)"; fi
  if [ "$REBUILD" -eq 1 ] || [ ! -x "$obj/tb_soc" ] || [ ! -f "$fpfile" ] || [ "$(< "$fpfile")" != "$fp" ]; then
    echo "[soc_intg] verilator build N_CORES=$n tag=$tag defs='$defs' (fp=$fp) ..."
    # shellcheck disable=SC2086
    verilator --binary --timing --assert -fno-dfg -Wno-fatal -Wno-TIMESCALEMOD -Wno-DECLFILENAME \
        -I"$ROOT" -GN_CORES=$n $defs --top-module tb_soc -j "$JOBS" \
        -Mdir "$obj" -o tb_soc \
        $TB_SRCS $PKGS $SRCS > "$OUT/build_$tag.log" 2>&1 || {
      echo "BUILD FAIL tag=$tag（见 $OUT/build_$tag.log）" >&2; tail -40 "$OUT/build_$tag.log" >&2; return 1; }
    printf '%s\n' "$fp" > "$fpfile"
  else
    echo "[soc_intg] reuse build tag=$tag (fp=$fp)"
  fi
  return 0
}

build_sim 1 || exit 1
build_sim 2 || exit 1
# IP 参数档：retire trace 关闭 + boot_pc 4 KiB 对齐断言（REQ-OBS-01 / REQ-BOOT-01）
build_sim 1 n1_obs0 "-DQY_OBS_TRACE_OFF -DQY_BOOT_PC_4K" || exit 1
if [ "$LPM_TEE" = 1 ]; then
  build_sim 1 n1_lpm "-DQY_CORE_PWR_TEE -GLPM_EN=1 -GTEE_EN=1" || exit 1
fi

# ---- 3) 跑场景 ------------------------------------------------------------
run_case() {
  local name=$1 tag=$2 mode=$3 hex=${4:-$1}
  ( builtin cd "$OUT" && "$OUT/obj_$tag/tb_soc" +hex="$OUT/$hex.hex" \
      +mode="$mode" +max_cycles="$MAX_CYCLES" ) 2>&1 | tee "$OUT/$name.log"
  if grep -q "RESULT tb_soc PASS" "$OUT/$name.log"; then
    echo "[soc_intg] $name PASS"
    return 0
  fi
  echo "[soc_intg] $name FAIL" >&2
  return 1
}

rc=0
run_case hello n1 0 || rc=1
run_case plic  n1 1 || rc=1
run_case dual  n2 2 || rc=1
run_case hello_obs0 n1_obs0 0 hello || rc=1
if [ "$LPM_TEE" = 1 ]; then
  run_case lpm_tee n1_lpm 3 lpm_tee || rc=1
fi

exit $rc
