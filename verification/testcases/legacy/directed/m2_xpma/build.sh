#!/usr/bin/env bash
# m2_xpma 构建脚本 —— 非对齐访存 × Device 段（PMA 可达性）优先组合定向用例
#
# 注意：本用例的 `.hex` **故意不入库**（S1 修好 `ex_mem_split` 的 PMA 判据之前，
# 它在回归里会是红的）。详见本目录 README / gen.py 头部注释。
#
# 本机（远端节点 登录节点）没有 riscv64 工具链，`gen.py` 用 `../common/mini_asm.py`
# 直接出 `.hex` 与最小 ELF64，再用 Go ISS 生成 golden。
#
# 用法：
#   ./build.sh              # gen.py + ISS → m2_xpma.hex/.elf/expected.txt
#   ./build.sh --hex-only   # 只重新生成 hex/elf，不动 golden
#
# @spec-ref: plan/missue_p2_map.md §5.3.19
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
hex="$here/m2_xpma.hex"
elf="$here/m2_xpma.elf"
sig="$here/expected.txt"

gen() {
    if command -v uv >/dev/null 2>&1; then
        (cd "$root" && uv run --no-project python "$here/gen.py")
    else
        python3 "$here/gen.py"
    fi
}

gen

if [[ "${1:-}" == "--hex-only" ]]; then
    echo "built $hex , $elf (ISS skipped)"
    exit 0
fi

# ISS 先写临时文件：只有 ISS 正常退出才覆盖 golden（与其它用例的 build.sh 同规矩）
sig_ok=0
if timeout 240 go -C "$root/models/iss" run ./cmd/openpifiss \
    --elf "$elf" --mem-base 0x80000000 --mem-size 0x100000 \
    --tohost 0x80001000 --sig-range 0x80002000:0x80002080 \
    --max-insn 100000 --sig "$sig.tmp" --quiet; then
    [[ -f "$sig.tmp" ]] && sig_ok=1
fi

if (( sig_ok == 1 )); then
    mv -f "$sig.tmp" "$sig"
    echo "ISS: PASS"
    echo "built $hex , $elf , $sig"
else
    echo "warning: ISS 不可用或未正常退出；保留既有 expected.txt（若存在）" >&2
    exit 0
fi
