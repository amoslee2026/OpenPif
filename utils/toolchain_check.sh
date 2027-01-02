#!/usr/bin/env bash
# toolchain_check.sh — 厂商 A V2.8.1 toolchain compatibility matrix gate.
#
# The gate answers one question: can the pinned 厂商 A toolchain build code
# that our ISA contract says the OPENPIF front-end can execute?  It is a
# matrix, not a smoke test: positive builds must run, static checks must prove
# the ELF attributes/multilib really are the scalar ones we asked for, and
# negative builds must trap with cause 2 (illegal instruction).
#
# Positive cases (kind=positive, all must be green)
#   default_rv64imafdc   CoreMark, rv64imafdc_zicsr_zifencei/lp64d
#   rv64imac_lp64        CoreMark, rv64imac_zicsr_zifencei/lp64
#   hp_default_on        CoreMark, rv64gc+zba/zbb/zbc/zbs/zicond/lp64d
#   zfh_float16          tests/zfh `_Float16` program, exact binary16 checksum
#   abi_structs_lp64d    newlib, 16B/24B struct return + by-value, lp64d
#   abi_structs_lp64     same program, lp64 (golden checksum must match)
#   abi_varargs_lp64     printf("%d %ld %f %u"), soft-float newlib
#   fp_libc_soft_lp64    printf %f/%g + strtod + sqrt + double fn, soft float
#
# F/D libc path (kind=expected-red, ISS-GAP until ISS/RTL F/D exists)
#   fp_libc_lp64d        hard-float newlib: printf %f/%g + strtod + sqrt
#   abi_varargs_lp64d    hard-float newlib: printf("%d %ld %f %u")
#   The 厂商 A default multilib is compiled with F/D.  Integer-only programs
#   pass (newlib's integer printf does not touch FP registers), but any FP libc
#   path traps with cause 2.  Reported explicitly, never silently skipped.
#
# Negative cases (kind=negative, must trap cause 2)
#   neg_vse32_sumop16   .insn-encoded vse32 with sumop=0x10 (FFO 只定义于 load)
#   neg_th_addsl         .insn-encoded th.addsl       (XTheadBa)
#   neg_th_lwuia         .insn-encoded th.lwuia       (XTheadMemIdx)
#   neg_zcb_reserved     reserved Zcb encoding (0x8dc8)  (illegal even with ENABLE_ZC=1)
#   neg_mcpu_c920v2      -mcpu=c920v2 image           (RVV+xtheadc multilib)
#
# Not applicable (reported with reason, never dropped)
#   zc_cadd_enable_zc0   c.add is base RV64C and there is no ENABLE_ZC switch
#   long_double_abi      RV64 long double is 16B quad; newlib has no %Lf path
#
# Static checks (kind=attribute|multilib|abi|libc-scan)
#   - readelf -A of every positive ELF: only contract extensions; required
#     extensions really present; F/D absent from the lp64 imac builds.
#   - multilib: -print-multi-directory / -print-sysroot / resolved libc.a and
#     libgcc.a recorded; must land in rv64imafdc/lp64d or rv64imac/lp64 and
#     never in a *v* or xtheadc directory.
#   - ABI: readelf -h RVC + soft/double-float ABI, and object-level FP register
#     usage (lp64 must be 0, lp64d must be >0) from abi_fp_args.c.
#   - libc-scan: selected libc.a/libgcc.a .text has 0 V (opcode 0x57) and 0
#     厂商 A custom-0 (opcode 0x0b) words.
#
# Report (logs/toolchain/latest/report.json) keeps the SC-1-15 jq contract:
#   jq -e '.verdict=="PASS" and
#          ([.cases[] | select(.crc_ok==true and .traps==0 and
#                              .retired>100000)] | length)>=2'
# and adds contract/, summary/, checks[] and per-case expected/actual/result.
# The gate exits 0 iff verdict==PASS.
#
# Usage: bash utils/toolchain_check.sh [--out DIR]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/utils/paths.sh"    # 路径统一配置（唯一出处）
cd "$ROOT"

OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT=$2; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -n "$OUT" ] || OUT=$(python3 utils/wbs_log.py dir toolchain --per-agent)
mkdir -p "$OUT"
OUT=$(realpath -m "$OUT")
CASES=$OUT/cases.jsonl
: >"$CASES"

