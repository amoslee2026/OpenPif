#!/usr/bin/env bash
# run.sh — XTheadVdot（G2：14 条 `th.vmaqa*`）核级定向回归
#
# 用法:
#   bash verification/testcases/directed/vdot/run.sh
#   OUT_DIR=/tmp/vdot bash verification/testcases/directed/vdot/run.sh
#
# 判据：ELF 在真核 RTL 上跑完，tohost 必须为 1；失败写 0xDEAD0000+检查号。
# 退出码：0 = 全绿；1 = 失败/构建失败；2 = 环境错误。
#
# 依赖：riscv64-unknown-elf-gcc（$QY_TOOLCHAIN）、verilator、utils/run_core_rtl.sh。
# 备注：vdot 需要 `misa.V=1`（默认构建）。`-DOPENPIF_RVV_DIS` 构建上本用例
#       会以 cause 2 落到 trap_handler（tohost=0xDEAD00EE），属预期门控行为。
set -u
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh"
cd "$root" || exit 2

TC=${QY_TOOLCHAIN}/bin/riscv64-unknown-elf-gcc
OUT=${OUT_DIR:-/tmp/vdot}
mkdir -p "$OUT"

case=vdot
src="$here/$case.S"
elf="$OUT/$case.elf"

# RTL filelist 与 rvv_mem_variants/run.sh 同源（DC 黑盒桩换行为模型）
FL="$OUT/filelist.raw.f"
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop --out "$FL" >/dev/null 2>&1 \
    || { echo "RTL filelist 生成失败" >&2; exit 2; }
RL=$(sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' "$FL" \
     | rg '^rtl/' | tr '\n' ' ')
[ -n "$RL" ] || { echo "RTL filelist 为空" >&2; exit 2; }

if ! "$TC" -march=rv64gcv_zicsr -mabi=lp64d -nostdlib -nostartfiles \
        -T "$here/link.ld" -o "$elf" "$src" > "$OUT/$case.build.log" 2>&1; then
    echo "BUILD-FAIL $case (see $OUT/$case.build.log)"; exit 1
fi

bash utils/run_core_rtl.sh --elf "$elf" --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
    --rtl-extra "$RL" --max-cycles 200000 --plusarg +tohost=0x80001000 \
    --no-trace --tohost-expect 1 --log-dir "$OUT/$case" > "$OUT/$case.run.log" 2>&1
rc=$?
th=$(jq -r '.tohost // "none"' "$OUT/$case/result.json" 2>/dev/null)
if [ "$th" = "1" ] && [ "$rc" -eq 0 ]; then
    echo "PASS $case (tohost=1)"
    exit 0
fi
printf 'FAIL %s (tohost=%s rc=%s)\n' "$case" "$th" "$rc"
rg -a -N 'FAIL reason|mcause|ILLEGAL|illegal' "$OUT/$case/sim.log" 2>/dev/null \
    | head -4 | sed 's/^/    /'
exit 1
