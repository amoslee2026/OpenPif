#!/usr/bin/env bash
# tests/zfh/run.sh — Zfh (binary16) end-to-end gate.
#
# Builds tests/zfh/zfh.c with the 厂商 A V2.8.1 toolchain for
#   -march=rv64gc_zba_zbb_zbc_zbs_zicond_zfh -mabi=lp64d
# against the existing bare-metal startup (models/model_v2/cmd/coremark/port/crt0.S and
# link.ld), runs it on the functional ISS and compares the tohost checksum with
# the one produced by the independent exact binary16 model in zfh_ref.py.
#
# Usage: bash tests/zfh/run.sh [--out DIR]
# Exit 0 iff the ELF really contains Zfh instructions, the ISS retires it with
# no traps, and tohost equals the reference checksum.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
. "$ROOT/utils/paths.sh"
cd "$ROOT"
OUT=${ZFH_OUT:-$QY_TMP/zfh}
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT=$2; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUT"
# The ISS runs with models/model_v2/ as its cwd, so resolve the output directory now.
OUT=$(realpath -m "$OUT")

TC=${TC:-$QY_TOOLCHAIN}
GCC=$TC/bin/riscv64-unknown-elf-gcc
OBJDUMP=$TC/bin/riscv64-unknown-elf-objdump
[ -x "$GCC" ] || { echo "厂商 A V2.8.1 toolchain not found at $TC" >&2; exit 2; }

ARCH="-march=rv64gc_zba_zbb_zbc_zbs_zicond_zfh -mabi=lp64d"
PORT=models/model_v2/cmd/coremark/port
ELF=$OUT/zfh.elf

$GCC $ARCH -mcmodel=medany -O2 -ffreestanding -fno-builtin -nostdlib \
    -nostartfiles -ffunction-sections -fdata-sections \
    -T "$PORT/link.ld" -Wl,--gc-sections \
    -o "$ELF" tests/zfh/zfh.c "$PORT/crt0.S" -lgcc
"$OBJDUMP" -d "$ELF" >"$OUT/zfh.dump"

# Guard against a compiler that silently emulates `_Float16`: the image must
# contain the Zfh opcodes themselves.
zfh_insns=$(grep -cE '[[:space:]](flh|fsh|fadd\.h|fsub\.h|fmul\.h|fdiv\.h|fsqrt\.h|fmadd\.h|fmin\.h|fmax\.h|fsgnj[nx]?\.h|fclass\.h|fmv\.[xh]\.h|fcvt\.[wl]u?\.[hw]|fcvt\.h\.[wl]u?)[[:space:]]' "$OUT/zfh.dump" || true)
if [ "${zfh_insns:-0}" -lt 10 ]; then
  echo "FAIL: only $zfh_insns Zfh instructions in $OUT/zfh.dump" >&2
  exit 1
fi

sha=$(sha256sum "$ELF" | cut -d' ' -f1)
want=$(python3 tests/zfh/zfh_ref.py)
json=$(cd models/model_v2 && go run ./cmd/iss --elf "$ELF" --uart 2>/dev/null || true)
got=$(printf '%s' "$json" | python3 -c '
import json, sys
try:
    r = json.load(sys.stdin)
except Exception:
    print("no-json")
    raise SystemExit(0)
print("%016x" % r["tohost"])')
traps=$(printf '%s' "$json" | python3 -c 'import json,sys;print(json.load(sys.stdin)["traps"])')
stopped=$(printf '%s' "$json" | python3 -c 'import json,sys;print(json.load(sys.stdin)["stopped"])')
retired=$(printf '%s' "$json" | python3 -c 'import json,sys;print(json.load(sys.stdin)["retired"])')

ok=false
if [ "$got" = "$want" ] && [ "$traps" = "0" ] && [ "$stopped" = "tohost" ]; then
  ok=true
fi

python3 - "$OUT" "$sha" "$want" "$got" "$ok" "$retired" "$zfh_insns" <<'PY'
import json, sys
out, sha, want, got, ok, retired, insns = sys.argv[1:]
rec = {
    "case": "zfh_float16",
    "march": "rv64gc_zba_zbb_zbc_zbs_zicond_zfh",
    "mabi": "lp64d",
    "elf_sha256": sha,
    "crc_ok": False,          # this case has no CoreMark CRC
    "checksum_expected": "0x" + want,
    "checksum_actual": "0x" + got,
    "checksum_ok": ok == "true",
    "zfh_insns": int(insns),
    "traps": 0 if ok == "true" else -1,
    "retired": int(retired),
}
json.dump(rec, open(out + "/zfh.json", "w"), indent=2)
print("zfh_float16: checksum=%s (%s) zfh_insns=%s retired=%s"
      % (got, "PASS" if ok == "true" else "FAIL want " + want, insns, retired))
sys.exit(0 if ok == "true" else 1)
PY
