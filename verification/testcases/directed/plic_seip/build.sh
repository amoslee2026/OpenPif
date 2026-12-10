#!/usr/bin/env bash
# plic_seip 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/plic_seip.s" \
        --out "$here/build" --name plic_seip \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/plic_seip.elf"
echo "built: $here/plic_seip.elf"
