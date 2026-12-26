#!/usr/bin/env python3
"""spec_review.py — 从 spec/design/spec_review.md 生成机器可判读的评审结论。

SC-1-12 的 check_cmd 只认 `logs/design/spec_review.json` 的 `.verdict=="PASS"`；
本脚本把人写的评审文档解析成结构化 JSON，不重写、不评论被评审文档。

用法:
  python3 utils/spec_review.py [--doc spec/design/spec_review.md]
                               [--out logs/design/spec_review.json]

解析规则（全部基于文档现有格式）：
  1) 结论：正文中第一处 `verdict: PASS|CONDITIONAL|FAIL`（front matter 或正文均可），
     或 `结论：**通过（PASS）**` 这类行（中文/英文括号都接受）。
  2) 缺陷表：`| D-xx | 严重度 | 状态 | ... |` 与 `| N-xx | ... |` 行；
     状态取整格文本（FIXED / OPEN / WAIVED / ...）。
  3) 统计：`- **blocker OPEN：0**`、`major OPEN`、`minor OPEN` 行。
  4) 若文档声明 blocker/major OPEN ≠ 0，则 verdict 必须不是 PASS（一致性检查）。

退出码：
  0 = verdict == PASS；1 = verdict 不是 PASS；2 = 文档/参数错误。
"""
import argparse
import datetime as _dt
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--doc", default="spec/design/spec_review.md")
    ap.add_argument("--out", default="logs/design/spec_review.json")
    return ap.parse_args()


def norm(p: str) -> Path:
    q = Path(p)
    return q if q.is_absolute() else ROOT / q


def parse_verdict(text: str) -> str:
    m = re.search(r"^\s*verdict\s*:\s*(PASS|CONDITIONAL|FAIL)\b", text, re.M | re.I)
    if m:
        return m.group(1).upper()
    m = re.search(r"结论\s*[:：].*?(PASS|CONDITIONAL|FAIL)", text, re.S)
    if m:
        return m.group(1).upper()
    m = re.search(r"\b(通过|不通过)\b", text)
    if m:
        return "PASS" if m.group(1) == "通过" else "FAIL"
    return "UNKNOWN"


STATUSES = ("FIXED", "OPEN", "WAIVED", "FALSE", "STALE", "SPEC-CONFLICT",
            "BY-DESIGN", "已修", "未修")

ROW_RE = re.compile(r"^\|\s*(D-\d+[a-z]?|N-\d+)\s*\|\s*([^|]*)\|\s*([^|]*)\|", re.M)
SEV_RE = re.compile(r"^\|\s*(D-\d+[a-z]?|N-\d+)\s*\|\s*(blocker|major|minor)\s*\|\s*([^|]*)\|",
                    re.M | re.I)
OPEN_RE = re.compile(r"^\s*-\s*\*\*\s*(blocker|major|minor)\s+OPEN\s*[：:]\s*(\d+)\s*\*\*",
                     re.M | re.I)


def norm_status(s: str) -> str:
    t = s.strip().strip("*").strip()
    up = t.upper()
    for cand in STATUSES:
        if up == cand.upper() or up.startswith(cand.upper() + " ") or up.startswith(cand.upper() + "("):
            return cand.upper()
    if "FIXED" in up or "已修" in t:
        return "FIXED"
    if "OPEN" in up or "未修" in t:
        return "OPEN"
    return up or "UNKNOWN"


def main() -> int:
    args = parse_args()
    doc = norm(args.doc)
    out = norm(args.out)
    if not doc.is_file():
        print(f"[spec_review] missing doc: {doc}", file=sys.stderr)
        return 2
    text = doc.read_text(encoding="utf-8", errors="replace")
    verdict = parse_verdict(text)

    findings = []
    for m in SEV_RE.finditer(text):
        findings.append({"id": m.group(1), "severity": m.group(2).lower(),
                         "status": norm_status(m.group(3))})
    seen = {f["id"] for f in findings}
    for m in ROW_RE.finditer(text):
        fid = m.group(1)
        if fid in seen:
            continue
        findings.append({"id": fid, "severity": "unknown", "status": norm_status(m.group(3))})
        seen.add(fid)

    open_by_sev = {"blocker": 0, "major": 0, "minor": 0}
    for f in findings:
        if f["status"] == "OPEN" and f["severity"] in open_by_sev:
            open_by_sev[f["severity"]] += 1
    declared = {}
    for m in OPEN_RE.finditer(text):
        declared[m.group(1).lower()] = int(m.group(2))
    # 文档自报的统计优先（缺省用表格统计）
    open_counts = {k: declared.get(k, open_by_sev[k]) for k in open_by_sev}

    fixed = sum(1 for f in findings if f["status"] == "FIXED")
    open_total = sum(open_counts.values())
    verdict_consistent = not (verdict == "PASS" and open_total > 0)

    payload = {
        "verdict": verdict if verdict_consistent else "CONDITIONAL",
        "doc_verdict": verdict,
        "verdict_consistent": verdict_consistent,
        "source": (str(doc.relative_to(ROOT)) if str(doc).startswith(str(ROOT) + "/")
                   else str(doc)),
        "generated_at": _dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "findings": {
            "total": len(findings),
            "fixed": fixed,
            "open": open_total,
            "open_by_severity": open_counts,
        },
        "rows": findings,
    }
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"[spec_review] verdict={payload['verdict']} findings={len(findings)} "
          f"fixed={fixed} open={open_total} -> {out}")
    return 0 if payload["verdict"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
