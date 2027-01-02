#!/usr/bin/env python3
"""functional_coverage.py — 功能覆盖点统计（功能缺口闭环门禁）。

输入: verification/coverage/functional_points.tsv
      point_id  slice  gap  feature  test_kind(directed|unit)  test_ref  expect

判定:
  directed: 最新 logs/directed/run-*/<test_ref>.log 含 "PASS"（且不含 "FAIL"）
  unit    : test_ref 形如 <area>/<tb>；在 verification/tb/unit/<area>/build*/<tb>.log
            或 logs/ 下的同名日志里查 "PASS ... FAIL 0"

输出: verification/coverage/report.{json,md}，逐点状态 + 分片覆盖率。
退出码: 0 = 全部覆盖；2 = 存在未覆盖点（除非 --no-fail）。
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
POINTS = os.path.join(ROOT, "verification/coverage/functional_points.tsv")
OUT_JSON = os.path.join(ROOT, "verification/coverage/report.json")
OUT_MD = os.path.join(ROOT, "verification/coverage/report.md")


def newest(pattern: str) -> str | None:
    files = glob.glob(pattern, recursive=True)
    if not files:
        return None
    return max(files, key=os.path.getmtime)


def directed_status(ref: str) -> tuple[bool, str]:
    runs = sorted(glob.glob(os.path.join(ROOT, "logs/directed/run-*")), key=os.path.getmtime, reverse=True)
    for run in runs:
        log = os.path.join(run, ref + ".log")
        if not os.path.isfile(log):
            continue
        text = open(log, encoding="utf-8", errors="replace").read()
        ok = ("PASS" in text) and ("FAIL" not in text.replace("FAIL 0", ""))
        return ok, os.path.relpath(log, ROOT)
    return False, "no directed log"


def unit_status(ref: str) -> tuple[bool, str]:
    area, _, tb = ref.partition("/")
    if not tb:
        area, tb = ref, ""
    cands = []
    if tb:
        cands += glob.glob(os.path.join(ROOT, f"verification/tb/unit/{area}/build*/{tb}.log"))
        cands += glob.glob(os.path.join(ROOT, f"verification/tb/unit/{area}/build*/{tb}.run.log"))
        cands += glob.glob(os.path.join(ROOT, f"logs/**/{tb}.log"), recursive=True)
    # suite-level log (logs/unit/latest/suites/<area>.log) covers area
    cands += glob.glob(os.path.join(ROOT, f"logs/unit/latest/suites/{area}.log"))
    cands += glob.glob(os.path.join(ROOT, f"logs/unit/*/suites/{area}.log"))
    # coverage_report 的 unit 日志是 VCS coverage-view 口径（NO RESULT LINE/FAILURES），
    # 不能作为功能 PASS 证据；排除 logs/coverage/** 避免覆盖 logs/unit 的新鲜 PASS 日志。
    cands = [p for p in cands if "/logs/coverage/" not in p.replace("\\", "/")]
    log = max(cands, key=os.path.getmtime) if cands else None
    if not log:
        return False, "no unit log"
    text = open(log, encoding="utf-8", errors="replace").read()
    low = text.lower()
    ok = ("all pass" in low) or ("fail 0" in low) or ("fail=0" in low) or ("fail 0/" in low)
    if not ok and tb and tb in text and "PASS" in text and "FAIL" not in text.replace("FAIL 0", ""):
        ok = True
    return ok, os.path.relpath(log, ROOT)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--no-fail", action="store_true")
    ap.add_argument("--points", default=POINTS)
    args = ap.parse_args()

    rows = []
    with open(args.points, encoding="utf-8") as f:
        header = f.readline().rstrip("\n").split("\t")
        for line in f:
            line = line.rstrip("\n")
            if not line:
                continue
            cells = line.split("\t")
            if len(cells) < 7:
                print(f"WARN: bad row: {line}", file=sys.stderr)
                continue
            rows.append(dict(zip(header, cells)))

    result = []
    for r in rows:
        kind = r["test_kind"]
        if kind == "directed":
            ok, ev = directed_status(r["test_ref"])
        elif kind == "unit":
            ok, ev = unit_status(r["test_ref"])
        else:
            ok, ev = False, f"unknown kind {kind}"
        result.append({**r, "covered": ok, "evidence": ev})

    total = len(result)
    covered = sum(1 for r in result if r["covered"])
    by_slice = {}
    for r in result:
        s = by_slice.setdefault(r["slice"], {"total": 0, "covered": 0})
        s["total"] += 1
        s["covered"] += 1 if r["covered"] else 0

    payload = {
        "total": total,
        "covered": covered,
        "ratio": round(covered / total, 4) if total else 0.0,
        "by_slice": by_slice,
        "points": result,
    }
    with open(OUT_JSON, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, indent=2)

    lines = [
        "# 功能覆盖报告",
        "",
        f"- 覆盖点: **{covered}/{total}**（{payload['ratio'] * 100:.1f}%）",
        "",
        "| slice | covered/total |",
        "|---|---|",
    ]
    for s, v in sorted(by_slice.items()):
        lines.append(f"| {s} | {v['covered']}/{v['total']} |")
    lines += ["", "| point | gap | feature | status | evidence |", "|---|---|---|---|---|"]
    for r in result:
        lines.append(
            f"| {r['point_id']} | {r['gap']} | {r['feature']} | "
            f"{'PASS' if r['covered'] else 'MISSING'} | {r['evidence']} |"
        )
    with open(OUT_MD, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")

    print(f"functional coverage: {covered}/{total} ({payload['ratio'] * 100:.1f}%)")
    if covered < total and not args.no_fail:
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
