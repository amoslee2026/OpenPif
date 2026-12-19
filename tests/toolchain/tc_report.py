#!/usr/bin/env python3
"""Structured checks and report assembly for utils/toolchain_check.sh.

Subcommands
-----------
  arch     --readelf R --elf E --require i,m,a,f,d,c [--forbid f,d]
           Parse `readelf -A` Tag_RISCV_arch, expand it into extension names,
           and enforce the supported-ISA contract.
  flags    --readelf R --elf E --expect-abi soft|double [--expect-rvc yes|no]
           Parse `readelf -h` Flags: RVC / soft-float / double-float ABI.
  fpcount  --objdump O --obj F
           Count F/D-register instructions in an object file (objects keep
           .rodata out of the executable sections, so this is exact).
  scanlib  --objdump O --lib L
           Count V (opcode 0x57) and 厂商 A custom-0 (opcode 0x0b) words in
           the .text sections of a static library.
  add      --file JSONL --name N --kind K --expected E --actual A --result R
           [--data JSON]     Append one case record.
  check    --file JSONL --name N --kind K --expected E --actual A --result R
           Append one static-check record.
  finalize --file JSONL --out REPORT.json --toolchain DESC
           Merge records, apply the SC-1-15 contract and the matrix verdict,
           write the report, print the summary, exit 0 iff PASS.
"""
import argparse
import json
import re
import subprocess
import sys
import time

# ---------------------------------------------------------------- contract ---
SUPPORTED = [
    "rv64imafdc (I/M/A/F/D/C)",
    "Zba", "Zbb", "Zbc", "Zbs",
    "Zicond", "Zicbom", "Zicboz",
    "Zicsr", "Zifencei",
    "Zfh (binary16)",
]
SUPPORTED_MARCH = [
    "rv64imafdc_zicsr_zifencei",
    "rv64imac_zicsr_zifencei",
    "rv64gc_zba_zbb_zbc_zbs_zicond_zicsr_zifencei",
    "rv64gc_zba_zbb_zbc_zbs_zicond_zfh",
]
ABIS = ["lp64", "lp64d"]
UNSUPPORTED = [
    "V (RVV 0.7/1.0)",
    "H (hypervisor)",
    "XTheadC / XIE (th.*)",
    "Zc* (zca/zcb/zcd/zcm*) - default off",
    "-mcpu=c920v2 (selects the RVV + xtheadc multilib)",
]

# Extensions the attribute checker accepts, including the ones the toolchain
# emits only implicitly.  Everything else is "unexpected".
ALLOWED = {
    "i", "m", "a", "f", "d", "c",
    "zicsr", "zifencei", "zba", "zbb", "zbc", "zbs", "zicond",
    "zicbom", "zicboz", "zfh",
}

FP_INSN_RE = re.compile(
    r"^(fl[wd]|fs[wd]|fadd\.|fsub\.|fmul\.|fdiv\.|fsqrt\.|fmadd\.|fmsub\."
    r"|fnmadd\.|fnmsub\.|fsgnj|fmin\.|fmax\.|fcvt\.|fmv\.[xw]\.[ds]"
    r"|fmv\.[ds]\.[xw]|fclass\.|feq\.|flt\.|fle\.)")


def die(msg, code=2):
    print(msg, file=sys.stderr)
    sys.exit(code)


def shell(cmd):
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return p.returncode, p.stdout.decode("utf-8", "replace")


def parse_arch(text):
    m = re.search(r'Tag_RISCV_arch:\s*"([^"]+)"', text)
    if not m:
        return None, []
    arch = m.group(1)
    body = re.sub(r"^rv(?:32|64)", "", arch)
    exts = []
    for chunk in body.split("_"):
        if not chunk:
            continue
        m2 = re.match(r"([a-z]+)", chunk)
        name = m2.group(1) if m2 else chunk
        if name == "g":
            exts += ["i", "m", "a", "f", "d", "zicsr", "zifencei"]
        elif len(name) > 1 and not name.startswith(("z", "s", "x")) and \
                all(ch in "imafdc" for ch in name):
            exts.extend(name)
        else:
            exts.append(name)
    return arch, exts


