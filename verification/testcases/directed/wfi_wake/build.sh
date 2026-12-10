#!/usr/bin/env bash
# wfi_wake 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/wfi_wake.s" \
        --out "$here/build" --name wfi_wake \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/wfi_wake.elf"
echo "built: $here/wfi_wake.elf"
