#!/bin/sh
# Build the synthetic branch/memory workload into cmd/coremark/testdata.
# Needs the same bare-metal startup/link script as CoreMark.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
gcc=${RISCV_GCC:-${OPENPIF_REFS:-$HOME/thead/refs_tools}/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1/bin/riscv-none-elf-gcc}
out="$root/cmd/coremark/testdata/synth.elf"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
arch="-march=rv64gc_zicsr_zifencei -mabi=lp64d -mcmodel=medany"
"$gcc" $arch -O2 -ffreestanding -fno-builtin -c "$here/synth.c" -o "$tmp/synth.o"
"$gcc" $arch -c "$root/cmd/coremark/port/crt0.S" -o "$tmp/crt0.o"
"$gcc" $arch -nostdlib -Wl,--no-relax -T "$here/link.ld" \
  "$tmp/crt0.o" "$tmp/synth.o" -o "$out"
"$gcc" -print-file-name=libgcc.a >/dev/null 2>&1 || true
echo "built $out"
