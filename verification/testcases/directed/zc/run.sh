#!/usr/bin/env bash
# run.sh — Zc*（Zcb 全条 + Zcd C.FLD/C.FSD）定向回归：构建 ELF → 跑真核（Verilator）
#
# 判据（见 zc.S 头注释）：全部检查通过时 tohost = 1；失败时 tohost = 100+n。
# 本用例要求 `ENABLE_ZC=1`（默认档）；ENABLE_ZC=0 时 c.lbu 等应触发 cause 2，
# 与本用例的期望相反 —— 那是另一条（保留编码）契约，不在本脚本覆盖范围。
#
# 用法：bash verification/testcases/directed/zc/run.sh [OUT_DIR]
# 退出码：0 = tohost=1；1 = 有检查失败（打印 tohost 对应的指令序号）
set -u
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh"
cd "$root" || exit 2

TC=${QY_TOOLCHAIN}/bin/riscv64-unknown-elf-gcc
OUT=${1:-${OUT_DIR:-/tmp/zc}}
mkdir -p "$OUT"

# RTL 文件表与 run_core_rtl.sh 同源（DC 黑盒桩换成行为模型）
FL="$OUT/filelist.raw.f"
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop --out "$FL" >/dev/null 2>&1 \
  || { echo "RTL filelist 生成失败" >&2; exit 2; }
RL=$(sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' "$FL" \
     | grep '^rtl/' | tr '\n' ' ')
[ -n "$RL" ] || { echo "RTL filelist 为空" >&2; exit 2; }

elf="$OUT/zc.elf"
"$TC" -march=rv64gc_zicsr_zifencei -mabi=lp64d -nostdlib -nostartfiles \
    -mno-relax -Wl,--no-relax -T "$here/link.ld" -o "$elf" "$here/zc.S" \
    || { echo "BUILD FAIL" >&2; exit 2; }

bash utils/run_core_rtl.sh --elf "$elf" --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
    --rtl-extra "$RL" --max-cycles 20000 --plusarg +tohost=0x80001000 --no-trace \
    --tohost-expect 1 --log-dir "$OUT/log" > "$OUT/run.log" 2>&1
rc=$?

th=$(jq -r '.tohost // "none"' "$OUT/log/result.json" 2>/dev/null)
case "$th" in
    1)    echo "PASS: tohost=1（Zcb 全条 + Zcd 检查全通过）"; exit 0 ;;
    none|"") echo "FAIL: 未观察到 tohost（rc=$rc，见 $OUT/log/sim.log）" >&2; exit 1 ;;
    *)    echo "FAIL: tohost=$th ⇒ 第 $((th - 100)) 项检查失败（详见 zc.S 的 code 注释 / $OUT/log/trace.log）" >&2; exit 1 ;;
esac
