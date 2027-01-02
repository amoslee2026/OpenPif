#!/bin/bash
# act_run.sh — RISC-V ISA compatibility gate for OPENPIF (pre-RTL).
#
# Builds the functional model, runs the self-checking ISA suites, classifies
# every failure into ISA-BUG / ISS-GAP / CFG-MISMATCH and refreshes
# logs/act/latest/summary.json.
#
#   ISA-BUG      wrong instruction/CSR/trap semantics — must be 0 to pass the gate
#   ISS-GAP      functionality the model does not implement yet (Sv39, PMP
#                enforcement, debug triggers, interrupts, ...); reported, not failed
#   CFG-MISMATCH test expects a configuration we intentionally do not claim
#
# Exit status: 0 iff there is no ISA-BUG (unsupported features are reported but
# do not fail the gate).  2 = harness/toolchain problem.
#
# Environment:
#   RISCV_TESTS      riscv-tests checkout (default: refs_tools copy)
#   RISCV_TOOLCHAIN  bin dir holding riscv64-unknown-elf-gcc
#   ACT_ELF_DIR      optional directory of ACT4-generated ELFs (adds suite act4)
#   ACT_OUT_DIR      where summary.json is written (default logs/act/latest
#                    for the main session; a subagent with WBS_LOG_SCOPE /
#                    WBS_LOG_ID gets logs/act/<scope>/<id>/).
#                    logs/act/latest is the main session's SC-1-04 evidence and
#                    must not be overwritten by ACT4 experiments; point this at
#                    logs/act/act4-sv39 for those.
#   ISS              prebuilt ISS binary to use instead of building one

set -uo pipefail

# 定位仓根：BASH_SOURCE[0] 在某些包装环境下会退化成 "bash"（此时 dirname 为 "."，
# 会静默把仓根算成父目录），故先验存在性再回退 $0。
SELF=${BASH_SOURCE[0]:-$0}
[ -f "$SELF" ] || SELF=$0
ROOT=$(cd "$(dirname "$SELF")/.." && pwd)
. "$ROOT/utils/paths.sh"    # 路径统一配置（唯一出处）
cd "$ROOT"                  # utils/wbs_log.py 输出 repo-relative 路径，统一在仓根解析
MODEL="$ROOT/models/model_v2"
if [ -n "${ACT_OUT_DIR:-}" ]; then
  OUT=$ACT_OUT_DIR
else
  OUT=$(python3 "$ROOT/utils/wbs_log.py" dir act --per-agent) || exit 2
fi
WORK="$ROOT/logs/act/work"

RISCV_TESTS="${RISCV_TESTS:-$QY_RISCV_TESTS}"
RISCV_TOOLCHAIN="${RISCV_TOOLCHAIN:-$QY_TOOLCHAIN/bin}"
ACT_ELF_DIR="${ACT_ELF_DIR:-$WORK/act-elfs}"

SUITES="rv64ui rv64um rv64ua rv64uc rv64uzba rv64uzbb rv64uzbc rv64uzbs rv64mi rv64si"

mkdir -p "$OUT" "$WORK" || exit 2

# 同一 OUT 只许一个回归进程：并发写 <out>/cases/*/result.json 与固定名
# summary.json.tmp 会互相 clobber，产出静默错数（2026-11-27 实测 225/21 假回归，I-333）。
LOCK="$OUT/.act.lock"
if ! ( set -o noclobber; printf '%s %s\n' "$$" "$(date +%s)" > "$LOCK" ) 2>/dev/null; then
  holder=$(cat "$LOCK" 2>/dev/null)
  if [ -n "$holder" ] && kill -0 "${holder%% *}" 2>/dev/null; then
    echo "[act] ERROR: $OUT 正被 pid ${holder%% *} 使用（同 OUT 并发会产出错数）；换一个 ACT_OUT_DIR" >&2
    exit 3
  fi
  mv -f "$LOCK" "$OUT/.act.stale.$(date +%s).$$" 2>/dev/null || true
  if ! ( set -o noclobber; printf '%s %s\n' "$$" "$(date +%s)" > "$LOCK" ) 2>/dev/null; then
    echo "[act] ERROR: $OUT 锁竞争失败；换一个 ACT_OUT_DIR" >&2
    exit 3
  fi
