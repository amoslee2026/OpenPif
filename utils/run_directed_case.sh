#!/usr/bin/env bash
# run_directed_case.sh — 定向用例 ELF 跑 official TB（tb_vendor_core，本机 Verilator）
#
# 为什么用 official TB 而不是 run_core_rtl.sh：PLIC / JTAG 调试壳 / APB timer 只在
# official TB 里建模，而 coverage 通道（VCS）跑的也是这一个 TB。定向用例的「本机 PASS」
# 因此与覆盖率通道同源（同一 TB、同一 plusarg），不会出现「本机过、覆盖率看不到」。
#
# 用法:
#   bash utils/run_directed_case.sh --elf x.elf --case x [--plusarg "+plic_src=3 +require_claim=1"]
#        [--max-cycles 400000] [--out logs/directed/x] [--timeout 900]
# 产物: <out>/{x.hex,x.json,x.sim.log,x.report,x.print.log}; rc=0 仅当 RESULT PASS。
set -uo pipefail
SELF=${BASH_SOURCE[0]:-$0}
ROOT=$(cd "$(dirname "$SELF")/.." && pwd) || exit 2
cd "$ROOT" || exit 2
. utils/paths.sh 2>/dev/null || true
. utils/vendor_sim_build.sh

ELF=""; CASE=""; PLUS=""; MAXC=${DIRECTED_MAX_CYCLES:-400000}; OUT=""; TMO=${DIRECTED_TIMEOUT:-900}
while [ $# -gt 0 ]; do
    case "$1" in
        --elf) ELF=$2; shift 2 ;;
        --case) CASE=$2; shift 2 ;;
        --plusarg) PLUS=$2; shift 2 ;;
        --max-cycles) MAXC=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --timeout) TMO=$2; shift 2 ;;
        -h|--help) sed -n '2,15p' "$SELF"; exit 0 ;;
        *) echo "usage: $0 --elf X.elf --case NAME [--plusarg \"...\"] [--max-cycles N] [--out DIR]" >&2; exit 2 ;;
    esac
done
[ -n "$ELF" ] && [ -n "$CASE" ] || { echo "usage: $0 --elf X.elf --case NAME ..." >&2; exit 2; }
[ -f "$ELF" ] || { echo "error: ELF 不存在 $ELF" >&2; exit 2; }
ELF=$(readlink -f "$ELF")
OUT=${OUT:-logs/directed/$CASE}
mkdir -p "$OUT" || exit 2

python3 verification/tb/vendor/elf2hex.py "$ELF" "$OUT/$CASE.hex" --base 0x80000000 \
    --json "$OUT/$CASE.json" > "$OUT/conv.log" 2>&1 \
    || { echo "error: elf2hex 失败（$OUT/conv.log）" >&2; exit 2; }
read -r boot hbase < <(python3 -c \
    'import json,sys; m=json.load(open(sys.argv[1])); print(hex(m["entry"]), hex(m["base"]))' \
    "$OUT/$CASE.json") || exit 2

SIMBIN=$(vendor_sim_build logs/vendor_tb/build "$OUT/verilator_build.log") || exit 3

# shellcheck disable=SC2086
timeout "$TMO" "$SIMBIN" +case="$CASE" +hex="$OUT/$CASE.hex" +report="$OUT/$CASE.report" \
    +print="$OUT/$CASE.print.log" +max_cycles="$MAXC" +latency=1 \
    +boot_pc="$boot" +hex_base="$hbase" $PLUS \
    > "$OUT/$CASE.sim.log" 2>&1
rc=$?
res=$(grep -oE "RESULT $CASE (PASS|FAIL|BLOCKED) [0-9]+" "$OUT/$CASE.sim.log" | tail -1)
echo "[directed] ${res:-RESULT $CASE NORESULT (sim rc=$rc)}"
case "$res" in
    *" PASS "*) exit 0 ;;
    *) exit 1 ;;
esac
