#!/usr/bin/env python3
"""Model contract gate for microarch model results (coverage.json + verdict.json).

The contract is documented in ``spec/design/guidelines/model_contract/README.md``.
This script is the executable form of that contract: schema shape, enum domains,
sha256 shapes, the "unmodeled mechanism cannot be decision-eligible" rule, the
``overall=pass`` precondition, coverage/verdict tuple consistency, stale
rejection, optional baseline drift detection and the signature gate.

Exit codes:
  0  contract satisfied (and signature-ready when --for-signature)
  1  schema or rule violation (including stale=true)
  2  coverage.json / verdict.json / --baseline file missing
  3  signature mode refused (evidence != rtl, not decision-eligible, overall != pass)

Only the standard library is used; nothing under docs/ is read or written.
"""

import argparse
import json
import re
import sys
from pathlib import Path

EXIT_PASS = 0
EXIT_RULE = 1
EXIT_MISSING = 2
EXIT_SIGNATURE = 3

PURPOSES = {"explore", "mirror"}
MECH_STATES = {"structural", "approximated", "unmodeled"}
OVERALL = {"pass", "fail", "diagnostic"}
EVIDENCE = {"model", "rtl", "predicted"}

SHA256_RE = re.compile(r"sha256:[0-9a-f]{64}\Z")
HEX64_RE = re.compile(r"[0-9a-f]{64}\Z")

# fields that coverage and verdict must agree on, verbatim
TUPLE_KEYS = (
    "config_hash",
    "rtl_commit",
    "rtl_flags",
    "elf_sha256",
    "iters",
    "event_schema_version",
)

BASELINE_KEYS = ("rtl_commit", "rtl_flags", "config_hash", "event_schema_version")


class Errors:
    """Ordered error collector; printed one per line on stderr."""

    def __init__(self):
        self.items = []

    def add(self, msg):
        self.items.append(msg)

    def __bool__(self):
        return bool(self.items)


# --------------------------------------------------------------------------- #
# typed field accessors (each reports a precise path)
# --------------------------------------------------------------------------- #
def _field(obj, key, where, errs):
    if key not in obj:
        errs.add(f"{where}.{key}: missing required field")
        return None, False
    return obj[key], True


def need_str(obj, key, where, errs, allow_empty=False):
    val, ok = _field(obj, key, where, errs)
    if not ok:
        return None
    if not isinstance(val, str):
        errs.add(f"{where}.{key}: expected string, got {type(val).__name__}")
        return None
    if not allow_empty and not val.strip():
        errs.add(f"{where}.{key}: must be a non-empty string")
        return None
    return val


def need_bool(obj, key, where, errs):
    val, ok = _field(obj, key, where, errs)
    if not ok:
        return None
    if not isinstance(val, bool):
        errs.add(f"{where}.{key}: expected bool, got {type(val).__name__}")
        return None
    return val


def need_int(obj, key, where, errs, minimum=0):
    val, ok = _field(obj, key, where, errs)
    if not ok:
        return None
    if isinstance(val, bool) or not isinstance(val, int):
        errs.add(f"{where}.{key}: expected int, got {type(val).__name__}")
        return None
    if val < minimum:
        errs.add(f"{where}.{key}: must be >= {minimum}, got {val}")
        return None
    return val


def need_num(obj, key, where, errs):
    val, ok = _field(obj, key, where, errs)
    if not ok:
        return None
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        errs.add(f"{where}.{key}: expected number, got {type(val).__name__}")
        return None
    if val != val:  # NaN
        errs.add(f"{where}.{key}: NaN is not a number")
        return None
    return float(val)


def need_hash(obj, key, where, errs):
    val = need_str(obj, key, where, errs)
    if val is None:
        return None
    if not SHA256_RE.match(val):
        errs.add(f"{where}.{key}: expected 'sha256:<64 lowercase hex>', got {val!r}")
        return None
    return val


def need_sha(obj, key, where, errs):
    """elf_sha256: 64 hex, optionally sha256: prefixed."""
    val = need_str(obj, key, where, errs)
    if val is None:
        return None
    if not (SHA256_RE.match(val) or HEX64_RE.match(val)):
        errs.add(f"{where}.{key}: expected 64 hex chars (optionally 'sha256:' prefixed), got {val!r}")
        return None
    return val


