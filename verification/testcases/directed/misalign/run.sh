#!/usr/bin/env bash
# misalign 运行脚本：ELF → 真核（Verilator）+ ISS 逐退休/逐 store 对拍
#
# 判据（见 misalign.S 头注释）：tohost = 1 且 RTL ↔ ISS 无分歧。
# 失败时 tohost = (1<<16) | ERR，脚本打印 ERR 码。
#
# 用法：bash verification/testcases/directed/misalign/run.sh [OUT_DIR]
# 退出码：0 = PASS；1 = 用例失败/对拍分歧/构建失败。
set -u
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
root="$(cd "$here/../../../../" && pwd)"
. "$root/utils/paths.sh"
OUT=${1:-${OUT_DIR:-/tmp/misalign_directed}}
mkdir -p "$OUT"

bash "$here/build.sh" || exit 2
elf="$here/misalign.elf"

bash "$root/utils/run_golden_check.sh" "$elf" 20000 --log-dir "$OUT/golden" > "$OUT/golden.log" 2>&1
rc=$?

th=$(jq -r '.tohost // "none"' "$OUT/golden/result.json" 2>/dev/null)
case "$th" in
    1)
        if [ "$rc" -eq 0 ]; then
            echo "PASS: tohost=1，RTL ↔ ISS 无分歧（$OUT/golden）"
            exit 0
        fi
        echo "FAIL: tohost=1 但 RTL ↔ ISS 对拍有分歧（rc=$rc，见 $OUT/golden.log）" >&2
        exit 1
        ;;
    none|"")
        echo "FAIL: 未观察到 tohost（rc=$rc，见 $OUT/golden.log）" >&2
        exit 1
        ;;
    *)
        err=$(( th - 65536 ))
        echo "FAIL: tohost=$th ⇒ ERR $err（详见 misalign.S 的 ERR 表 / $OUT/golden/golden.log）" >&2
        exit 1
        ;;
esac
