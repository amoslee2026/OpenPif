#!/usr/bin/env python3
"""Goal ledger checker for OPENPIF.

Modes:
  --verify           schema + evidence existence for pass rows (no check_cmd execution)
  --run [--rev TAG] [--out DIR]
                     run every check_cmd; evidence goes to logs/goal/latest/
                     (主 session；子代理设 WBS_LOG_ID 后写 logs/goal/<scope>/<id>/);
                     每次运行另写 goal_run_<stamp>.json（微秒 stamp，不覆盖旧证据）
  --ledger           scan plan/ongoing/ledger_*.tsv for unresolved defect rows

Exit code is 0 only when the requested mode finds no failure.
"""

import argparse
import csv
import json
import os
import shlex
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from wbs_log import log_dir  # noqa: E402

GOAL = ROOT / "plan" / "goal.tsv"
_OUT = Path(log_dir("goal", per_agent=True))
OUT_DIR = _OUT if _OUT.is_absolute() else ROOT / _OUT
SPEC_WIDTH_CHECK = ROOT / "utils" / "spec_width_check.py"
TIMING_BUDGET_CHECK = ROOT / "utils" / "timing_budget_check.py"

REQUIRED_COLS = [
    "id", "parent", "milestone", "statement", "check_cmd",
    "producer_cmd", "evidence", "evidence_rev", "status", "last_check", "waiver",
]
ALLOWED_STATUS = {"open", "pass", "fail", "waived", "blocked"}
RESOLVED_LEDGER_VERDICTS = {
    "已修", "fixed", "FIXED", "by-design", "waived", "FALSE", "STALE", "SPEC-CONFLICT",
}
VERDICT_COLS = ("判定", "verdict", "status", "conclusion")


def load_rows():
    with GOAL.open(newline="", encoding="utf-8") as f:
        rows = list(csv.DictReader(f, delimiter="\t"))
    return rows


def verify(rows):
    errors, warnings = [], []
    seen = set()
    if not rows:
        errors.append("goal.tsv has no rows")
    header = rows[0].keys() if rows else []
    for col in REQUIRED_COLS:
        if col not in header:
            errors.append(f"missing column: {col}")
    for r in rows:
        rid = r.get("id", "")
        if not rid:
            errors.append("row without id")
            continue
        if rid in seen:
            errors.append(f"{rid}: duplicate id")
        seen.add(rid)
        status = (r.get("status") or "").strip()
        if status not in ALLOWED_STATUS:
            errors.append(f"{rid}: invalid status {status!r}")
        if status == "pass":
            ev = (r.get("evidence") or "").strip()
            if not ev or ev == "-":
                errors.append(f"{rid}: pass without evidence")
            elif not Path(ev).exists() and not any(c in ev for c in "*?["):
                errors.append(f"{rid}: evidence missing: {ev}")
            if (r.get("evidence_rev") or "-").strip() in ("", "-"):
                warnings.append(f"{rid}: pass without evidence_rev")
        if (r.get("check_cmd") or "").strip() in ("", "-"):
            warnings.append(f"{rid}: no check_cmd (manual signoff)")
    errors.extend(spec_width_errors())
    errors.extend(timing_budget_errors())
    return errors, warnings


def spec_width_errors():
    """Run the RTL<->doc width cross-check; its mismatches are verify errors."""
    if not SPEC_WIDTH_CHECK.exists():
        return [f"spec_width: missing {SPEC_WIDTH_CHECK.relative_to(ROOT)}"]
    p = subprocess.run([sys.executable, str(SPEC_WIDTH_CHECK)], cwd=str(ROOT),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       universal_newlines=True)
    out = (p.stdout + p.stderr).strip()
    detail = [ln for ln in out.splitlines() if ln.startswith(("FAIL", "ERROR"))]
    if p.returncode == 0:
        return []
    if detail:
        return [f"spec_width: {ln}" for ln in detail]
    tail = out.splitlines()[-1] if out else "no output"
    return [f"spec_width_check exited {p.returncode}: {tail}"]


def timing_budget_errors():
    """Fail when an RTL module has no timing-budget entry."""
    if not TIMING_BUDGET_CHECK.exists():
        return [f"timing_budget: missing {TIMING_BUDGET_CHECK.relative_to(ROOT)}"]
    p = subprocess.run([sys.executable, str(TIMING_BUDGET_CHECK)], cwd=str(ROOT),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       universal_newlines=True)
    if p.returncode == 0:
        return []
    out = (p.stdout + p.stderr).strip()
    detail = [ln for ln in out.splitlines() if ln.startswith(("FAIL", "ERROR"))]
    if detail:
        return [f"timing_budget: {ln}" for ln in detail]
    return [f"timing_budget_check exited {p.returncode}"]