def cmd_arch(a):
    rc, out = shell([a.readelf, "-A", a.elf])
    if rc != 0:
        die("readelf -A failed for %s:\n%s" % (a.elf, out))
    arch, exts = parse_arch(out)
    require = [e for e in a.require.replace(" ", "").split(",") if e]
    forbid = [e for e in (a.forbid or "").replace(" ", "").split(",") if e]
    unexpected = sorted({e for e in exts if e not in ALLOWED})
    missing = [e for e in require if e not in exts]
    forbidden = [e for e in forbid if e in exts]
    ok = not unexpected and not missing and not forbidden
    print(json.dumps({
        "arch": arch,
        "extensions": exts,
        "required": require,
        "missing": missing,
        "unexpected": unexpected,
        "forbidden": forbidden,
        "ok": ok,
    }))
    return 0 if ok else 1


def cmd_flags(a):
    rc, out = shell([a.readelf, "-h", a.elf])
    if rc != 0:
        die("readelf -h failed for %s:\n%s" % (a.elf, out))
    m = re.search(r"^\s*Flags:\s*(0x[0-9a-fA-F]+)(.*)$", out, re.M)
    if not m:
        die("no Flags line in %s" % a.elf)
    flags, desc = m.group(1), m.group(2)
    rvc = "RVC" in desc
    if "double-float ABI" in desc:
        abi = "double"
    elif "single-float ABI" in desc:
        abi = "single"
    elif "soft-float ABI" in desc:
        abi = "soft"
    else:
        abi = "unknown"
    ok = abi == a.expect_abi and rvc == (a.expect_rvc == "yes")
    print(json.dumps({
        "flags": flags,
        "description": desc.strip(),
        "rvc": rvc,
        "abi": abi,
        "expected_abi": a.expect_abi,
        "expected_rvc": a.expect_rvc == "yes",
        "ok": ok,
    }))
    return 0 if ok else 1


def cmd_fpcount(a):
    rc, out = shell([a.objdump, "-d", a.obj])
    if rc != 0:
        die("objdump failed for %s:\n%s" % (a.obj, out))
    count = 0
    sample = []
    for line in out.splitlines():
        m = re.match(r"\s*[0-9a-f]+:\s+(?:[0-9a-f]{8}|[0-9a-f]{4})\s+([a-z0-9.]+)",
                     line)
        if m and FP_INSN_RE.match(m.group(1)):
            count += 1
            if len(sample) < 6:
                sample.append(m.group(1))
    print(json.dumps({"obj": a.obj, "fp_insns": count, "sample": sample}))
    return 0


def cmd_scanlib(a):
    rc, out = shell([a.objdump, "-d", "-j", ".text", a.lib])
    if rc != 0:
        die("objdump failed for %s:\n%s" % (a.lib, out))
    th = v = words = 0
    for line in out.splitlines():
        m = re.match(r"\s*[0-9a-f]+:\s+([0-9a-f]{8})\s+", line)
        if not m:
            continue
        words += 1
        w = int(m.group(1), 16)
        if w & 0x7F == 0x57:
            v += 1
        elif w & 0x7F == 0x0B:
            th += 1
    print(json.dumps({"lib": a.lib, "text_words": words,
                      "th_insns": th, "v_insns": v}))
    return 0


def append_record(path, rec):
    with open(path, "a") as f:
        f.write(json.dumps(rec, sort_keys=True) + "\n")


def cmd_add(a):
    rec = {}
    if a.data:
        rec.update(json.loads(a.data))
    rec.update({
        "record": "case",
        "case": a.name,
        "name": a.name,
        "kind": a.kind,
        "expected": a.expected,
        "actual": a.actual,
        "result": a.result,
    })
    append_record(a.file, rec)
    print("%-24s %-13s %s" % (a.name, a.kind, a.result))
    return 0


def cmd_check(a):
    append_record(a.file, {
        "record": "check",
        "check": a.name,
        "kind": a.kind,
        "expected": a.expected,
        "actual": a.actual,
        "result": a.result,
    })
    print("check %-10s %-24s %s" % (a.kind, a.name, a.result))
    return 0


def load_records(path):
    recs = []
    try:
        with open(path) as f:
            for line in f:
                line = line.strip()
                if line:
                    recs.append(json.loads(line))
    except FileNotFoundError:
        pass
    return recs


def count_group(items, ok_results):
    total = len(items)
    passed = sum(1 for i in items if i.get("result") in ok_results)
    return {"passed": passed, "total": total}


