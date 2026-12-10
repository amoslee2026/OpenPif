#!/usr/bin/env bash
# zawrs_svinval 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/zawrs_svinval.s" \
        --out "$here/build" --name zawrs_svinval \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/zawrs_svinval.elf"
echo "built: $here/zawrs_svinval.elf"
