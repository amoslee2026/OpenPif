#!/usr/bin/env bash
# vf_illegal 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/vf_illegal.s" \
        --out "$here/build" --name vf_illegal \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/vf_illegal.elf"
echo "built: $here/vf_illegal.elf"
