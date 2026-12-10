#!/usr/bin/env bash
# fp_special 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/fp_special.s" \
        --out "$here/build" --name fp_special \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/fp_special.elf"
echo "built: $here/fp_special.elf"
