#!/usr/bin/env bash
# cache_pressure 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/cache_pressure.s" \
        --out "$here/build" --name cache_pressure \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/cache_pressure.elf"
echo "built: $here/cache_pressure.elf"
