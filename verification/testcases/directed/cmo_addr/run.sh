#!/usr/bin/env bash
# run.sh — 定向回归：按行/单点 CMO 的「地址是否真的送达」（G1）
#
# 判据（见 cmo_addr.S 头注释）：cpa→iall→ld 的读回值、ipa 丢弃脏行后的读回值、
#   cval1/cva 的读回值、自修改代码下 icache.ipa/iall 的取指结果。任一不符 ⇒
#   程序写 tohost=0xDEAD ⇒ FAIL。全部通过 ⇒ tohost=1。
#
# 两个变体（同时跑，都 PASS 才算 PASS）：
#   cmo_addr.S        原版：CMO 之后用 csrr mscratch + add 造地址依赖，钉住执行顺序；
#   cmo_addr_nocsr.S  无 CSR 依赖：CMO 之后直接 ld/jalr。这是 I-CMO-ORDER
#                     （serializing 退休前更年轻 uop 不得发射）的实际判据。
#
# 用法：bash verification/testcases/directed/cmo_addr/run.sh [OUT_DIR]
# 退出码：0 = 两个变体都通过；1 = 有断言失败（地址未送达或顺序缺口）；2 = 构建错误。
set -u
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh"
cd "$root" || exit 2

TC=${QY_TOOLCHAIN}/bin/riscv64-unknown-elf-gcc
OUT=${1:-${OUT_DIR:-/tmp/cmo_addr}}
mkdir -p "$OUT"

FL="$OUT/filelist.raw.f"
python3 utils/synth/gen_filelist.py --top openpif_core_top --sram-view flop --out "$FL" >/dev/null 2>&1 \
  || { echo "RTL filelist 生成失败" >&2; exit 2; }
RL=$(sed 's#^utils/synth/openpif_sram_model_stub.sv$#rtl/mem/openpif_sram_model.sv#' "$FL" \
     | rg '^rtl/' | tr '\n' ' ')
[ -n "$RL" ] || { echo "RTL filelist 为空" >&2; exit 2; }

fails=0
for name in cmo_addr cmo_addr_nocsr; do
    elf="$OUT/$name.elf"
    "$TC" -march=rv64i_zicsr -mabi=lp64 -nostdlib -nostartfiles -mno-relax \
        -Wl,--no-relax -T "$here/link.ld" -o "$elf" "$here/$name.S" \
        || { echo "$name: BUILD FAIL" >&2; exit 2; }

    logdir="$OUT/log"
    [ "$name" = "cmo_addr" ] || logdir="$OUT/log_$name"
    bash utils/run_core_rtl.sh --elf "$elf" --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
        --rtl-extra "$RL" --max-cycles 200000 --plusarg +tohost=0x80001000 --no-trace \
        --tohost-expect 1 --log-dir "$logdir" > "$OUT/$name.run.log" 2>&1
    rc=$?

    th=$(jq -r '.tohost // "none"' "$logdir/result.json" 2>/dev/null)
    if [ "$th" = "1" ] && [ "$rc" -eq 0 ]; then
        echo "PASS [$name]: tohost=$th"
    else
        echo "FAIL [$name]: tohost=$th (rc=$rc) —— 见 $logdir/sim.log" >&2
        fails=$((fails + 1))
    fi
done

if [ "$fails" -eq 0 ]; then
    echo "PASS: 两个变体全部通过（按行/单点 CMO 的地址全部送达，且无 CSR 依赖版本成立）"
    exit 0
fi
exit 1
