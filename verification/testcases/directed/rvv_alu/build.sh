#!/usr/bin/env bash
# rvv_alu 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/rvv_alu.s" \
        --out "$here/build" --name rvv_alu \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/rvv_alu.elf"
echo "built: $here/rvv_alu.elf"
