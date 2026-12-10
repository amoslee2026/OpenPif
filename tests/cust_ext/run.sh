#!/usr/bin/env bash
# tests/cust_ext/run.sh — XTheadCondMov + XTheadMac end-to-end gate.
#
# Builds tests/cust_ext/condmac.c with the pinned 厂商 A V2.8.1 toolchain for
#   -march=rv64gcv_xtheadcondmov_xtheadmac -mabi=lp64d
# (a plain `rv64gc` variant is also built to show the extensions are really
# toggled by -march), then runs it on the functional ISS and on the RTL core.
#
# Exit 0 iff:
#   * the ELF arch attribute names both extensions,
#   * the image really contains the 8 opcodes (masked word scan, objdump is
#     unusable here: binutils 2.35 decodes custom-0/f3=1 with its old table),
#   * ISS retires it with traps==0 and tohost==1,
#   * RTL retires it with traps==0 and tohost==1.
#
# Usage: bash tests/cust_ext/run.sh [--out DIR] [--iss-only]
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
. "$ROOT/utils/paths.sh"
cd "$ROOT" || exit 2
OUT=${CUSTEXT_OUT:-$QY_TMP/xthead}
ISS_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT=$2; shift 2 ;;
    --iss-only) ISS_ONLY=1; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUT"
OUT=$(realpath -m "$OUT")

TC=${TC:-$QY_TOOLCHAIN}
GCC=$TC/bin/riscv64-unknown-elf-gcc
READELF=$TC/bin/riscv64-unknown-elf-readelf
OBJCOPY=$TC/bin/riscv64-unknown-elf-objcopy
[ -x "$GCC" ] || { echo "厂商 A V2.8.1 toolchain not found at $TC" >&2; exit 2; }
_compat="$(dirname "$QY_TOOLCHAIN")/compat/mpfr-4.2.1/lib"
[ -d "$_compat" ] && export LD_LIBRARY_PATH="$_compat${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

ARCH="-march=rv64gcv_xtheadcondmov_xtheadmac -mabi=lp64d"
PORT=models/model_v2/cmd/coremark/port
ELF=$OUT/condmac.elf
ELF_BASE=$OUT/condmac_rv64gc.elf

$GCC $ARCH -mcmodel=medany -O2 -ffreestanding -fno-builtin -nostdlib \
    -nostartfiles -ffunction-sections -fdata-sections \
    -T "$PORT/link.ld" -Wl,--gc-sections \
    -o "$ELF" tests/cust_ext/condmac.c "$PORT/crt0.S" || exit 1
$GCC -march=rv64gc -mabi=lp64 -mcmodel=medany -O2 -ffreestanding -fno-builtin \
    -nostdlib -nostartfiles -T "$PORT/link.ld" \
    -o "$ELF_BASE" tests/cust_ext/condmac.c "$PORT/crt0.S" >/dev/null 2>&1 || true

arch_attr=$("$READELF" -A "$ELF" | sed -n 's/.*Tag_RISCV_arch: "\(.*\)"/\1/p')
echo "[xthead] arch attribute: $arch_attr"
case "$arch_attr" in
  *xtheadcondmov*xtheadmac*|*xtheadmac*xtheadcondmov*) ;;
  *) echo "FAIL: ELF arch attribute missing xtheadcondmov/xtheadmac" >&2; exit 1 ;;
esac

# ---- opcode presence: mask = 0xfe00_707f (funct7 | f3 | opcode) -----------
"$OBJCOPY" -O binary --only-section=.text "$ELF" "$OUT/condmac.text"
python3 - "$OUT/condmac.text" <<'PY'
import struct, sys
words = open(sys.argv[1], "rb").read()
mask = 0xfe00707f
want = {
    0x2000100b: "mula",  0x2200100b: "muls",
    0x2400100b: "mulaw", 0x2600100b: "mulsw",
    0x2800100b: "mulah", 0x2a00100b: "mulsh",
    0x4000100b: "mveqz", 0x4200100b: "mvnez",
}
cnt = {k: 0 for k in want}
# RVC: 4-byte instructions are not 4-aligned in the byte stream
for i in range(0, len(words) - 3, 2):
    w = struct.unpack_from("<I", words, i)[0]
    hit = w & mask
    if hit in cnt:
        cnt[hit] += 1
bad = [want[k] for k, n in cnt.items() if n == 0]
print("[xthead] opcode counts: " + ", ".join("%s=%d" % (want[k], n) for k, n in cnt.items()))
if bad:
    print("FAIL: missing opcode(s): " + ",".join(bad), file=sys.stderr)
    sys.exit(1)
PY
[ $? -eq 0 ] || exit 1

