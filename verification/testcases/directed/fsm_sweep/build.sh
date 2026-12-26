#!/usr/bin/env bash
# fsm_sweep 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/fsm_sweep.s" \
        --out "$here/build" --name fsm_sweep \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/fsm_sweep.elf"
echo "built: $here/fsm_sweep.elf"
