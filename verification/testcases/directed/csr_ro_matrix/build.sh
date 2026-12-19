#!/usr/bin/env bash
# csr_ro_matrix 构建：官方口径（crt0_hp.s + linker_hp.lcf），见 utils/build_vendor_case.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../../../../" && pwd)"
elf=$(bash "$root/utils/build_vendor_case.sh" --src "$here/csr_ro_matrix.s" \
        --out "$here/build" --name csr_ro_matrix \
        --inc verification/tb/vendor/ext_cases/common)
cp -f "$elf" "$here/csr_ro_matrix.elf"
echo "built: $here/csr_ro_matrix.elf"