fi
trap 'mv -f "$LOCK" "$OUT/.act.done.$$" 2>/dev/null || true' EXIT

# ---------------------------------------------------------------- ISS binary
ISS_BIN="${ISS:-$WORK/iss}"
if [ -z "${ISS:-}" ]; then
  echo "[act] building ISS"
  if ! ( cd "$MODEL" && go build -o "$ISS_BIN" ./cmd/iss ); then
    echo "[act] ERROR: go build ./cmd/iss failed" >&2
    exit 2
  fi
fi
if [ ! -x "$ISS_BIN" ]; then
  echo "[act] ERROR: ISS binary not executable: $ISS_BIN" >&2
  exit 2
fi

# ------------------------------------------------------------- riscv-tests
GCC="$RISCV_TOOLCHAIN/riscv64-unknown-elf-gcc"
if [ ! -x "$GCC" ]; then
  GCC=$(command -v riscv64-unknown-elf-gcc || true)
fi
if [ -z "$GCC" ] || [ ! -x "$GCC" ]; then
  echo "[act] ERROR: riscv64-unknown-elf-gcc not found (set RISCV_TOOLCHAIN)" >&2
  exit 2
fi

if [ ! -d "$RISCV_TESTS/isa" ]; then
  echo "[act] ERROR: riscv-tests not found at $RISCV_TESTS (set RISCV_TESTS)" >&2
  exit 2
fi