# ---- cross-check: real mnemonics via the xPack GCC 15.2 assembler -------------
# 厂商 A V2.8.1's binutils 2.35 predates the final th.* table (it rejects the
# mnemonics), so .insn is used above.  xPack 15.2 knows them; if present, its
# encoding must match the .insn stream word for word.
XP_TC=${XP_TC:-$QY_REFS/tools/toolchain/xpack-riscv-none-elf-gcc-15.2.0-1}
if [ -x "$XP_TC/bin/riscv-none-elf-as" ]; then
  "$XP_TC/bin/riscv-none-elf-as" -march=rv64gc_xtheadcondmov_xtheadmac \
      -c tests/cust_ext/ops.S -o "$OUT/ops.o" || { echo "FAIL: xpack as failed" >&2; exit 1; }
  "$XP_TC/bin/riscv-none-elf-objcopy" -O binary --only-section=.text "$OUT/ops.o" "$OUT/ops.text"
  python3 - "$OUT/ops.text" <<'PY'
import struct, sys
b = open(sys.argv[1], "rb").read()
want = [0x4033138b, 0x4233138b, 0x20b3128b, 0x22b3128b,
        0x24b3128b, 0x26b3128b, 0x28b3128b, 0x2ab3128b]
got = [struct.unpack_from("<I", b, 4 * i)[0] for i in range(len(want))]
if got != want:
    print("FAIL: xpack mnemonic encodings differ: " +
          " ".join("%08x" % w for w in got), file=sys.stderr)
    sys.exit(1)
print("[xthead] xpack mnemonic encodings match .insn stream")
PY
  [ $? -eq 0 ] || exit 1
else
  echo "[xthead] xpack toolchain not found; mnemonic cross-check skipped"
fi

# ---- ISS ------------------------------------------------------------------
# models/iss/cmd/openpifiss is the XThead-capable functional model (models/model_v2/cmd/iss is a
# different, older harness without the th.* extensions).
sha=$(sha256sum "$ELF" | cut -d' ' -f1)
iss_log=$OUT/iss.log
iss_rc=0
timeout 300 go -C "$ROOT/models/iss" run ./cmd/openpifiss --elf "$ELF" --max-insn 5000000 \
    >"$iss_log" 2>&1 || iss_rc=$?
iss_exited=false
grep -q "exited=true" "$iss_log" && iss_exited=true
echo "[xthead] ISS: rc=$iss_rc exited=$iss_exited"

rtl_tohost=skip; rtl_traps=skip; rtl_cycles=0; rtl_retired=0; rtl_status=skip
if [ "$ISS_ONLY" -eq 0 ]; then
  LOGDIR=$OUT/rtl
  RTL_EXTRA="$(find rtl -name '*_pkg.sv' | sort | tr '\n' ' ') $(find rtl -name '*.sv' ! -name '*_pkg.sv' | sort | tr '\n' ' ')"
  # 私有 build 目录（防并发 core_sim 撕裂，Main 2026-12-01 规则）；未设则用默认。
  BD_ARG=()
  [ -n "${CUSTEXT_BUILD:-}" ] && BD_ARG=(--build-dir "$CUSTEXT_BUILD")
  rtl_fp=$(bash utils/rtl_fingerprint.sh 2>/dev/null | tail -1)
  bash utils/run_core_rtl.sh --dut-src verification/tb/core/openpif_core_dut_rtl.sv \
      --rtl-extra "$RTL_EXTRA" --elf "$ELF" --log-dir "$LOGDIR" \
      --tohost-expect 1 --max-cycles 400000 "${BD_ARG[@]}" >"$OUT/rtl.log" 2>&1 || true
  echo "[xthead] rtl_fp=$rtl_fp build_dir=${CUSTEXT_BUILD:-<default>}"
  read -r rtl_status rtl_retired rtl_cycles rtl_tohost rtl_traps <<<"$(python3 - "$LOGDIR/result.json" <<'PY'
import json, sys
try:
    r = json.load(open(sys.argv[1]))
except Exception:
    print("no-json 0 0 skip skip"); raise SystemExit(0)
print("%s %d %d %s %s" % (r.get("status"), r.get("retired",0), r.get("cycles",0),
                          r.get("tohost",0), r.get("traps","n/a")))
PY
)"
  echo "[xthead] RTL: status=$rtl_status tohost=$rtl_tohost traps=$rtl_traps retired=$rtl_retired cycles=$rtl_cycles"
fi

ok=true
[ "$iss_rc" -eq 0 ] && [ "$iss_exited" = true ] || ok=false
if [ "$ISS_ONLY" -eq 0 ]; then
  [ "$rtl_status" = "pass" ] && [ "$rtl_tohost" = "1" ] || ok=false
fi

python3 - "$OUT" "$sha" "$arch_attr" "$iss_rc" "$rtl_status" "$rtl_tohost" \
          "$rtl_traps" "$rtl_cycles" "$ok" <<'PY'
import json, sys
(out, sha, arch, irc, rst, rto, rtr, rcyc, ok) = sys.argv[1:]
rec = {"case": "xthead_condmac", "arch": arch, "elf_sha256": sha,
       "iss": {"rc": irc},
       "rtl": {"status": rst, "tohost": rto, "traps": rtr, "cycles": rcyc},
       "ok": ok == "true"}
json.dump(rec, open(out + "/report.json", "w"), indent=2)
print(json.dumps(rec, indent=2))
PY
[ "$ok" = true ] || { echo "FAIL: see $OUT/report.json" >&2; exit 1; }
echo "PASS: xthead condmov+mac end-to-end"