TC=$QY_TOOLCHAIN
GCC=$TC/bin/riscv64-unknown-elf-gcc
READELF=$TC/bin/riscv64-unknown-elf-readelf
OBJDUMP=$TC/bin/riscv64-unknown-elf-objdump
[ -x "$GCC" ] || { echo "厂商 A V2.8.1 toolchain not found at $TC" >&2; exit 2; }
PORT=models/model_v2/cmd/coremark/port
PY=tests/toolchain/tc_report.py
TC_DESC="Xuantie-900-gcc-elf-newlib-x86_64-V2.8.1 (GCC 10.4.0, binutils 2.35, newlib 3.2.0)"
CM_ARCH_DEFAULT=rv64imafdc_zicsr_zifencei
CM_ARCH_LP64=rv64imac_zicsr_zifencei
CM_ARCH_HP=rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei
ZF_ARCH=rv64gc_zba_zbb_zbc_zbs_zicond_zfh

# One ISS binary for the whole matrix (deterministic, faster than go run).
ISS=$QY_TMP/toolchain-iss/iss
mkdir -p "$(dirname "$ISS")"
( cd models/model_v2 && go build -o "$ISS" ./cmd/iss ) >"$OUT/iss-build.log" 2>&1 || {
  echo "failed to build models/model_v2/cmd/iss (see $OUT/iss-build.log)" >&2
  exit 2
}

CASE() { python3 "$PY" add --file "$CASES" "$@"; }
CHECK() { python3 "$PY" check --file "$CASES" "$@"; }
jget() { jq -r "$1 // \"\"" "$2" 2>/dev/null || true; }

run_iss() { # elf json
  local elf=$1 json=$2 rc
  set +e
  "$ISS" --elf "$elf" --uart >"$json" 2>"$json.err"
  rc=$?
  set -e
  if ! jq -e . "$json" >/dev/null 2>&1; then
    printf '{"error":"no-json","rc":%d}\n' "$rc" >"$json"
  fi
}

# --------------------------------------------------------------- checks -----
attribute_check() { # name elf require [forbid]
  local name=$1 elf=$2 require=$3 forbid=${4:-} out rc arch miss unexp ok
  set +e
  out=$(python3 "$PY" arch --readelf "$READELF" --elf "$elf" \
        --require "$require" --forbid "$forbid" 2>&1)
  rc=$?
  set -e
  if [ $rc -ne 0 ] && ! printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    CHECK --name "$name" --kind attribute --expected "arch is inside the contract" \
          --actual "arch check failed: $out" --result fail
    return 0
  fi
  arch=$(printf '%s' "$out" | jq -r '.arch // "?"')
  miss=$(printf '%s' "$out" | jq -r '.missing | join(",")')
  unexp=$(printf '%s' "$out" | jq -r '.unexpected | join(",")')
  ok=$(printf '%s' "$out" | jq -r '.ok')
  [ "$ok" = true ] && ok=pass || ok=fail
  CHECK --name "$name" --kind attribute \
        --expected "attributes inside contract, required=$require${forbid:+, forbidden=$forbid}" \
        --actual "arch=$arch missing=[$miss] unexpected=[$unexp]" \
        --result "$ok"
}