need_build=0
targets=""
for s in $SUITES; do
  for f in "$RISCV_TESTS/isa/$s"/*.S; do
    [ -e "$f" ] || continue
    b=$(basename "$f" .S)
    targets="$targets $s-p-$b"
    [ -x "$RISCV_TESTS/isa/$s-p-$b" ] || need_build=1
  done
done

if [ "$need_build" -eq 1 ]; then
  echo "[act] building riscv-tests ELFs"
  jobs=$( (nproc 2>/dev/null || echo 4) )
  if ! make -C "$RISCV_TESTS/isa" XLEN=64 RISCV_PREFIX=riscv64-unknown-elf- \
        -k -j"$jobs" $targets >"$WORK/riscv_tests_build.log" 2>&1; then
    echo "[act] WARNING: some riscv-tests failed to build (see $WORK/riscv_tests_build.log)" >&2
  fi
  PATH="$RISCV_TOOLCHAIN:$PATH" make -C "$RISCV_TESTS/isa" XLEN=64 \
        RISCV_PREFIX=riscv64-unknown-elf- -k -j"$jobs" $targets \
        >>"$WORK/riscv_tests_build.log" 2>&1 || true
fi

# xPack GCC (>= 13) understands the Zbs immediate pseudo-instructions that the
# 厂商 A 10.4 binutils reject; rebuild those few tests with it if available.
XPACK="${XPACK_TOOLCHAIN:-$QY_XPACK_TOOLCHAIN}"
if [ -x "$XPACK/riscv64-unknown-elf-gcc" ] && [ ! -x "$RISCV_TESTS/isa/rv64uzbs-p-bseti" ]; then
  PATH="$XPACK:$PATH" make -C "$RISCV_TESTS/isa" XLEN=64 \
      RISCV_PREFIX=riscv64-unknown-elf- rv64uzbs-p-bseti \
      >>"$WORK/riscv_tests_build.log" 2>&1 || true
fi

# ------------------------------------------------------------------- run
approach="riscv-tests fallback"
if ls "$ACT_ELF_DIR"/*.elf >/dev/null 2>&1; then
  approach="ACT4 + riscv-tests"
fi

python3 - "$ISS_BIN" "$RISCV_TESTS" "$OUT" "$ACT_ELF_DIR" "$approach" "$SUITES" <<'PY'
import glob
import json
import os
import subprocess
import sys
import time

iss, rtests, outdir, act_dir, approach, suites = sys.argv[1:7]
suites = suites.split()

# Features the functional model does not implement.  Anything that fails for
# one of these reasons is reported as unsupported, not as an ISA bug.
GAPS = {
    "sv39": "Sv39 address translation is not modelled (satp is WARL storage only); "
            "MMU-dependent tests run with Bare translation and fault on virtual addresses",
    "pmp": "PMP CSRs are WARL storage only: no address matching or permission enforcement",
    "sdtrig": "Debug triggers (tselect/tdata1-3/tinfo/tcontrol mcontrol6) are not implemented",
    "interrupt": "mip/mie/mideleg are storage only: no interrupt delivery, no timer/PLIC",
    "fp": "F/D arithmetic, S/D loads-moves and S<->D conversions are not implemented; "
          "the full Zfh (binary16) instruction set is. Every unimplemented FP encoding "
          "traps with cause 2 (illegal instruction) and misa advertises IMA+C+S+U only",
    "counters": "mhpmevent3-31 and mhpmcounter3-31 are architecturally present in the ISS; "
                "selectors/counters 11-31 are hard-wired to zero (priv 1.12 allows this) and "
                "3-10 select the modelled events.  Not an ISA bug.",
}

# Test-name patterns that identify the missing feature.  Order matters.
PATTERNS = [
    ("sv39", ("sv39", "sv48", "sv57", "_sv", "sv_", "paging", "icache-alias", "dirty")),
    ("pmp", ("pmp",)),
    ("sdtrig", ("breakpoint", "trigger", "tdata", "tselect", "debug")),
    ("interrupt", ("interrupt", "mip", "mie", "wfi", "timer", "clint", "plic")),
]

# Individually reviewed exceptions (test name -> gap key + evidence).
REVIEWED = {
    "rv64si-p-dirty": ("sv39", "stores through a Sv39 mapping: needs PTE A/D handling"),
    "rv64si-p-icache-alias": ("sv39", "executes from a virtual address (fetch at 0x0 without translation)"),
    "rv64mi-p-breakpoint": ("sdtrig", "programs tdata1/tdata2 mcontrol6 and expects a breakpoint trap"),
}


def classify(name):
    low = name.lower()
    if name in REVIEWED:
        key, why = REVIEWED[name]
        return key, why
    for key, pats in PATTERNS:
        if any(p in low for p in pats):
            return key, GAPS[key]
    return None, None


def run_elf(path):
    try:
        p = subprocess.run([iss, "--elf", path, "--max-inst", "2000000"],
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           universal_newlines=True, timeout=120)
    except subprocess.TimeoutExpired:
        return {"timeout": True}
    lines = [l for l in p.stdout.splitlines() if l.strip()]
    if not lines:
        return {"no_output": True, "stderr": p.stderr[-400:]}
    try:
        return json.loads(lines[-1])
    except ValueError:
        return {"no_output": True, "raw": lines[-1][:200]}


def describe(j):
    return "tohost=%s stopped=%s traps=%s pc=%s err=%s" % (
        j.get("tohost"), j.get("stopped"), j.get("traps"), j.get("pc"),
        (j.get("errors") or "")[:160])


results = {}
failures = []
totals = {"total": 0, "match": 0, "fail": 0, "unsupported": 0,
          "buckets": {"isa_bug": 0, "iss_gap": 0, "cfg_mismatch": 0}}

for s in suites:
    files = sorted(f for f in glob.glob(os.path.join(rtests, "isa", s + "-p-*"))
                   if not f.endswith((".dump", ".hex", ".out")))
    entry = {"total": 0, "match": 0, "fail": 0, "unsupported": 0,
             "buckets": {"isa_bug": 0, "iss_gap": 0, "cfg_mismatch": 0},
             "failures": []}
    for f in files:
        name = os.path.basename(f)
        entry["total"] += 1
        j = run_elf(f)
        passed = bool(j.get("tohost_pass")) or (
            j.get("stopped") == "tohost" and j.get("tohost") == 1)
        if passed:
            entry["match"] += 1
            continue
        key, why = classify(name)
        if key:
            entry["unsupported"] += 1
            entry["buckets"]["iss_gap"] += 1
        else:
            entry["fail"] += 1
            entry["buckets"]["isa_bug"] += 1
            key, why = "isa_bug", "unexpected mismatch"
        rec = {"test": name, "bucket": "iss_gap" if key != "isa_bug" else "isa_bug",
               "feature": key, "reason": why, "evidence": describe(j)}
        entry["failures"].append(rec)
        failures.append(dict(rec, suite=s))
    results[s] = entry
    for k in ("total", "match", "fail", "unsupported"):
        totals[k] += entry[k]
    for k in totals["buckets"]:
        totals["buckets"][k] += entry["buckets"][k]

def newstat():
    return {"total": 0, "match": 0, "fail": 0, "unsupported": 0,
            "buckets": {"isa_bug": 0, "iss_gap": 0, "cfg_mismatch": 0}}


def addstat(dst, src):
    for k in ("total", "match", "fail", "unsupported"):
        dst[k] += src.get(k, 0)
    for b in dst["buckets"]:
        dst["buckets"][b] += src.get("buckets", {}).get(b, 0)


def aggregate(stats):
    out = newstat()
    for s in stats:
        addstat(out, s)
    return out


# Optional ACT4 ELFs generated by the UDB+Sail pipeline.  Per-test results and
# per-extension-prefix stats ("I-add-00.elf" -> prefix "I") feed the SC-1-04
# aggregates (rv64i_m, sv39_in_scope).
act_files = sorted(glob.glob(os.path.join(act_dir, "*.elf"))) if os.path.isdir(act_dir) else []
act_prefix = {}
sv39_stat = newstat()
sv39_stat["failures"] = []
if act_files:
    entry = newstat()
    entry["failures"] = []
    for f in act_files:
        name = os.path.basename(f)
        prefix = name.split("-")[0]
        st = act_prefix.setdefault(prefix, newstat())
        # ACT4 names a paging test <suite>_sv39_<coverpoint>... in lower case
        # (Sv_sv39_canonical_Smode-00.elf), so match the extension inside the
        # whole name instead of looking for "Sv39" in the file prefix.
        is_sv39 = "sv39" in name.lower()
        targets = [entry, st] + ([sv39_stat] if is_sv39 else [])
        for t in targets:
            t["total"] += 1
        j = run_elf(f)
        passed = bool(j.get("tohost_pass")) or (
            j.get("stopped") == "tohost" and j.get("tohost") == 1)
        if passed:
            for t in targets:
                t["match"] += 1
            continue
        key, why = classify(name)
        if key:
            bucket = "iss_gap"
        else:
            bucket = "isa_bug"
            key, why = "isa_bug", "unexpected mismatch"
        for t in targets:
            t["unsupported" if bucket == "iss_gap" else "fail"] += 1
            t["buckets"][bucket] += 1
        rec = {"test": name, "bucket": bucket, "feature": key,
               "reason": why, "evidence": describe(j)}
        entry["failures"].append(rec)
        if is_sv39:
            sv39_stat["failures"].append(rec)
        failures.append(dict(rec, suite="act4"))
    results["act4"] = entry
    addstat(totals, entry)

# SC-1-04: rv64i_m is ACT4's I+M set when ACT ELFs exist, otherwise the
# riscv-tests rv64ui + rv64um fallback.  sv39_in_scope is every ACT4 ELF whose
# name carries the Sv39 extension (Sv_sv39_*, Svade_sv39_*, PMP_Sv_sv39_*).
if act_files:
    results["rv64i_m"] = aggregate([act_prefix.get("I", {}), act_prefix.get("M", {})])
    sv39 = sv39_stat
else:
    results["rv64i_m"] = aggregate([results.get("rv64ui", {}), results.get("rv64um", {})])
    sv39 = newstat()
results["sv39_in_scope"] = sv39

notes = [
    "approach: %s" % approach,
    "ISS: %s" % iss,
    "sv39/MMU: no address translation, no PTE A/D update; Sv39 tests are reported as ISS-GAP. "
    "SC-1-04B (sv39_in_scope.match >= 41) is judged on the RTL MMU testbench "
    "(logs/mmu/latest/sv39.json, decision 16-02), not on this functional-model run",
    "pmp: %s" % GAPS["pmp"],
    "sdtrig: %s" % GAPS["sdtrig"],
    "interrupts: %s" % GAPS["interrupt"],
    "floating point: %s" % GAPS["fp"],
    "hpm counters: %s" % GAPS["counters"],
    "misaligned loads/stores are split byte-wise (mxstatus.MM=1, spec/ip/exceptions.md 2.7); "
    "misaligned AMO/LR/SC raise cause 6",
]
if any("act4" == k for k in results):
    notes.append("act4: ELFs generated by the ACT4 UDB+Sail pipeline (%d tests, %d of them "
                 "Sv39)" % (results["act4"]["total"], results["sv39_in_scope"]["total"]))
    act4_status = "act4-generated ELFs executed (%d tests, %d sv39)" % (
        results["act4"]["total"], results["sv39_in_scope"]["total"])
else:
    notes.append("act4: no ACT4-generated ELFs found in %s; this run is a riscv-tests "
                 "self-checking fallback, not an ACT4 run. Run utils/act_generate.sh "
                 "(UDB + Sail 0.16) to produce the ACT4 ELF set" % act_dir)
    act4_status = "not run (no ACT4 ELFs in %s)" % act_dir
if totals["buckets"]["cfg_mismatch"]:
    notes.append("cfg_mismatch: tests expecting a configuration this DUT does not claim")

# Integer-ISA aggregate over the distinct executed suites (rv64i_m is the I+M
# subset and is not added again, to avoid double counting).
INT_SUITES = ["rv64ui", "rv64um", "rv64ua", "rv64uc", "rv64uzba", "rv64uzbb",
              "rv64uzbc", "rv64uzbs"]
integer_isa = {"total": 0, "match": 0, "fail": 0, "isa_bug": 0}
for s in INT_SUITES:
    e = results.get(s, {})
    integer_isa["total"] += e.get("total", 0)
    integer_isa["match"] += e.get("match", 0)
    integer_isa["fail"] += e.get("fail", 0)
    integer_isa["isa_bug"] += e.get("buckets", {}).get("isa_bug", 0)

# Floating-point inventory of the ISS.  The model implements the half-precision
# (Zfh) instruction set only; every single/double encoding is rejected at decode
# time and raises an illegal-instruction trap, which is the correct behaviour for
# a hart that advertises no F/D in misa.
fp_coverage = {
    "summary": "Zfh (binary16) is implemented; F and D arithmetic is not. "
               "misa advertises no F/D, mstatus.FS is hardwired to 0, and every "
               "unimplemented FP encoding traps with cause 2 (illegal instruction), "
               "so none of these gaps is an ISA-BUG.",
    "subsets": {
        "F arithmetic (fadd.s/fsub.s/fmul.s/fdiv.s/fsqrt.s, FMA.S)":
            {"implemented": False, "behavior": "illegal instruction, cause 2"},
        "D arithmetic (fadd.d/fsub.d/fmul.d/fdiv.d/fsqrt.d, FMA.D)":
            {"implemented": False, "behavior": "illegal instruction, cause 2"},
        "Zfh arithmetic (fadd.h/fsub.h/fmul.h/fdiv.h/fsqrt.h, FMA.H)":
            {"implemented": True, "behavior": "exact binary16 semantics, all rounding modes, fflags NV/DZ/OF/UF/NX"},
        "H->S conversion (fcvt.s.h)": {"implemented": True, "behavior": "implemented"},
        "H->D conversion (fcvt.d.h)": {"implemented": True, "behavior": "implemented"},
        "S->H conversion (fcvt.h.s)": {"implemented": True, "behavior": "implemented"},
        "D->H conversion (fcvt.h.d)": {"implemented": True, "behavior": "implemented"},
        "S<->D conversion (fcvt.s.d / fcvt.d.s)":
            {"implemented": False, "behavior": "illegal instruction, cause 2"},
        "Moves: fmv.x.h / fmv.h.x": {"implemented": True, "behavior": "implemented (NaN-boxed)"},
        "Moves: fmv.x.w / fmv.w.x / fmv.x.d / fmv.d.x":
            {"implemented": False, "behavior": "illegal instruction, cause 2"},
        "Loads/stores: flh / fsh": {"implemented": True, "behavior": "implemented, 2-byte, NaN-boxed"},
        "Loads/stores: flw / fsw / fld / fsd":
            {"implemented": False, "behavior": "illegal instruction, cause 2"},
        "Compares/class/min/max/sign-inject in H":
            {"implemented": True, "behavior": "fle.h/flt.h/feq.h/fclass.h/fmin.h/fmax.h/fsgnj{,n,x}.h"},
        "Compares/class/min/max in S/D":
            {"implemented": False, "behavior": "illegal instruction, cause 2"},
        "CSRs fflags/frm/fcsr": {"implemented": True, "behavior": "implemented, fflags 5 bits"},
        "misa F/D bits, mstatus.FS": {"implemented": False, "behavior": "not advertised; FS is read-only 0"},
    },
}

def _sh(cmd):
    p = subprocess.run(cmd, shell=True, stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL, universal_newlines=True)
    return p.stdout.strip() if p.returncode == 0 else ""


# 冻结口径：证据挂到具体 RTL 树（HEAD + 指纹，算法见 utils/rtl_fingerprint.sh）。
# 本通道跑功能模型，指纹用于对照它拷红/对齐的是哪一版 RTL。
summary = {
    "generated_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    "date": time.strftime("%Y-%m-%d"),
    "git_head": _sh("git rev-parse HEAD"),
    "rtl_fingerprint": _sh("bash utils/rtl_fingerprint.sh"),
    "verdict": "PASS" if totals["buckets"]["isa_bug"] == 0 else "FAIL",
    "approach": approach,
    "act4_status": act4_status,
    "iss": iss,
    # SC-1-04 reads these two aggregates at the top level.
    "rv64i_m": results["rv64i_m"],
    "sv39_in_scope": results["sv39_in_scope"],
    "integer_isa": integer_isa,
    "sv39": {
        "total": results["sv39_in_scope"]["total"],
        "match": results["sv39_in_scope"]["match"],
        "status": "ISS-GAP on the functional model: satp is WARL storage, no address "
                  "translation and no PTE A/D update",
        "sc_1_04_threshold": {
            "sv39_in_scope_match_required": 41,
            "in_scope_total": results["sv39_in_scope"]["total"],
            "iss_match": results["sv39_in_scope"]["match"],
            "judged_by": "logs/mmu/latest/sv39.json (RTL MMU testbench, decision 16-02)",
            "met": False,
        },
    },
    "fp_coverage": fp_coverage,
    "suites": results,
    "totals": totals,
    "failures": failures,
    "notes": notes,
    "gate_pass": totals["buckets"]["isa_bug"] == 0,
}

os.makedirs(outdir, exist_ok=True)
tmp = os.path.join(outdir, "summary.json.tmp")
with open(tmp, "w") as fp:
    json.dump(summary, fp, indent=2, sort_keys=False)
    fp.write("\n")
os.replace(tmp, os.path.join(outdir, "summary.json"))

# Human-readable table.
print("%-10s %6s %6s %6s %8s %8s" % ("suite", "total", "match", "fail", "unsupp", "isa_bug"))
for s in list(suites) + ["rv64i_m", "sv39_in_scope", "act4"]:
    if s not in results:
        continue
    e = results[s]
    print("%-10s %6d %6d %6d %8d %8d" % (
        s, e["total"], e["match"], e["fail"], e["unsupported"],
        e["buckets"]["isa_bug"]))
print("")
print("gate_pass=%s isa_bug=%d iss_gap=%d cfg_mismatch=%d" % (
    summary["gate_pass"], totals["buckets"]["isa_bug"],
    totals["buckets"]["iss_gap"], totals["buckets"]["cfg_mismatch"]))
sys.exit(0 if summary["gate_pass"] else 1)
PY

rc=$?
if [ "$rc" -eq 0 ]; then
  echo "[act] gate PASS — summary: $OUT/summary.json"
else
  echo "[act] gate FAIL — see $OUT/summary.json" >&2
fi
exit "$rc"
