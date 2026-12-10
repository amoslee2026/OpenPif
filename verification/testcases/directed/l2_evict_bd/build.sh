#!/usr/bin/env bash
# l2_evict_bd 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/l2_evict_bd.s" \
        --out "$here/build" --name l2_evict_bd \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/l2_evict_bd.elf"
echo "built: $here/l2_evict_bd.elf"