def need_flags(obj, key, where, errs):
    val, ok = _field(obj, key, where, errs)
    if not ok:
        return None
    if not isinstance(val, list):
        errs.add(f"{where}.{key}: expected array of strings, got {type(val).__name__}")
        return None
    for i, item in enumerate(val):
        if not isinstance(item, str):
            errs.add(f"{where}.{key}[{i}]: expected string, got {type(item).__name__}")
            return None
    return list(val)


def need_enum(obj, key, where, errs, domain):
    val = need_str(obj, key, where, errs)
    if val is None:
        return None
    if val not in domain:
        errs.add(f"{where}.{key}: {val!r} not in {sorted(domain)}")
        return None
    return val


# --------------------------------------------------------------------------- #
# document schemas
# --------------------------------------------------------------------------- #
def check_metrics(obj, where, errs):
    """calibration / holdout[] entry: {dataset, residual_pct, limit_pct, pass}."""
    if not isinstance(obj, dict):
        errs.add(f"{where}: expected object, got {type(obj).__name__}")
        return None
    need_str(obj, "dataset", where, errs)
    need_num(obj, "residual_pct", where, errs)
    need_num(obj, "limit_pct", where, errs)
    return need_bool(obj, "pass", where, errs)


def check_coverage(cov, errs):
    if not isinstance(cov, dict):
        errs.add("coverage: top level must be a JSON object")
        return None
    need_str(cov, "schema_version", "coverage", errs)
    need_enum(cov, "model_purpose", "coverage", errs, PURPOSES)
    need_str(cov, "config_name", "coverage", errs)
    need_hash(cov, "config_hash", "coverage", errs)
    need_str(cov, "rtl_commit", "coverage", errs)
    need_flags(cov, "rtl_flags", "coverage", errs)
    need_sha(cov, "elf_sha256", "coverage", errs)
    need_int(cov, "iters", "coverage", errs)
    need_str(cov, "event_schema_version", "coverage", errs)

    mechs = cov.get("mechanisms")
    if "mechanisms" not in cov:
        errs.add("coverage.mechanisms: missing required field")
        mechs = None
    elif not isinstance(mechs, list):
        errs.add(f"coverage.mechanisms: expected array, got {type(mechs).__name__}")
        mechs = None
    elif not mechs:
        errs.add("coverage.mechanisms: must list at least one mechanism")
        mechs = None

    unmodeled = []
    if isinstance(mechs, list):
        seen = set()
        for i, mech in enumerate(mechs):
            where = f"coverage.mechanisms[{i}]"
            if not isinstance(mech, dict):
                errs.add(f"{where}: expected object, got {type(mech).__name__}")
                continue
            need_str(mech, "id", where, errs)
            name = need_str(mech, "name", where, errs)
            state = need_enum(mech, "state", where, errs, MECH_STATES)
            need_str(mech, "detail", where, errs)
            need_str(mech, "rtl_evidence", where, errs)
            if name is not None:
                if name in seen:
                    errs.add(f"{where}.name: duplicate mechanism name {name!r}")
                seen.add(name)
                if state == "unmodeled":
                    unmodeled.append(name)

    stalls = cov.get("top_rtl_stalls")
    if "top_rtl_stalls" not in cov:
        errs.add("coverage.top_rtl_stalls: missing required field")
        stalls = None
    elif not isinstance(stalls, list):
        errs.add(f"coverage.top_rtl_stalls: expected array, got {type(stalls).__name__}")
        stalls = None
    else:
        for i, item in enumerate(stalls):
            if not isinstance(item, str) or not item.strip():
                errs.add(f"coverage.top_rtl_stalls[{i}]: expected non-empty string")
                stalls = None
                break

    eligible = need_bool(cov, "decision_eligible", "coverage", errs)
    reason = need_str(cov, "ineligible_reason", "coverage", errs, allow_empty=True)

    if eligible is False and reason is not None and not reason.strip():
        errs.add("coverage.ineligible_reason: required when decision_eligible is false")

    if eligible is not None and isinstance(stalls, list) and unmodeled:
        hit = [n for n in unmodeled if n in stalls]
        if hit:
            joined = ", ".join(repr(n) for n in hit)
            if eligible:
                errs.add(
                    "coverage.decision_eligible: unmodeled mechanism in top_rtl_stalls "
                    f"({joined}) requires decision_eligible=false"
                )
            if reason is not None and not reason.strip():
                errs.add(
                    "coverage.ineligible_reason: must name the unmodeled mechanism in "
                    f"top_rtl_stalls ({joined})"
                )
            elif reason is not None and not any(n in reason for n in hit):
                errs.add(
                    "coverage.ineligible_reason: must name the unmodeled mechanism in "
                    f"top_rtl_stalls ({joined}), got {reason!r}"
                )
    return cov


