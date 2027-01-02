#!/usr/bin/env bash
# mmu_ad 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/mmu_ad.s" \
        --out "$here/build" --name mmu_ad \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/mmu_ad.elf"
echo "built: $here/mmu_ad.elf"