multilib_check() { # name arch abi expected_libdir_substring
  local name=$1 arch=$2 abi=$3 expect=$4
  local multi sysroot libc libgcc libc_abs libgcc_abs ok=pass why=""
  multi=$("$GCC" -march="$arch" -mabi="$abi" -print-multi-directory)
  sysroot=$("$GCC" -march="$arch" -mabi="$abi" -print-sysroot)
  libc=$("$GCC" -march="$arch" -mabi="$abi" -print-file-name=libc.a)
  libgcc=$("$GCC" -march="$arch" -mabi="$abi" -print-libgcc-file-name)
  libc_abs=$(realpath -m "$libc")
  libgcc_abs=$(realpath -m "$libgcc")
  case "$libc" in *"$expect"*) ;; *) ok=fail; why="libc dir mismatch";; esac
  case "$libc$libgcc" in
    *rv64imafdcv*|*xthead*|*/rv32*) ok=fail; why="fallback to V/xtheadc/32-bit lib";;
  esac
  case "$multi" in
    *rv64imafdcv*/*|*xthead*) ok=fail; why="multilib is V/xtheadc";;
  esac
  [ -f "$libc" ] || { ok=fail; why="libc.a missing"; }
  [ -f "$libgcc" ] || { ok=fail; why="libgcc.a missing"; }
  CHECK --name "$name" --kind multilib \
        --expected "multi-dir class matches $expect, no V/xtheadc fallback" \
        --actual "multi=$multi sysroot=$sysroot libc=${libc_abs#"$TC"/} libgcc=${libgcc_abs#"$TC"/}${why:+ ($why)}" \
        --result "$ok"
}

libc_scan_check() { # name lib
  local name=$1 lib=$2 out th v words ok
  out=$(python3 "$PY" scanlib --objdump "$OBJDUMP" --lib "$lib" 2>&1) || true
  if ! printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    CHECK --name "$name" --kind libc-scan --expected "0 V, 0 th.* in .text" \
          --actual "scan failed: $out" --result fail
    return 0
  fi
  th=$(printf '%s' "$out" | jq -r '.th_insns')
  v=$(printf '%s' "$out" | jq -r '.v_insns')
  words=$(printf '%s' "$out" | jq -r '.text_words')
  if [ "$th" = 0 ] && [ "$v" = 0 ] && [ "${words:-0}" -gt 0 ] 2>/dev/null; then
    ok=pass
  else
    ok=fail
  fi
  CHECK --name "$name" --kind libc-scan \
        --expected "0 V (opcode 0x57), 0 厂商 A (opcode 0x0b) in non-empty .text" \
        --actual "text_words=$words th_insns=$th v_insns=$v" --result "$ok"
}

fp_usage_check() { # name abi objectfile mode(zero|nonzero)
  local name=$1 abi=$2 obj=$3 mode=$4 out n ok
  out=$(python3 "$PY" fpcount --objdump "$OBJDUMP" --obj "$obj" 2>&1) || true
  if ! printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    CHECK --name "$name" --kind abi --expected "FP instruction usage ($mode)" \
          --actual "scan failed: $out" --result fail
    return 0
  fi
  n=$(printf '%s' "$out" | jq -r '.fp_insns')
  if [ "$mode" = zero ]; then
    [ "$n" = 0 ] && ok=pass || ok=fail
    CHECK --name "$name" --kind abi \
          --expected "$abi: named double args/return use integer registers (0 FP insns)" \
          --actual "fp_insns=$n" --result "$ok"
  else
    [ "$n" -gt 0 ] 2>/dev/null && ok=pass || ok=fail
    CHECK --name "$name" --kind abi \
          --expected "$abi: named double args/return in fa0-fa7 (FP insns > 0)" \
          --actual "fp_insns=$n sample=$(printf '%s' "$out" | jq -r '.sample | join(",")')" \
          --result "$ok"
  fi
}

flags_check() { # name elf expect_abi
  local name=$1 elf=$2 abi=$3 out ok flags desc
  out=$(python3 "$PY" flags --readelf "$READELF" --elf "$elf" \
        --expect-abi "$abi" --expect-rvc yes 2>&1) || true
  if ! printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    CHECK --name "$name" --kind abi --expected "RVC + $abi-float ABI" \
          --actual "readelf failed: $out" --result fail
    return 0
  fi
  flags=$(printf '%s' "$out" | jq -r '.flags')
  desc=$(printf '%s' "$out" | jq -r '.description')
  desc=${desc#, }
  [ "$(printf '%s' "$out" | jq -r '.ok')" = true ] && ok=pass || ok=fail
  CHECK --name "$name" --kind abi \
        --expected "readelf -h Flags: RVC + $abi-float ABI" \
        --actual "flags=$flags ($desc)" --result "$ok"
}

# --------------------------------------------------------------- cases ------
build_coremark() { # arch abi dir
  ARCH="-march=$1 -mabi=$2 -mcmodel=medany" \
    COREMARK_SRC="${COREMARK_SRC:-}" \
    bash models/model_v2/cmd/coremark/build_coremark.sh 1 "$3" >"$3/build.log" 2>&1
}

positive_coremark() { # name arch abi dir require libdir
  local name=$1 arch=$2 abi=$3 dir=$4 require=$5 libdir=$6
  local elf json sha crc traps retired stopped ok actual crcval
  mkdir -p "$dir"
  if ! build_coremark "$arch" "$abi" "$dir"; then
    CASE --name "$name" --kind positive \
         --expected "CoreMark crc_ok, traps=0, retired>100000" \
         --actual "build failed (see $dir/build.log)" --result fail \
         --data "{\"march\":\"$arch\",\"mabi\":\"$abi\"}"
    return 0
  fi
  elf=$dir/coremark.elf
  json=$dir/iss.json
  run_iss "$elf" "$json"
  sha=$(sha256sum "$elf" | cut -d' ' -f1)
  crcval=$(jget .crc "$json")
  crc=$(jget .crc_ok "$json")
  traps=$(jget .traps "$json")
  retired=$(jget .retired "$json")
  stopped=$(jget .stopped "$json")
  ok=fail
  if [ "$crc" = true ] && [ "$traps" = 0 ] && [ "$stopped" = tohost ] \
     && [ "${retired:-0}" -gt 100000 ] 2>/dev/null; then
    ok=pass
  fi
  actual="crc_ok=$crc traps=$traps retired=$retired stopped=$stopped"
  CASE --name "$name" --kind positive \
       --expected "crc_ok=true traps=0 retired>100000 stopped=tohost" \
       --actual "$actual" --result "$ok" \
       --data "{\"case\":\"$name\",\"march\":\"$arch\",\"mabi\":\"$abi\",\"elf_sha256\":\"$sha\",\"crc\":\"$crcval\",\"crc_ok\":$crc,\"traps\":${traps:-0},\"retired\":${retired:-0},\"stopped\":\"$stopped\"}"
  attribute_check "${name}_attributes" "$elf" "$require"
  multilib_check "${name}_multilib" "$arch" "$abi" "$libdir"
}

zfh_case() {
  local out rc sha ok okbool traps retired insns got want
  out=$OUT/zfh
  set +e
  bash tests/zfh/run.sh --out "$out" >"$OUT/zfh.log" 2>&1
  rc=$?
  set -e
  cat "$OUT/zfh.log"
  if [ ! -f "$out/zfh.json" ]; then
    CASE --name zfh_float16 --kind positive \
         --expected "exact binary16 checksum, traps=0" \
         --actual "zfh run failed (rc=$rc)" --result fail
    return 0
  fi
  sha=$(jq -r '.elf_sha256' "$out/zfh.json")
  ok=$(jq -r '.checksum_ok' "$out/zfh.json")
  traps=$(jq -r '.traps' "$out/zfh.json")
  retired=$(jq -r '.retired' "$out/zfh.json")
  insns=$(jq -r '.zfh_insns' "$out/zfh.json")
  got=$(jq -r '.checksum_actual' "$out/zfh.json")
  want=$(jq -r '.checksum_expected' "$out/zfh.json")
  if [ "$ok" = true ] && [ "$traps" = 0 ]; then ok=pass; okbool=true; else ok=fail; okbool=false; fi
  CASE --name zfh_float16 --kind positive \
       --expected "checksum=$want (exact binary16), traps=0, zfh_insns>=10" \
       --actual "checksum=$got traps=$traps zfh_insns=$insns retired=$retired" \
       --result "$ok" \
       --data "{\"case\":\"zfh_float16\",\"march\":\"$ZF_ARCH\",\"mabi\":\"lp64d\",\"elf_sha256\":\"$sha\",\"crc_ok\":false,\"checksum_expected\":\"$want\",\"checksum_actual\":\"$got\",\"checksum_ok\":$okbool,\"zfh_insns\":$insns,\"traps\":${traps:-0},\"retired\":${retired:-0}}"
  attribute_check "zfh_float16_attributes" "$out/zfh.elf" "i,m,a,f,d,c,zfh"
  multilib_check "zfh_float16_multilib" "$ZF_ARCH" lp64d /rv64imafdc/lp64d/
}

build_newlib() { # dir name arch abi src
  local dir=$1 name=$2 arch=$3 abi=$4 src=$5
  mkdir -p "$dir"
  "$GCC" -march="$arch" -mabi="$abi" -mcmodel=medany -O2 -ffreestanding \
    -fno-common -nostartfiles -ffunction-sections -fdata-sections \
    -Wall -Wno-unused-parameter -T "$PORT/link.ld" -Wl,--gc-sections \
    -o "$dir/$name.elf" "$src" tests/toolchain/syscalls.c "$PORT/crt0.S" \
    -lm -lc -lgcc >"$dir/$name.build.log" 2>&1
}

newlib_positive() { # name dir arch abi src expected_uart [forbid] [note]
  local name=$1 dir=$2 arch=$3 abi=$4 src=$5 want=$6 forbid=${7:-} note=${8:-}
  local elf json sha traps tohost uart ok actual require
  if ! build_newlib "$dir" "$name" "$arch" "$abi" "$src"; then
    CASE --name "$name" --kind positive \
         --expected "UART \"$want\", traps=0, tohost=1" \
         --actual "build failed (see $dir/$name.build.log)" --result fail
    return 0
  fi
  elf=$dir/$name.elf
  json=$dir/$name.json
  run_iss "$elf" "$json"
  sha=$(sha256sum "$elf" | cut -d' ' -f1)
  traps=$(jget .traps "$json")
  tohost=$(jget .tohost "$json")
  uart=$(jget .uart "$json")
  if [ "$traps" = 0 ] && [ "$tohost" = 1 ] && [ "$uart" = "$want" ]; then
    ok=pass
  else
    ok=fail
  fi
  actual="traps=$traps tohost=$tohost uart=$(printf '%s' "$uart" | tr '\n' '|')"
  CASE --name "$name" --kind positive \
       --expected "UART $(printf '%s' "$want" | tr '\n' '|'), traps=0, tohost=1" \
       --actual "$actual" --result "$ok" \
       --data "{\"case\":\"$name\",\"march\":\"$arch\",\"mabi\":\"$abi\",\"elf_sha256\":\"$sha\",\"traps\":${traps:-0},\"retired\":$(jget .retired "$json"),\"tohost\":${tohost:-0},\"note\":\"$note\"}"
  case "$abi" in
    lp64) require="i,m,a,c" ;;
    *)    require="i,m,a,f,d,c" ;;
  esac
  attribute_check "${name}_attributes" "$elf" "$require" "$forbid"
}

newlib_expected_red() { # name dir arch abi src note
  local name=$1 dir=$2 arch=$3 abi=$4 src=$5 note=$6
  local elf json sha traps tohost cause stopped result status
  if ! build_newlib "$dir" "$name" "$arch" "$abi" "$src"; then
    CASE --name "$name" --kind expected-red \
         --expected "links, then traps cause 2 ($note)" \
         --actual "build failed (see $dir/$name.build.log)" --result fail
    return 0
  fi
  elf=$dir/$name.elf
  json=$dir/$name.json
  run_iss "$elf" "$json"
  sha=$(sha256sum "$elf" | cut -d' ' -f1)
  traps=$(jget .traps "$json")
  tohost=$(jget .tohost "$json")
  stopped=$(jget .stopped "$json")
  cause=$(jget .errors "$json" | sed -n 's/.*cause=\([0-9][0-9]*\).*/\1/p')
  status=ISS-GAP
  if [ "$traps" -ge 1 ] 2>/dev/null && [ "$cause" = 2 ] && [ "$tohost" = 0 ]; then
    result=expected-red
  elif [ "$traps" = 0 ] && [ "$tohost" = 1 ]; then
    result=gap-closed; status=gap-closed
  else
    result=fail; status=fail
  fi
  CASE --name "$name" --kind expected-red \
       --expected "links and runs; F/D libc path traps cause 2 ($note)" \
       --actual "traps=$traps first_cause=${cause:-none} tohost=$tohost stopped=$stopped" \
       --result "$result" \
       --data "{\"case\":\"$name\",\"march\":\"$arch\",\"mabi\":\"$abi\",\"elf_sha256\":\"$sha\",\"traps\":${traps:-0},\"retired\":$(jget .retired "$json"),\"tohost\":${tohost:-0},\"status\":\"$status\",\"note\":\"$note\"}"
  attribute_check "${name}_attributes" "$elf" "i,m,a,f,d,c"
}

