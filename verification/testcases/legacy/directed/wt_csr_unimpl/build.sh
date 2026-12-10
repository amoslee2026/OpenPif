#!/usr/bin/env bash
# wt_csr_unimpl 构建脚本（单变量探针，no ISS golden）：.S → ELF → 32-bit hex。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
name="wt_csr_unimpl"
elf="$here/$name.elf"
bin="$here/$name.bin"
hex="$here/$name.hex"
src="$here/$name.S"

find_prefix() {
    if [[ -n "${RISCV_PREFIX:-}" ]]; then echo "$RISCV_PREFIX"; return; fi
    if command -v riscv64-unknown-elf-gcc >/dev/null 2>&1; then echo "riscv64-unknown-elf-"; return; fi
    if command -v riscv-none-elf-gcc >/dev/null 2>&1; then echo "riscv-none-elf-"; return; fi
    echo ""
}
prefix="$(find_prefix)"
if [[ -z "$prefix" ]]; then
    echo "error: 未找到 riscv64-unknown-elf / riscv-none-elf 工具链；设置 RISCV_PREFIX 后重跑。" >&2
    exit 1
fi
compat_lib="$(dirname "$prefix")/../../compat/mpfr-4.2.1/lib"
if [[ -d "$compat_lib" ]]; then
    export LD_LIBRARY_PATH="$compat_lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

"${prefix}gcc" -march=rv64i_zicsr -mabi=lp64 -nostdlib -mno-relax -Wl,--no-relax \
    -T "$here/link.ld" -o "$elf" "$src"
"${prefix}objcopy" -O binary "$elf" "$bin"
python3 - "$bin" "$hex" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
if len(data) % 4:
    data += b"\0" * (4 - len(data) % 4)
out = ["@80000000"]
for i in range(0, len(data), 4):
    out.append("%08x" % int.from_bytes(data[i:i + 4], "little"))
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY
echo "built $hex"
