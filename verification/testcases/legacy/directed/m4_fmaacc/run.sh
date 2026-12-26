#!/usr/bin/env bash
# m4_fmaacc 运行脚本：构建 ELF → 全核 RTL（Verilator）→ 判 tohost/UART。
#
# 用法：bash verification/testcases/legacy/directed/m4_fmaacc/run.sh [OUT_DIR]
# 判据：
#   1) tohost == 1（程序内自检：两条链结果都 = 32.0、d2 < d1、d1-d2 >= 64）；
#   2) UART 里 `FA:<d1>,<d2>,<f4>,<f5>` 可解析，并打印 Δ% = (d1-d2)/d1。
# 退出码：0 = PASS；1 = 判据不符；2 = 环境/构建错误。
set -uo pipefail
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
root="$(cd "$here/../../../../../" && pwd)"
. "$root/utils/paths.sh"
cd "$root" || exit 2

TC=${QY_TOOLCHAIN}/bin/riscv64-unknown-elf-gcc
OUT=${1:-${OUT_DIR:-$QY_TMP/m4_fmaacc}}
mkdir -p "$OUT"
ELF="$OUT/m4_fmaacc.elf"

"$TC" -march=rv64imafdc_zicsr -mabi=lp64 -nostdlib -nostartfiles \
      -T "$here/link.ld" -o "$ELF" "$here/m4_fmaacc.S" \
  || { echo "BUILD FAIL" >&2; exit 2; }

FL="$OUT/filelist.raw.f"
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop --out "$FL" >/dev/null 2>&1 \
  || { echo "RTL filelist 生成失败" >&2; exit 2; }
RL=$(sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' "$FL" \
     | rg '^rtl/' | tr '\n' ' ')
[ -n "$RL" ] || { echo "RTL filelist 为空" >&2; exit 2; }

LOGD="$OUT/log"
mkdir -p "$LOGD"
bash utils/run_core_rtl.sh --elf "$ELF" \
    --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$RL" \
    --max-cycles 200000 --plusarg +tohost=0x80001000 --plusarg +tohost_expect=1 \
    --no-trace --log-dir "$LOGD" > "$LOGD.run.log" 2>&1

th=$(jq -r '.tohost // "none"' "$LOGD/result.json" 2>/dev/null)
uart=$(jq -r '.uart // ""' "$LOGD/result.json" 2>/dev/null)
line=$(printf '%s' "$uart" | rg -o 'FA:[0-9a-f]+,[0-9a-f]+,[0-9a-f]+,[0-9a-f]+' | tail -1)

echo "m4_fmaacc: tohost=$th  $line"
if [ "$th" != "1" ]; then
    echo "FAIL: tohost=$th（期望 1）；日志 $LOGD.run.log" >&2
    exit 1
fi
if [ -z "$line" ]; then
    echo "FAIL: UART 缺 FA: 行（早唤醒探针未打印）" >&2
    exit 1
fi
d1=$((16#${line:3:16}))
d2=$((16#${line:20:16}))
f4=${line:37:16}
f5=${line:54:16}
delta=$((d1 - d2))
awk -v d1="$d1" -v d2="$d2" -v delta="$delta" \
    'BEGIN { printf "m4_fmaacc: fmadd_chain=%d acc_chain=%d delta=%d Δ%%=%.1f\n", d1, d2, delta, 100.0*delta/d1 }'
printf "m4_fmaacc: f4=%s f5=%s (期望 4040000000000000)\n" "$f4" "$f5"
echo "m4_fmaacc: PASS"
exit 0
