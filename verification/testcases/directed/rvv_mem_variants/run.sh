#!/usr/bin/env bash
# run.sh — RVV 访存变体定向回归（strided / indexed / segment / FFO）
#
# 用法:
#   bash verification/testcases/directed/rvv_mem_variants/run.sh              # 全部 4 例
#   bash verification/testcases/directed/rvv_mem_variants/run.sh rvv_strided  # 只跑一例
#   OUT_DIR=/tmp/rvvmem bash .../run.sh
#
# 判据：每个 ELF 跑真核 RTL，tohost 必须为 1（用例自检通过）；
#       失败时用例自己写 0xDEAD_nnnn（nnnn = 失败码），本脚本原样报出。
# 退出码：0 = 全绿；1 = 有用例失败/构建失败；2 = 环境错误。
#
# 依赖：riscv64-unknown-elf-gcc（$QY_TOOLCHAIN）、verilator、utils/run_core_rtl.sh。
# 备注：这 4 例在「译码/接线尚未打开对应形式」的构建上会以 cause 2 落在
#       fail_unexp（tohost = 0xDEAD00EE）——那是预期的「未实现」指纹，不是脚本错误。
set -u
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh"
cd "$root" || exit 2

TC=${QY_TOOLCHAIN}/bin/riscv64-unknown-elf-gcc
OUT=${OUT_DIR:-/tmp/rvv_mem_variants}
mkdir -p "$OUT"

CASES=("$@")
if [ ${#CASES[@]} -eq 0 ]; then
    CASES=(rvv_strided rvv_indexed rvv_segment rvv_ffo)
fi

# RTL 文件表与 tohost_first/run.sh 同源（DC 黑盒桩换成行为模型）
FL="$OUT/filelist.raw.f"
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop --out "$FL" >/dev/null 2>&1 \
    || { echo "RTL filelist 生成失败" >&2; exit 2; }
RL=$(sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' "$FL" \
     | rg '^rtl/' | tr '\n' ' ')
[ -n "$RL" ] || { echo "RTL filelist 为空" >&2; exit 2; }

pass=0; fail=0
for c in "${CASES[@]}"; do
    src="$here/$c.S"
    elf="$OUT/$c.elf"
    if [ ! -f "$src" ]; then
        echo "MISSING $c"; fail=$((fail + 1)); continue
    fi
    if ! "$TC" -march=rv64gcv_zicsr -mabi=lp64d -nostdlib -nostartfiles \
            -T "$here/link.ld" -o "$elf" "$src" > "$OUT/$c.build.log" 2>&1; then
        echo "BUILD-FAIL $c (see $OUT/$c.build.log)"; fail=$((fail + 1)); continue
    fi
    bash utils/run_core_rtl.sh --elf "$elf" --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
        --rtl-extra "$RL" --max-cycles 200000 --plusarg +tohost=0x80001000 \
        --no-trace --tohost-expect 1 --log-dir "$OUT/$c" > "$OUT/$c.run.log" 2>&1
    rc=$?
    th=$(jq -r '.tohost // "none"' "$OUT/$c/result.json" 2>/dev/null)
    if [ "$th" = "1" ] && [ "$rc" -eq 0 ]; then
        echo "PASS $c (tohost=1)"
        pass=$((pass + 1))
    else
        printf 'FAIL %s (tohost=%s rc=%s)\n' "$c" "$th" "$rc"
        rg -a -N 'FAIL reason|mcause|ILLEGAL|illegal' "$OUT/$c/sim.log" 2>/dev/null \
            | head -4 | sed 's/^/    /'
        fail=$((fail + 1))
    fi
done

echo "rvv mem variants: pass=$pass fail=$fail"
[ "$fail" -eq 0 ] || exit 1
