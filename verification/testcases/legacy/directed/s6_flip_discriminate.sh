#!/usr/bin/env bash
# s6_flip_discriminate.sh — S6 收口预检：ENABLE_RVV 默认值双向负向判别
#
# 判据（D-RVV-03，rvv.md §3 + Main 裁决 ccde23fab）：
#   同一批 ELF 在两种构建上必须表现相反：
#     · +define+OPENPIF_RVV（ENABLE_RVV=1）：misa.V=1，全部 V 指令可执行 ⇒ tohost=1；
#     · 默认（ENABLE_RVV=0）：misa.V=0，vset 判非法（cause 2）⇒ 含 V 指令的用例
#       必须以陷阱路径收尾（tohost≠1 即为判别成功；全 0/V-free 用例两边都必须 tohost=1）。
# 用途：S6 翻默认值前跑一次，翻完后在同一脚本上验证「两边都 tohost=1」。
#
# 用法：bash verification/testcases/legacy/directed/s6_flip_discriminate.sh
set -uo pipefail

WT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../" && pwd)"
cd "$WT" || exit 2

ELFS=(
  "verification/testcases/legacy/directed/m4_alu/m4_alu.elf:vec_full:expect_on_pass"
  "verification/testcases/legacy/directed/m4_vset/m4_vset.elf:vec_full:expect_on_pass"
)
FAIL=0

FLIST="$(find "$WT/rtl" -name '*_pkg.sv' | sort; find "$WT/rtl" -name '*.sv' ! -name '*_pkg.sv' | sort)"

run_one() { # elf tag def
    local elf="$1" tag="$2" def="$3"
    local out
    QY_RTL_DEFINES="$def" bash utils/run_core_rtl.sh \
        --elf "$elf" --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
        --rtl-extra "$FLIST" --max-cycles 100000 > "/tmp/s6_${tag}.log" 2>&1
    out=$(rg -o "tohost=0x[0-9a-f]+" "/tmp/s6_${tag}.log" | head -1)
    printf '%-14s %-28s %s\n' "$tag" "$(basename "$elf")" "${out:-no-result}"
}

echo "== S6 双向判别（当前默认 ENABLE_RVV=0）=="
for e in "${ELFS[@]}"; do
    elf="${e%%:*}"; rest="${e#*:}"
    run_one "$elf" "on(+define)" "+define+OPENPIF_RVV"
done
for e in "${ELFS[@]}"; do
    elf="${e%%:*}"
    run_one "$elf" "off(default)" ""
done

echo
echo "判读：on 行应全部 tohost=0x1；off 行应为 tohost=0x2（陷阱路径=判别成功）。"
echo "S6 翻默认值后重跑：on/off 两行都应 tohost=0x1（且 misa.V=1 由 tb_csr 钉死）。"
exit "$FAIL"
