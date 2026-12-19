#!/usr/bin/env bash
# bpu_recovery 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/bpu_recovery.s" \
        --out "$here/build" --name bpu_recovery \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/bpu_recovery.elf"
echo "built: $here/bpu_recovery.elf"