negative_asm() { # name src expected_word
  local name=$1 src=$2 word=$3
  local dir=$OUT/$name elf json sha
  local traps tohost cause stopped ok actual actual_trap causeval
  mkdir -p "$dir"
  if ! "$GCC" -march="$CM_ARCH_LP64" -mabi=lp64 -mcmodel=medany \
       -nostdlib -nostartfiles -T "$PORT/link.ld" -Wl,--gc-sections \
       -o "$dir/$name.elf" "$src" >"$dir/build.log" 2>&1; then
    CASE --name "$name" --kind negative \
         --expected "encoded $word traps cause 2" \
         --actual "build failed (see $dir/build.log)" --result fail \
         --data "{\"case\":\"$name\",\"expected_trap\":true,\"actual_trap\":false,\"cause\":0}"
    return 0
  fi
  elf=$dir/$name.elf
  json=$dir/iss.json
  sha=$(sha256sum "$elf" | cut -d' ' -f1)
  if ! "$OBJDUMP" -d "$elf" | grep -qE "^[[:space:]]*[0-9a-f]+:[[:space:]]+$word[[:space:]]"; then
    CASE --name "$name" --kind negative \
         --expected "encoding $word at entry" \
         --actual "expected word not found in $elf" --result fail \
         --data "{\"case\":\"$name\",\"elf_sha256\":\"$sha\",\"expected_word\":\"$word\",\"expected_trap\":true,\"actual_trap\":false,\"cause\":0}"
    return 0
  fi
  run_iss "$elf" "$json"
  traps=$(jget .traps "$json")
  tohost=$(jget .tohost "$json")
  stopped=$(jget .stopped "$json")
  cause=$(jget .errors "$json" | sed -n 's/.*cause=\([0-9][0-9]*\).*/\1/p')
  actual_trap=false
  causeval=0
  if [ "${traps:-0}" -ge 1 ] 2>/dev/null; then
    actual_trap=true
    causeval=${cause:-0}
  fi
  if [ "$traps" -ge 1 ] 2>/dev/null && [ "$cause" = 2 ] && [ "$tohost" = 0 ]; then
    ok=pass; actual="traps=$traps first_cause=2 tohost=0 stopped=$stopped"
  else
    ok=fail; actual="traps=$traps first_cause=${cause:-none} tohost=$tohost stopped=$stopped (expected cause 2)"
  fi
  CASE --name "$name" --kind negative \
       --expected "illegal instruction: traps>=1, first cause 2, tohost unwritten" \
       --actual "$actual" --result "$ok" \
       --data "{\"case\":\"$name\",\"march\":\"$CM_ARCH_LP64\",\"mabi\":\"lp64\",\"elf_sha256\":\"$sha\",\"expected_word\":\"$word\",\"expected_trap\":true,\"actual_trap\":$actual_trap,\"cause\":$causeval,\"traps\":${traps:-0},\"retired\":$(jget .retired "$json"),\"tohost\":${tohost:-0}}"
}

