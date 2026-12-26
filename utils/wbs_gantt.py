#!/usr/bin/env python3
"""从 WBS 图（git 侧）生成甘特图数据源。

输入（全部可重建）:
  plan/ongoing/graph/nodes.tsv    wbs_graph_export.py 的产物（goal / criterion / artifact）
  plan/ongoing/graph/edges.tsv    同上
  git 历史                         evidence_rev → 提交日期（无 rev 的任务按首个改动文件/今天）

输出:
  plan/ongoing/graph/GANTT.md     mermaid gantt（按 kind/layer 分节；open 任务到今天）
  plan/ongoing/graph/gantt.json   机读版（id/title/start/end/status）

用法: uv run --no-project python utils/wbs_gantt.py [--today YYYY-MM-DD]
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import pathlib
import re
import subprocess

ROOT = pathlib.Path(__file__).resolve().parents[1]
GRAPH = ROOT / "plan" / "ongoing" / "graph"

HEX = re.compile(r"^[0-9a-f]{7,40}$")


def git_date(rev: str | None) -> str | None:
    if not rev or not HEX.match(rev):
        return None
    try:
        out = subprocess.run(["git", "-C", str(ROOT), "show", "-s", "--format=%cs", rev],
                             capture_output=True, text=True, check=True).stdout.strip()
        return out or None
    except Exception:
        return None


def evidence_mtime(root: pathlib.Path, ev: str | None) -> str | None:
    """evidence 是日志/报告路径（可能是目录）⇒ 取该路径或其父级的 mtime 作日期。"""
    if not ev or ev in {"-", "—"}:
        return None
    for cand in (root / ev, (root / ev).parent):
        try:
            ts = cand.stat().st_mtime
            return dt.date.fromtimestamp(ts).isoformat()
        except OSError:
            continue
    return None


def read_tsv(p: pathlib.Path) -> list[dict]:
    if not p.is_file():
        return []
    lines = p.read_text(encoding="utf-8").splitlines()
    hdr = lines[0].split("\t")
    return [dict(zip(hdr, ln.split("\t"))) for ln in lines[1:] if ln.strip()]


def norm_status(s: str | None) -> str:
    v = (s or "").strip().lower()
    if v in {"pass", "done", "fixed", "verified", "decided", "closed", "waived", "keep", "superseded"}:
        return "done"
    if v in {"open", "in-progress", "in_progress", "blocked", "partial", "todo"}:
        return "active"
    return "unknown"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--today", default=dt.date.today().isoformat())
    args = ap.parse_args()
    today = args.today

    nodes = read_tsv(GRAPH / "nodes.tsv")
    if not nodes:
        print(f"[wbs_gantt] 缺 {GRAPH/'nodes.tsv'}；先跑 utils/wbs_graph_export.py")
        return 2

    items = []
    for n in nodes:
        if n.get("kind") not in {"criterion", "goal"}:
            continue
        start = (git_date(n.get("evidence_rev"))
                 or evidence_mtime(ROOT, n.get("evidence"))
                 or today)
        st = norm_status(n.get("status"))
        end = today if st != "done" else start
        items.append({
            "id": n.get("id"),
            "kind": n.get("kind"),
            "title": (n.get("title") or n.get("id") or "")[:60],
            "start": start,
            "end": end,
            "status": st,
        })

    items.sort(key=lambda x: (x["start"], x["id"]))
    (GRAPH / "gantt.json").write_text(json.dumps(items, ensure_ascii=False, indent=1) + "\n",
                                      encoding="utf-8")

    out = ["# WBS 甘特（数据源 = git 侧图）", "",
           f"> 由 `utils/wbs_gantt.py` 从 `plan/ongoing/graph/nodes.tsv` + git 提交日期生成；today={today}。",
           "> 日期源优先级：evidence_rev（git 提交日）→ evidence 路径 mtime → 生成日；目录型 evidence 的 mtime 随子文件变动，跨轮可能漂移。",
           "> `done` 含 waived/superseded：其日期可能是豁免生效日而非通过日，勿把 done 数等同「门全过」。",
           "> 会话 todo 不再作为数据源；重跑：`uv run --no-project python utils/wbs_graph_export.py && uv run --no-project python utils/wbs_gantt.py`。",
           "", "```mermaid", "gantt", f"    dateFormat  YYYY-MM-DD",
           "    axisFormat  %m-%d"]
    for kind, label in (("goal", "Goal"), ("criterion", "SC 门禁")):
        rows = [i for i in items if i["kind"] == kind]
        if not rows:
            continue
        out.append(f"    section {label}")
        for i in rows:
            tag = "" if i["status"] == "done" else " (open)"
            out.append(f"    {i['id']}{tag} :{i['status']}, {i['start']}, {i['end']}")
    out.append("```")
    (GRAPH / "GANTT.md").write_text("\n".join(out) + "\n", encoding="utf-8")
    print(f"[wbs_gantt] wrote {GRAPH/'GANTT.md'} ({len(items)} items; "
          f"done={sum(1 for i in items if i['status']=='done')} "
          f"active={sum(1 for i in items if i['status']=='active')})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