def run(rows, rev, out_dir):
    out_dir.mkdir(parents=True, exist_ok=True)
    results = []
    for r in rows:
        cmd = (r.get("check_cmd") or "").strip()
        rid = r.get("id", "")
        st = (r.get("status") or "").strip()
        if st in ("waived", "blocked"):
            # 用户已裁决（waived）或外部资产缺失（blocked）：不执行 check_cmd，
            # 结果记 skipped（不计入 failed），并保留裁决说明。
            results.append({"id": rid, "cmd": cmd, "rc": None, "result": "skipped",
                            "status": st, "waiver": r.get("waiver", "")})
            print(f"{rid}: skipped(status={st})")
            continue
        if cmd in ("", "-"):
            results.append({"id": rid, "cmd": cmd, "rc": None, "result": "manual"})
            continue
        t0 = time.time()
        p = subprocess.run(cmd, shell=True, cwd=str(ROOT),
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           universal_newlines=True)
        rec = {
            "id": rid,
            "cmd": cmd,
            "status": st or "open",
            "rc": p.returncode,
            "result": "pass" if p.returncode == 0 else "fail",
            "duration_s": round(time.time() - t0, 3),
            "stderr_tail": p.stderr.strip().splitlines()[-3:],
        }
        results.append(rec)
        print(f"{rid}: {rec['result']} rc={p.returncode}")
    failed = [r for r in results if r["result"] == "fail"]
    payload = {"rev": rev, "date": time.strftime("%Y-%m-%dT%H:%M:%S"),
               "total": len(results), "failed": len(failed), "results": results}
    blob = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
    # §3.7：文件名含微秒 stamp，同一时刻重复运行不得覆盖旧证据；goal_run.json 仅是机器读取点
    stamp = time.strftime("%Y%m%dT%H%M%S") + "." + ("%06d" % int((time.time() % 1) * 1e6)) + "Z"
    stamped = out_dir / ("goal_run_%s.json" % stamp)
    write_text = (out_dir / "goal_run.json")
    write_text.write_text(blob, encoding="utf-8")
    stamped.write_text(blob, encoding="utf-8")
    shown = Path(os.path.relpath(str(write_text), str(ROOT)))
    shown_ev = Path(os.path.relpath(str(stamped), str(ROOT)))
    print(f"total={len(results)} failed={len(failed)} -> {shown} (evidence {shown_ev})")
    return 1 if failed else 0


def ledger():
    files = sorted((ROOT / "plan" / "ongoing").glob("ledger_*.tsv"))
    if not files:
        # SC-1-09 is "gap closure", not "nothing recorded": absent ledger is a
        # failure, otherwise an empty plan/ongoing silently signs off.
        print("no ledger_*.tsv found -- SC-1-09 unsatisfied (gap closure has no evidence)")
        return 2
    unresolved = []
    for f in files:
        with f.open(newline="", encoding="utf-8") as fh:
            rows = list(csv.DictReader(fh, delimiter="\t"))
        if not rows:
            continue
        cols = list(rows[0].keys())
        col = next((c for c in VERDICT_COLS if c in cols), None)
        if col is None:
            print(f"{f.name}: no verdict column (looked for {VERDICT_COLS})")
            unresolved.append((f.name, "?", "<no verdict column>"))
            continue
        for r in rows:
            v = (r.get(col) or "").strip()
            if v not in RESOLVED_LEDGER_VERDICTS:
                unresolved.append((f.name, r.get("id", "?"), v or "<empty>"))
    for name, rid, v in unresolved:
        print(f"UNRESOLVED {name} {rid} verdict={v}")
    print(f"ledgers={len(files)} unresolved={len(unresolved)}")
    return 1 if unresolved else 0


def _guard_wrong_path():
    """防止把 goal 台账写到 plan/ongoing/goal.tsv（正确路径是 plan/goal.tsv）。

    2026-11-26 实测：同一会话两次误写该路径，导致台账静默分叉。
    """
    wrong = ROOT / "plan" / "ongoing" / "goal.tsv"
    if wrong.exists():
        print(f"ERROR: 发现 {wrong.relative_to(ROOT)} —— goal 台账的正确路径是 plan/goal.tsv；"
              f"请把该文件 mv 回正确位置（或删除误建文件）。", file=sys.stderr)
        return 1
    return 0


def main():
    rc = _guard_wrong_path()
    if rc:
        return rc
    ap = argparse.ArgumentParser()
    ap.add_argument("--verify", action="store_true")
    ap.add_argument("--run", action="store_true")
    ap.add_argument("--ledger", action="store_true")
    ap.add_argument("--rev", default="working-tree")
    ap.add_argument("--out", default=None, help="evidence dir (default: utils/wbs_log.py dir goal --per-agent)")
    a = ap.parse_args()
    if not (a.verify or a.run or a.ledger):
        ap.error("one of --verify/--run/--ledger is required")

    rows = load_rows()
    rc = 0
    if a.verify:
        errors, warnings = verify(rows)
        for w in warnings:
            print(f"WARN {w}")
        for e in errors:
            print(f"ERROR {e}")
        print(f"rows={len(rows)} errors={len(errors)} warnings={len(warnings)}")
        rc |= 1 if errors else 0
    if a.run:
        rc |= run(rows, a.rev, Path(a.out) if a.out else OUT_DIR)
    if a.ledger:
        rc |= ledger()
    return rc


if __name__ == "__main__":
    sys.exit(main())