def check_verdict(ver, errs):
    if not isinstance(ver, dict):
        errs.add("verdict: top level must be a JSON object")
        return None
    need_str(ver, "schema_version", "verdict", errs)
    need_str(ver, "config_name", "verdict", errs)
    need_hash(ver, "config_hash", "verdict", errs)
    need_str(ver, "rtl_commit", "verdict", errs)
    need_flags(ver, "rtl_flags", "verdict", errs)
    need_sha(ver, "elf_sha256", "verdict", errs)
    need_int(ver, "iters", "verdict", errs)
    need_str(ver, "event_schema_version", "verdict", errs)
    need_enum(ver, "model_purpose", "verdict", errs, PURPOSES)

    cal = ver.get("calibration")
    if "calibration" not in ver:
        errs.add("verdict.calibration: missing required field")
        cal_pass = None
    else:
        cal_pass = check_metrics(cal, "verdict.calibration", errs)

    hold = ver.get("holdout")
    if "holdout" not in ver:
        errs.add("verdict.holdout: missing required field")
        hold = None
    elif not isinstance(hold, list):
        errs.add(f"verdict.holdout: expected array, got {type(hold).__name__}")
        hold = None
    else:
        for i, item in enumerate(hold):
            check_metrics(item, f"verdict.holdout[{i}]", errs)

    overall = need_enum(ver, "overall", "verdict", errs, OVERALL)
    need_enum(ver, "evidence", "verdict", errs, EVIDENCE)
    stale = need_bool(ver, "stale", "verdict", errs)
    reason = need_str(ver, "stale_reason", "verdict", errs, allow_empty=True)

    hold_passes = None
    if isinstance(hold, list):
        hold_passes = [item.get("pass") if isinstance(item, dict) else None for item in hold]

    if overall == "pass":
        if cal_pass is False:
            errs.add("verdict.overall=pass: requires calibration.pass=true")
        if isinstance(hold, list) and not hold:
            errs.add("verdict.overall=pass: requires a non-empty holdout[]")
        if hold_passes is not None:
            bad = [i for i, p in enumerate(hold_passes) if p is not True]
            if bad:
                errs.add(
                    "verdict.overall=pass: requires every holdout[].pass=true, failing "
                    f"indices {bad}"
                )

    if stale is True and reason is not None and not reason.strip():
        errs.add("verdict.stale_reason: required when stale is true")

    if stale is True:
        detail = (reason or "").strip() or "(no stale_reason provided)"
        errs.add(f"verdict.stale=true: conclusion rejected, {detail}")

    return ver


def check_tuple(cov, ver, errs):
    if not isinstance(cov, dict) or not isinstance(ver, dict):
        return
    for key in TUPLE_KEYS:
        if key not in cov or key not in ver:
            continue  # already reported as missing
        cv, vv = cov[key], ver[key]
        if type(cv) is not type(vv) and not (
            isinstance(cv, (int, float)) and isinstance(vv, (int, float))
        ):
            errs.add(f"tuple.{key}: coverage and verdict types differ ({type(cv).__name__} vs {type(vv).__name__})")
        elif cv != vv:
            errs.add(f"tuple.{key}: coverage={cv!r} verdict={vv!r} (must be identical)")


def check_baseline(baseline, cov, ver, errs, baseline_path):
    if not isinstance(baseline, dict):
        errs.add(f"baseline {baseline_path}: top level must be a JSON object")
        return
    ver_stale = ver.get("stale") if isinstance(ver, dict) else None
    for key in BASELINE_KEYS:
        if key not in baseline:
            errs.add(f"baseline {baseline_path}: missing required key {key!r}")
            continue
        b = baseline[key]
        mismatched = None
        for label, doc in (("coverage", cov), ("verdict", ver)):
            if isinstance(doc, dict) and key in doc and doc[key] != b:
                mismatched = f"{label} {key}={doc[key]!r} != baseline {b!r}"
                break
        if mismatched is None:
            continue
        if ver_stale is True:
            continue
        errs.add(
            "baseline changed but verdict not marked stale "
            f"(baseline 已变但未标 stale): {key}: {mismatched}; set stale=true and stale_reason"
        )