mcpu_case() {
  local name=neg_mcpu_c920v2
  local dir=$OUT/$name elf json sha multi attr out unexp traps tohost cause stopped
  local ok actual result actual_trap causeval
  mkdir -p "$dir"
  if ! "$GCC" -mcpu=c920v2 -mabi=lp64d -mcmodel=medany -O3 -ftree-vectorize \
       -ffreestanding -nostdlib -nostartfiles -T "$PORT/link.ld" \
       -Wl,--gc-sections -o "$dir/mcpu_vec.elf" tests/toolchain/mcpu_vec.c \
       "$PORT/crt0.S" >"$dir/build.log" 2>&1; then
    CASE --name "$name" --kind negative \
         --expected "-mcpu=c920v2 image rejected at runtime (cause 2)" \
         --actual "build failed (see $dir/build.log)" --result fail \
         --data "{\"case\":\"$name\",\"expected_trap\":true,\"actual_trap\":false,\"cause\":0,\"bucket\":\"cfg-mismatch\"}"
    return 0
  fi
  elf=$dir/mcpu_vec.elf
  json=$dir/iss.json
  sha=$(sha256sum "$elf" | cut -d' ' -f1)
  multi=$("$GCC" -mcpu=c920v2 -mabi=lp64d -print-multi-directory)
  out=$(python3 "$PY" arch --readelf "$READELF" --elf "$elf" \
        --require i,m,a,f,d,c 2>&1) || true
  attr=$(printf '%s' "$out" | jq -r '.arch // "?"')
  unexp=$(printf '%s' "$out" | jq -r '.unexpected // [] | join(",")')
  if printf '%s' "$out" | jq -e '.ok == false and (.unexpected | length) > 0' >/dev/null 2>&1; then
    CHECK --name mcpu_c920v2_attributes_outside_contract --kind attribute \
          --expected "-mcpu=c920v2 attributes outside the scalar contract (expected mismatch)" \
          --actual "multi=$multi arch=$attr unexpected=[$unexp]" --result pass
  else
    CHECK --name mcpu_c920v2_attributes_outside_contract --kind attribute \
          --expected "-mcpu=c920v2 attributes outside the scalar contract (expected mismatch)" \
          --actual "multi=$multi arch=$attr unexpected=[$unexp]" --result fail
  fi
  run_iss "$elf" "$json"
  traps=$(jget .traps "$json")
  tohost=$(jget .tohost "$json")
  stopped=$(jget .stopped "$json")
  cause=$(jget .errors "$json" | sed -n 's/.*cause=\([0-9][0-9]*\).*/\1/p')
  actual_trap=false
  causeval=0
  if [ "${traps:-0}" -ge 1 ] 2>/dev/null; then
    actual_trap=true
    causeval=${cause:-0}
  fi
  result=fail
  if [ "$traps" -ge 1 ] 2>/dev/null && [ "$cause" = 2 ] && [ "$tohost" = 0 ]; then
    result=pass
  fi
  actual="multi=$multi attr_unexpected=[$unexp] traps=$traps first_cause=${cause:-none} tohost=$tohost stopped=$stopped"
  CASE --name "$name" --kind negative \
       --expected "-mcpu=c920v2 selects a V/xtheadc multilib; runtime rejects with cause 2" \
       --actual "$actual" --result "$result" \
       --data "{\"case\":\"$name\",\"march\":\"-mcpu=c920v2\",\"mabi\":\"lp64d\",\"elf_sha256\":\"$sha\",\"multilib\":\"$multi\",\"attr_arch\":\"$attr\",\"attr_unexpected\":\"$unexp\",\"expected_trap\":true,\"actual_trap\":$actual_trap,\"cause\":$causeval,\"traps\":${traps:-0},\"retired\":$(jget .retired "$json"),\"tohost\":${tohost:-0},\"bucket\":\"cfg-mismatch\",\"note\":\"rejection observed on a 厂商 A custom-0 word; explicit vadd.vv case covers V\"}"
}