def bucket_of(case):
    """Classify a case: pass / expected-red ISS-GAP / ISA-BUG / cfg-mismatch."""
    explicit = case.get("bucket")
    if explicit:
        return explicit
    kind, result = case.get("kind"), case.get("result")
    if kind == "positive":
        return "pass" if result == "pass" else "fail"
    if kind == "negative":
        return "pass" if result == "pass" else "ISA-BUG"
    if kind == "expected-red":
        if result == "gap-closed":
            return "gap-closed"
        return "expected-red ISS-GAP" if result == "expected-red" else "fail"
    return "not-applicable"


def cmd_finalize(a):
    recs = load_records(a.file)
    cases = [r for r in recs if r.get("record") == "case"]
    checks = [r for r in recs if r.get("record") == "check"]

    # When the ISS/RTL implements F/D the expected-red cases really run
    # (traps=0): they then count as positive cases, not as a known gap.
    gap_closed = any(c.get("result") == "gap-closed" for c in cases)
    for c in cases:
        if c["kind"] == "expected-red" and c.get("result") == "gap-closed":
            c["origin"] = "expected-red"
            c["kind"] = "positive"
            c["result"] = "pass"
            c["bucket"] = "pass"

    positive = [c for c in cases if c["kind"] == "positive"]
    negative = [c for c in cases if c["kind"] == "negative"]
    red = [c for c in cases if c["kind"] == "expected-red"]
    na = [c for c in cases if c["kind"] == "not-applicable"]

    buckets = {}
    for c in cases:
        c["bucket"] = bucket_of(c)
        buckets[c["bucket"]] = buckets.get(c["bucket"], 0) + 1

    fd_names = {"fp_libc_lp64d", "abi_varargs_lp64d"}
    fd = [c for c in cases if c["name"] in fd_names]
    untrapped_negative = [
        c for c in negative
        if not (c.get("expected_trap") is True
                and c.get("actual_trap") is True
                and c.get("cause") == 2)]

    reasons = []
    if any(c["result"] == "fail" for c in cases):
        reasons.append("case failed: " + ", ".join(
            c["name"] for c in cases if c["result"] == "fail"))
    if any(c.get("result") != "pass" for c in positive):
        reasons.append("positive cases not all green")
    if not negative:
        reasons.append("no negative cases")
    if any(c.get("result") != "pass" for c in negative):
        reasons.append("negative cases did not trap as expected")
    if untrapped_negative:
        reasons.append("negative case missing trap evidence (expected_trap/"
                       "actual_trap/cause=2): " + ", ".join(
                           c["name"] for c in untrapped_negative))
    if len(fd) < len(fd_names):
        reasons.append("F/D libc cases missing from report")
    if not red and not gap_closed:
        reasons.append("F/D expected-red (ISS-GAP) case missing from report")
    if any(c.get("result") != "expected-red" for c in red):
        reasons.append("F/D case behaved differently than expected-red")
    if any(c.get("result") != "pass" for c in checks):
        reasons.append("static checks failed: " + ", ".join(
            c["check"] for c in checks if c["result"] != "pass"))
    coremark = [c for c in cases
                if c.get("crc_ok") is True and c.get("traps") == 0
                and int(c.get("retired") or 0) > 100000]
    if len(coremark) < 2:
        reasons.append("fewer than 2 CoreMark cases with crc_ok/traps=0/"
                       "retired>100000 (SC-1-15)")
    if not any(c.get("checksum_ok") is True for c in cases):
        reasons.append("no Zfh case with checksum_ok")

    def check_group(kind):
        return count_group([c for c in checks if c["kind"] == kind],
                           ("pass",))

    def matrix_group(items, ok_results):
        total = len(items)
        match = sum(1 for c in items if c.get("result") in ok_results)
        return {"total": total, "match": match, "fail": total - match}

    reasons_text = "ISS F/D not implemented (requirements.md O-08)"
    matrix = {
        "positive": matrix_group(positive, ("pass",)),
        "negative": matrix_group(negative, ("pass",)),
        "expected_red": dict(
            matrix_group(red, ("expected-red",)),
            gap_closed=gap_closed,
            reason=reasons_text),
        "not_applicable": {
            "total": len(na),
            "reasons": [c.get("reason") or c["expected"] for c in na],
        },
    }

    summary = {
        "positive": count_group(positive, ("pass",)),
        "negative": count_group(negative, ("pass",)),
        "expected_red": count_group(red, ("expected-red",)),
        "gap_closed": 1 if gap_closed else 0,
        "not_applicable": len(na),
        "attribute_checks": check_group("attribute"),
        "multilib_checks": check_group("multilib"),
        "abi_checks": check_group("abi"),
        "libc_scans": check_group("libc-scan"),
        "coremark_cases": len(coremark),
        "buckets": buckets,
    }
    verdict = "PASS" if not reasons else "FAIL"
    verdict_rule = ("PASS iff matrix.positive.fail==0 && "
                    "matrix.negative.fail==0 && matrix.expected_red.fail==0 "
                    "&& all static checks pass && >=2 CoreMark cases with "
                    "crc_ok/traps=0/retired>100000 && Zfh checksum_ok")
    payload = {
        "toolchain": a.toolchain,
        "verdict": verdict,
        "verdict_rule": verdict_rule,
        "verdict_reasons": reasons,
        "matrix": matrix,
        "contract": {
            "supported_isa": SUPPORTED,
            "supported_march": SUPPORTED_MARCH,
            "abis": ABIS,
            "unsupported_isa": UNSUPPORTED,
            "iss_scope": "integer + Zfh arithmetic; F/D arithmetic traps "
                         "cause 2 (ISS-GAP, requirements.md O-08)",
        },
        "summary": summary,
        "cases": cases,
        "checks": checks,
        "date": time.strftime("%Y-%m-%d"),
    }
    with open(a.out, "w") as f:
        json.dump(payload, f, indent=2)
        f.write("\n")

    print("matrix: positive %d/%d, negative %d/%d, expected-red %d/%d "
          "(ISS-GAP, gap-closed %s), not-applicable %d" % (
              matrix["positive"]["match"], matrix["positive"]["total"],
              matrix["negative"]["match"], matrix["negative"]["total"],
              matrix["expected_red"]["match"], matrix["expected_red"]["total"],
              "yes" if gap_closed else "no", matrix["not_applicable"]["total"]))
    print("checks: attribute %d/%d, multilib %d/%d, abi %d/%d, "
          "libc-scan %d/%d" % (
              summary["attribute_checks"]["passed"],
              summary["attribute_checks"]["total"],
              summary["multilib_checks"]["passed"],
              summary["multilib_checks"]["total"],
              summary["abi_checks"]["passed"], summary["abi_checks"]["total"],
              summary["libc_scans"]["passed"], summary["libc_scans"]["total"]))
    if reasons:
        for r in reasons:
            print("  FAIL: " + r)
    print("verdict=%s -> %s" % (verdict, a.out))
    return 0 if verdict == "PASS" else 1


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd")

    p = sub.add_parser("arch")
    p.add_argument("--readelf", required=True)
    p.add_argument("--elf", required=True)
    p.add_argument("--require", default="")
    p.add_argument("--forbid", default="")
    p.set_defaults(fn=cmd_arch)

    p = sub.add_parser("flags")
    p.add_argument("--readelf", required=True)
    p.add_argument("--elf", required=True)
    p.add_argument("--expect-abi", choices=("soft", "double"),
                   required=True)
    p.add_argument("--expect-rvc", choices=("yes", "no"), default="yes")
    p.set_defaults(fn=cmd_flags)

    p = sub.add_parser("fpcount")
    p.add_argument("--objdump", required=True)
    p.add_argument("--obj", required=True)
    p.set_defaults(fn=cmd_fpcount)

    p = sub.add_parser("scanlib")
    p.add_argument("--objdump", required=True)
    p.add_argument("--lib", required=True)
    p.set_defaults(fn=cmd_scanlib)

    p = sub.add_parser("add")
    p.add_argument("--file", required=True)
    p.add_argument("--name", required=True)
    p.add_argument("--kind", required=True,
                   choices=("positive", "negative", "expected-red",
                            "not-applicable"))
    p.add_argument("--expected", required=True)
    p.add_argument("--actual", required=True)
    p.add_argument("--result", required=True)
    p.add_argument("--data", default="")
    p.set_defaults(fn=cmd_add)

    p = sub.add_parser("check")
    p.add_argument("--file", required=True)
    p.add_argument("--name", required=True)
    p.add_argument("--kind", required=True,
                   choices=("attribute", "multilib", "abi", "libc-scan"))
    p.add_argument("--expected", required=True)
    p.add_argument("--actual", required=True)
    p.add_argument("--result", required=True)
    p.set_defaults(fn=cmd_check)

    p = sub.add_parser("finalize")
    p.add_argument("--file", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--toolchain", required=True)
    p.set_defaults(fn=cmd_finalize)

    args = ap.parse_args()
    if not getattr(args, "fn", None):
        ap.error("a subcommand is required")
    sys.exit(args.fn(args))


if __name__ == "__main__":
    main()
