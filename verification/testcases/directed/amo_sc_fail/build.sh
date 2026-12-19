#!/usr/bin/env bash
# amo_sc_fail 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/amo_sc_fail.s" \
        --out "$here/build" --name amo_sc_fail \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/amo_sc_fail.elf"
echo "built: $here/amo_sc_fail.elf"
