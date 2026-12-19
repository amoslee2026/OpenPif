#!/usr/bin/env bash
# run.sh — 定向回归：tohost "首次写获胜"（asm10/h16 store-dropped 假 FAIL 的根因）
#
# 判据（见 tohost_first.S 头注释）：三次背靠背的 tohost 写（11, 0, 0）之后，
#   TB 必须报 tohost=11；旧实现（每拍覆盖捕获）会报 0。
#   TB 侧 SIM 断言 "tohost result overwritten after the first write" 也会在
#   丢掉首写门控时打停。
#
# 用法：bash verification/testcases/directed/tohost_first/run.sh [OUT_DIR]
# 退出码：0 = 首写获胜；1 = 被后续写覆盖（回归）。
set -u
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh"
cd "$root" || exit 2

TC=${QY_TOOLCHAIN}/bin/riscv64-unknown-elf-gcc
OUT=${1:-${OUT_DIR:-/tmp/tohost_first}}
mkdir -p "$OUT"

# RTL 文件表与 run_core_rtl.sh 同源（DC 黑盒桩换成行为模型）
FL="$OUT/filelist.raw.f"
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop --out "$FL" >/dev/null 2>&1 \
  || { echo "RTL filelist 生成失败" >&2; exit 2; }
RL=$(sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' "$FL" \
     | rg '^rtl/' | tr '\n' ' ')
[ -n "$RL" ] || { echo "RTL filelist 为空" >&2; exit 2; }

elf="$OUT/tohost_first.elf"
"$TC" -march=rv64imac_zicsr -mabi=lp64 -nostdlib -nostartfiles \
    -T "$here/link.ld" -o "$elf" "$here/tohost_first.S" \
    || { echo "BUILD FAIL" >&2; exit 2; }

bash utils/run_core_rtl.sh --elf "$elf" --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
    --rtl-extra "$RL" --max-cycles 20000 --plusarg +tohost=0x80001000 --no-trace \
    --tohost-expect 11 --log-dir "$OUT/log" > "$OUT/run.log" 2>&1
rc=$?

th=$(jq -r '.tohost // "none"' "$OUT/log/result.json" 2>/dev/null)
if [ "$th" = "11" ] && [ "$rc" -eq 0 ]; then
    echo "PASS: tohost=$th（首写获胜；后续写未覆盖捕获）"
    exit 0
fi
echo "FAIL: tohost=$th (rc=$rc) —— 首写被后续写覆盖（详见 $OUT/log/sim.log）" >&2
rg -a -N 'tohost result overwritten|FAIL reason=tohost' "$OUT/log/sim.log" 2>/dev/null | head -4 >&2
exit 1