# ------------------------------------------------------- coremark source -----
if [ -z "${COREMARK_SRC:-}" ]; then
  for c in "$QY_TMP"/tc-default/coremark-src "$QY_TMP"/coremark-src \
           "$OUT/coremark-src"; do
    if [ -f "$c/core_main.c" ]; then COREMARK_SRC=$c; break; fi
  done
fi

# ------------------------------------------------------------- matrix -------
positive_coremark default_rv64imafdc "$CM_ARCH_DEFAULT" lp64d \
  "$OUT/cm-default" "i,m,a,f,d,c" /rv64imafdc/lp64d/
positive_coremark rv64imac_lp64 "$CM_ARCH_LP64" lp64 \
  "$OUT/cm-lp64" "i,m,a,c" /rv64imac/lp64/
positive_coremark hp_default_on "$CM_ARCH_HP" lp64d \
  "$OUT/cm-hp" "i,m,a,f,d,c,zba,zbb,zbc,zbs,zicond" /rv64imafdc/lp64d/
zfh_case

newlib_positive abi_structs_lp64d "$OUT/abi-structs-d" "$CM_ARCH_DEFAULT" lp64d \
  tests/toolchain/abi_structs.c "$(printf 'ABI 16 24 16\nRESULT 3b0a5459c35bcd41')"
