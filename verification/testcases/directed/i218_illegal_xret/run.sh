#!/usr/bin/env bash
# run.sh — I-218 回归：非法 sret/mret/wfi 是否真的跳 mtvec（不做 RTL 修改）。
# 构建 6 个变体跑真核（Verilator），按 i218_illegal_xret.S 头注释的判据核对 tohost。
#
# 变体与期望（判据详见 .S 头注释）：
#   VAR=0  M 态 sret（恒非法）        期望 0x102   <- I-218 靶点（修复前是 0x3）
#   VAR=1  S 态 TSR=1 的 sret         期望 0x102
#   VAR=2  对照：M 态 ecall           期望 0x10B
#   VAR=3  S 态 TW=1 的 wfi           期望 0x102
#   VAR=4  U 态 wfi（TW=0）           期望 0x102  <- I-224：U 态 wfi 恒非法（修前是 0x4）
#   VAR=5  S 态 mret                  期望 0x102
#
# 前提（2026-12-07）：.S 的 setup 必须给 S/U 一条 PMP allow 项（TOR RWX）。PMP 无项命中时
#   S/U 取指直接 access fault（cause 1 ⇒ tohost 0x101），非 M 态变体全部假红。
#
# 用法：bash verification/testcases/directed/i218_illegal_xret/run.sh [OUT_DIR]
# 退出码：0 = 除已知缺口外全部符合期望；1 = 有变体不符（含 I-218 未修时的 VAR=0）
set -u
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh"
cd "$root" || exit 2

TC=${QY_TOOLCHAIN}/bin/riscv64-unknown-elf-gcc
OUT=${1:-${OUT_DIR:-/tmp/i218}}
mkdir -p "$OUT"

# RTL 文件表与 run_rtl.sh 同源（DC 黑盒桩换成行为模型）
FL="$OUT/filelist.raw.f"
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop --out "$FL" >/dev/null 2>&1 \
  || { echo "RTL filelist 生成失败" >&2; exit 2; }
RL=$(sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' "$FL" \
     | grep '^rtl/' | tr '\n' ' ')
[ -n "$RL" ] || { echo "RTL filelist 为空" >&2; exit 2; }

rc=0
for v in 0 1 2 3 4 5; do
    elf="$OUT/v$v.elf"
    "$TC" -march=rv64imac_zicsr -mabi=lp64 -nostdlib -nostartfiles -DVAR=$v \
        -T "$here/link.ld" -o "$elf" "$here/i218_illegal_xret.S" \
        || { echo "BUILD FAIL v$v" >&2; exit 2; }
    bash utils/run_core_rtl.sh --elf "$elf" --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
        --rtl-extra "$RL" --max-cycles 20000 --plusarg +tohost=0x80001000 --no-trace \
        --log-dir "$OUT/log-v$v" > "$OUT/run-v$v.log" 2>&1
    th=$(jq -r '.tohost // "none"' "$OUT/log-v$v/result.json" 2>/dev/null)
    case "$v:$th" in
        0:258|1:258|3:258|4:258|5:258) echo "VAR=$v tohost=$th  PASS（进 mtvec，mcause=2）" ;;
        2:267)                   echo "VAR=$v tohost=$th  PASS（对照组：ecall 进 handler，mcause=11）" ;;
        4:4)                     echo "VAR=$v tohost=$th  FAIL（U 态 wfi 未 trap ⇒ I-224 回归）"; rc=1 ;;
        0:3|1:3|3:3|5:3)         echo "VAR=$v tohost=$th  FAIL（没进 handler，被重定向到 sepc ⇒ I-218 未修）"; rc=1 ;;
        *)                       echo "VAR=$v tohost=$th  FAIL（与期望不符）"; rc=1 ;;
    esac
done
exit $rc