# --------------------------------------------------------------------------- #
# driver
# --------------------------------------------------------------------------- #
def load_json(path, errs, label):
    try:
        with path.open("r", encoding="utf-8") as fh:
            return json.load(fh)
    except json.JSONDecodeError as exc:
        errs.add(f"{label} {path}: invalid JSON: {exc}")
    except OSError as exc:
        errs.add(f"{label} {path}: cannot read: {exc}")
    return None


def signature_refusals(cov, ver):
    """Signature gate failures; empty list means the result may be signed."""
    out = []
    evidence = ver.get("evidence") if isinstance(ver, dict) else None
    if evidence != "rtl":
        out.append(f"verdict.evidence={evidence!r}: signature requires 'rtl'")
    if cov.get("decision_eligible") is not True:
        out.append("coverage.decision_eligible is not true")
    overall = ver.get("overall") if isinstance(ver, dict) else None
    if overall != "pass":
        out.append(f"verdict.overall={overall!r}: signature requires 'pass'")
    return out


def resolve_result_files(rdir):
    """Locate the result pair; the documented example pair is an explicit fallback."""
    canonical = (rdir / "coverage.json", rdir / "verdict.json")
    example = (rdir / "coverage.example.json", rdir / "verdict.example.json")
    if all(p.is_file() for p in canonical):
        return canonical[0], canonical[1], False, []
    if all(p.is_file() for p in example):
        return example[0], example[1], True, []
    missing = [p.name for p in canonical if not p.is_file()]
    return None, None, False, missing


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Validate coverage.json + verdict.json against the model contract.",
    )
    ap.add_argument("result_dir", help="result directory holding coverage.json and verdict.json")
    ap.add_argument("--baseline", metavar="BASELINE_JSON",
                    help="current baseline {rtl_commit, rtl_flags, config_hash, event_schema_version}")
    ap.add_argument("--for-signature", action="store_true",
                    help="gate for the signoff column: evidence must be rtl, eligible, overall pass")
    args = ap.parse_args(argv)

    rdir = Path(args.result_dir)
    cov_path, ver_path, example_mode, missing = resolve_result_files(rdir)
    baseline_path = None
    if args.baseline:
        baseline_path = Path(args.baseline)
        if not baseline_path.is_file():
            missing.append(str(baseline_path))
    if missing:
        for name in missing:
            print(f"error: missing input file: {name}", file=sys.stderr)
        print(f"model-contract {rdir}: ERROR missing input ({', '.join(missing)})")
        return EXIT_MISSING
    if example_mode:
        print(
            f"note: {rdir} has no coverage.json/verdict.json; "
            "validating coverage.example.json/verdict.example.json",
            file=sys.stderr,
        )

    errs = Errors()
    cov = load_json(cov_path, errs, "coverage")
    ver = load_json(ver_path, errs, "verdict")
    baseline = load_json(baseline_path, errs, "baseline") if baseline_path else None

    if cov is not None:
        check_coverage(cov, errs)
    if ver is not None:
        check_verdict(ver, errs)
    if cov is not None and ver is not None:
        check_tuple(cov, ver, errs)
    if baseline is not None:
        check_baseline(baseline, cov, ver, errs, baseline_path)
    if example_mode and not errs:
        errs.add(
            "inputs are documented examples (*.example.json), not a result directory: "
            "the gate never passes on example data"
        )

    if errs:
        for item in errs.items:
            print(f"error: {item}", file=sys.stderr)
        print(f"model-contract {rdir}: FAIL ({len(errs.items)} error(s))")
        return EXIT_RULE

    refusals = signature_refusals(cov, ver) if args.for_signature else []
    if refusals:
        for item in refusals:
            print(f"signature: {item}", file=sys.stderr)
        print(f"model-contract {rdir}: REJECT (not signature-ready, {len(refusals)} reason(s))")
        return EXIT_SIGNATURE

    eligible = cov.get("decision_eligible")
    print(
        f"model-contract {rdir}: PASS "
        f"(purpose={ver.get('model_purpose')}, overall={ver.get('overall')}, "
        f"evidence={ver.get('evidence')}, eligible={eligible}, "
        f"signature={'ready' if args.for_signature else 'not-checked'})"
    )
    return EXIT_PASS


if __name__ == "__main__":
    sys.exit(main())