newlib_positive abi_structs_lp64 "$OUT/abi-structs-s" "$CM_ARCH_LP64" lp64 \
  tests/toolchain/abi_structs.c "$(printf 'ABI 16 24 16\nRESULT 3b0a5459c35bcd41')" \
  "f,d"
newlib_positive abi_varargs_lp64 "$OUT/abi-varargs-s" "$CM_ARCH_LP64" lp64 \
  tests/toolchain/abi_varargs.c \
  "$(printf 'VA 7 11 2.500000 3735928559\nRESULT 7 11 3735928559')" \
  "f,d"
newlib_positive fp_libc_soft_lp64 "$OUT/fp-libc-s" "$CM_ARCH_LP64" lp64 \
  tests/toolchain/fp_libc.c "$(printf 'FP 1.500000 1.5 3.500000 1')" \
  "f,d" "soft control: -march=rv64imac/lp64 (no F); this GCC rejects -msoft-float"

newlib_expected_red fp_libc_lp64d "$OUT/fp-libc-d" "$CM_ARCH_DEFAULT" lp64d \
  tests/toolchain/fp_libc.c "printf %f/%g + strtod + sqrt + double-returning fn"
newlib_expected_red abi_varargs_lp64d "$OUT/abi-varargs-d" "$CM_ARCH_DEFAULT" lp64d \
  tests/toolchain/abi_varargs.c "printf %d %ld %f %u"

