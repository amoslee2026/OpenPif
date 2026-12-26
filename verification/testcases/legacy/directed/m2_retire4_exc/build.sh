#!/usr/bin/env bash
# m2_retire4_exc 构建脚本 —— 4 槽退休窗内的精确异常（窗内第 2 条 = 非法指令）
#
# 本机（远端节点 登录节点 / 开发容器）没有 riscv64 工具链，`gen.py` 用
# `../common/mini_asm.py` 直接出 `.hex`（Verilator/VCS harness 装载格式）与最小
# ELF64（给 Go ISS）。
#
# golden（expected.txt）的生成**有两条独立路径，必须一致才落盘**：
#   ① Go ISS（`models/iss/cmd/openpifiss`）跑同一个 ELF —— 纯 ISA 参考模型，与 RTL 实现无关；
#   ② `gen.py --check` 里**手算的 ISA 语义表**（每个 signature 字写清「应为多少、为什么」）。
# 只有 ① == ② 才覆盖 expected.txt ⇒ 绝不会「跑一遍多发射树、把它的输出当金标准」。
#
# 用法：
#   ./build.sh              # gen.py → hex/elf → ISS → 手算复核 → expected.txt
#   ./build.sh --hex-only   # 只重新生成 hex/elf，不动 golden
#
# @spec-ref spec/design/missue_4wide.md §5（冲刷规则）§6（退休窗）
# @spec-ref spec/ip/exceptions.md §2.1–§2.5
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
hex="$here/m2_retire4_exc.hex"
elf="$here/m2_retire4_exc.elf"
sig="$here/expected.txt"

py() {
    if command -v uv >/dev/null 2>&1; then
        (cd "$root" && uv run --no-project python "$@")
    else
        python3 "$@"
    fi
}

py "$here/gen.py"

if [[ "${1:-}" == "--hex-only" ]]; then
    echo "built $hex , $elf (ISS skipped)"
    exit 0
fi

# ISS 先写临时文件：只有正常退出才可能覆盖 golden
sig_ok=0
if timeout 300 go -C "$root/models/iss" run ./cmd/openpifiss \
    --elf "$elf" --mem-base 0x80000000 --mem-size 0x100000 \
    --tohost 0x80001000 --sig-range 0x80002000:0x80002080 \
    --max-insn 100000 --sig "$sig.tmp" --quiet; then
    [[ -f "$sig.tmp" ]] && sig_ok=1
fi

if (( sig_ok == 0 )); then
    echo "warning: ISS 不可用或未正常退出；保留既有 expected.txt（若存在）" >&2
    rm -f "$sig.tmp"
    exit 0
fi

# 手算复核：不一致就不许写 golden（防止把错序/错语义固化成金标准）
if ! py "$here/gen.py" --check "$sig.tmp"; then
    echo "error: ISS 输出与 ISA 手算表不一致；拒绝覆盖 $sig" >&2
    exit 1
fi

mv -f "$sig.tmp" "$sig"
echo "ISS + 手算复核: PASS"
echo "built $hex , $elf , $sig"
