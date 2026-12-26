#!/usr/bin/env bash
# m3_l2_cov2 构建脚本：.S → ELF → 稀疏 32-bit hex（供 harness 装载），
# 并用 Go ISS（models/iss/cmd/openpifiss）生成 golden signature（expected.txt）。
#
# 与 m1_csr_trap/build.sh 的唯一差别：用例名与源文件（-march 仍为
# rv64i_zicsr —— 厂商指令在 .S 里用 .word 编码宏写出，不依赖 binutils 认识
# th.* 助记符；binutils 2.35 不支持 XThead）。
#
# 用法：
#   ./build.sh              # 重新生成 m3_l2_cov2.hex + expected.txt
#   ./build.sh --hex-only   # 只从 .S 重新生成 hex，不跑 ISS
#
# 工具链解析顺序：$RISCV_PREFIX（如 .../bin/riscv64-unknown-elf-）
#   → PATH 中的 riscv64-unknown-elf-* → RISCV_PREFIX 指定的工具链。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../../" && pwd)"
elf="$here/m3_l2_cov2.elf"
hex="$here/m3_l2_cov2.hex"
sig="$here/expected.txt"
src="$here/m3_l2_cov2.S"

find_prefix() {
    if [[ -n "${RISCV_PREFIX:-}" ]]; then
        echo "$RISCV_PREFIX"
        return
    fi
    if command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then
        echo "riscv64-unknown-elf-"
        return
    fi
    echo ""
}

prefix="$(find_prefix)"
if [[ -z "$prefix" ]]; then
    echo "error: 未找到 riscv64-unknown-elf 工具链；仓内已提交 m3_l2_cov2.hex/expected.txt，" >&2
    echo "       可设置 RISCV_PREFIX 后重跑本脚本。" >&2
    exit 1
fi

# 工具链自带的 compat 库（若存在）需要显式 LD_LIBRARY_PATH
compat_lib="$(dirname "$prefix")/../../compat/mpfr-4.2.1/lib"
if [[ -d "$compat_lib" ]]; then
    export LD_LIBRARY_PATH="$compat_lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

assemble() {
    "${prefix}gcc" -march=rv64i_zicsr -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
        -T "$here/link.ld" -o "$elf" "$src"
}

gen_hex() {
    # hex 按 ELF 的 PT_LOAD **稀疏** 输出（`@<paddr>` + 该段的字）：本用例的 15 个
    # 取指桩在 0x8001_1040..0x8008_1040 各占 4 B，扁平镜像会是 520 KB（99.9% 是
    # 空洞）；稀疏格式让 .hex 保持几 KB，harness 的 `@addr` 解析原生支持。
    python3 - "$elf" "$hex" <<'PY'
import struct, sys
elf, out_path = sys.argv[1], sys.argv[2]
d = open(elf, "rb").read()
assert d[:4] == b"\x7fELF" and d[4] == 2, "expect ELF64"
e_phoff, = struct.unpack_from("<Q", d, 0x20)
e_phentsize, e_phnum = struct.unpack_from("<HH", d, 0x36)
lines = []
for i in range(e_phnum):
    off = e_phoff + i * e_phentsize
    p_type, _p_flags = struct.unpack_from("<II", d, off)
    p_offset, _p_vaddr, p_paddr, p_filesz = struct.unpack_from("<QQQQ", d, off + 8)
    if p_type != 1 or p_filesz == 0:      # 只取 PT_LOAD 的装载映像
        continue
    seg = d[p_offset:p_offset + p_filesz]
    if len(seg) % 4:
        seg += b"\0" * (4 - len(seg) % 4)
    lines.append("@%08x" % p_paddr)
    for j in range(0, len(seg), 4):
        lines.append("%08x" % int.from_bytes(seg[j:j + 4], "little"))
open(out_path, "w").write("\n".join(lines) + "\n")
PY
}

# ISS 先写到临时文件：只有 ISS 正常结束时才用它覆盖 expected.txt，
# 避免超时/崩溃/回归中的 ISS 输出污染 golden。`go -C` 避免切目录。
iss_rc=0
iss_sig=0
run_iss() {
    local rc=0
    timeout 240 go -C "$root/models/iss" run ./cmd/openpifiss \
        --elf "$elf" --mem-base 0x80000000 --mem-size 0x100000 \
        --tohost 0x80001000 --sig-range 0x80002000:0x80002080 \
        --max-insn 100000 --sig "$sig.tmp" --quiet || rc=$?
    [[ -f "$sig.tmp" ]] && iss_sig=1
    return $rc
}

assemble
gen_hex

if [[ "${1:-}" == "--hex-only" ]]; then
    echo "built $hex (ISS skipped)"
    exit 0
fi

run_iss; iss_rc=$?
if (( iss_rc == 0 )) && (( iss_sig == 1 )); then
    mv -f "$sig.tmp" "$sig"
    echo "ISS: PASS"
    echo "built $hex, $sig"
    exit 0
fi

if (( iss_sig == 0 || iss_rc == 124 )) || [[ ! -f "$sig" ]]; then
    echo "warning: ISS 不可用或首个 golden 尚未生成；保留既有 expected.txt（若存在）" >&2
    echo "built $hex（未更新 expected.txt）"
    exit 0
fi

echo "warning: ISS 运行结果为 FAIL（可能是 ISS 回归，非用例问题）；保留既有 expected.txt" >&2
echo "built $hex（未更新 expected.txt）"
exit 1