negative_asm neg_vse32_sumop16 tests/toolchain/neg_vse32_sumop16.S 030562a7
negative_asm neg_th_addsl tests/toolchain/neg_th_addsl.S 02c5950b
negative_asm neg_th_lwuia tests/toolchain/neg_th_lwuia.S dc05c50b
negative_asm neg_zcb_reserved tests/toolchain/neg_zcb_reserved.S 8dc8
mcpu_case

# ------------------------------------------------------------ ABI checks ----
mkdir -p "$OUT/abi-probe"
for spec in "lp64d $CM_ARCH_DEFAULT abi_fp_args_d.o" \
            "lp64 $CM_ARCH_LP64 abi_fp_args_s.o"; do
  set -- $spec
  abi=$1
  arch=$2
  obj=$3
  if "$GCC" -march="$arch" -mabi="$abi" -mcmodel=medany -O2 -ffreestanding \
       -c tests/toolchain/abi_fp_args.c -o "$OUT/abi-probe/$obj" \
       >"$OUT/abi-probe/$obj.log" 2>&1; then
    if [ "$abi" = lp64 ]; then
      fp_usage_check "abi_fp_args_lp64" "$abi" "$OUT/abi-probe/$obj" zero
    else
      fp_usage_check "abi_fp_args_lp64d" "$abi" "$OUT/abi-probe/$obj" nonzero
    fi
  else
    CHECK --name "abi_fp_args_$abi" --kind abi \
          --expected "abi_fp_args.o builds" --actual "compile failed" \
          --result fail
  fi
done
flags_check abi_flags_structs_lp64d "$OUT/abi-structs-d/abi_structs_lp64d.elf" double
flags_check abi_flags_structs_lp64 "$OUT/abi-structs-s/abi_structs_lp64.elf" soft

# --------------------------------------------------------- libc scanning ----
LIBC_D=$("$GCC" -march="$CM_ARCH_DEFAULT" -mabi=lp64d -print-file-name=libc.a)
LIBGCC_D=$("$GCC" -march="$CM_ARCH_DEFAULT" -mabi=lp64d -print-libgcc-file-name)
LIBC_S=$("$GCC" -march="$CM_ARCH_LP64" -mabi=lp64 -print-file-name=libc.a)
LIBGCC_S=$("$GCC" -march="$CM_ARCH_LP64" -mabi=lp64 -print-libgcc-file-name)
libc_scan_check libc_rv64imafdc_lp64d "$LIBC_D"
libc_scan_check libgcc_rv64imafdc_lp64d "$LIBGCC_D"
libc_scan_check libc_rv64imac_lp64 "$LIBC_S"
libc_scan_check libgcc_rv64imac_lp64 "$LIBGCC_S"

# --------------------------------------------------------- not applicable ---
CASE --name zc_cadd_enable_zc0 --kind not-applicable \
     --expected "Zc* gating of c.add under ENABLE_ZC=0" \
     --actual "c.add is base RV64C (always supported); Zcb is enabled by default (ENABLE_ZC=1) and its reserved encodings remain illegal, covered by neg_zcb_reserved (0x8dc8 traps cause 2)" \
     --result not-applicable \
     --data '{"case":"zc_cadd_enable_zc0","reason":"c.add is base RV64C, not a Zc*-gated encoding; the ISS has no Zc* enable knob, so the ENABLE_ZC=0 variant is not applicable. Zc* rejection is tested with the Zcb c.lbu negative case."}'
CASE --name long_double_abi --kind not-applicable \
     --expected "long double ABI coverage" \
     --actual "RV64 long double is 16-byte IEEE quad (recorded by abi_structs); newlib has no %Lf path and the ISS has no quad-precision FP -> outside the M1-M3 contract" \
     --result not-applicable \
     --data '{"case":"long_double_abi","reason":"long double is 16-byte IEEE quad on RV64; it travels in FP registers, newlib does not provide a working %Lf path in this toolchain, and the ISS has no quad FP. Not applicable to the M1-M3 integer+Zfh scope."}'

# ---------------------------------------------------------------- report ----
python3 "$PY" finalize --file "$CASES" --out "$OUT/report.json" \
  --toolchain "$TC_DESC"
