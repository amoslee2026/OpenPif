#!/usr/bin/env python3
"""按图算「下一批可派 task」（ready 子集）——**唯一实现**（extension 与 eval 都调它）。

判据（对应 `docs/wbs-flow-graph/03-build-schedule.md §6.5/§6.6`）：
  1. `kind=task` 且 `status=planned`
  2. 按 `layer` 升序，同层按 id 字典序
  3. 同批内：`file_domains` 组件级前缀互斥（`R1`）+ `owner` 不同（`R3`）
  4. 上限 `--cap`（默认 6，§11.2 小批派发）
输出：默认人读文本；`--json` 输出 `{batch:[{id,owner,layer,domains,title,gate}], skipped:[{id,why}]}`。
退出码：0 = 正常（batch 可为空）；2 = 图文件缺失/不可解析。
"""

from __future__ import annotations

import argparse
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
NODES = ROOT / "plan" / "ongoing" / "graph" / "nodes.tsv"


def norm(d: str) -> str:
    d = d.strip().rstrip("/")
    return d[:-3] if d.endswith("/**") else d


def conflict(a: list[str], b: list[str]) -> bool:
    for x in a:
        for y in b:
            if x == y or y.startswith(x + "/") or x.startswith(y + "/"):
                return True
    return False


def parse(path: pathlib.Path) -> list[dict]:
    lines = [l for l in path.read_text(encoding="utf-8").splitlines() if l.strip() and not l.startswith("#")]
    if len(lines) < 2:
        return []
    head = lines[0].split("\t")
    idx = {n: i for i, n in enumerate(head)}
    out = []
    for line in lines[1:]:
        c = line.split("\t")
        if len(c) < len(head):
            continue
        if c[idx["kind"]] != "task" or c[idx["status"]] != "planned":
            continue
        out.append({
            "id": c[idx["id"]],
            "owner": c[idx["owner"]],
            "layer": int(c[idx["layer"]] or 1),
            "domains": [norm(d) for d in c[idx["file_domains"]].split(";") if d.strip() and d.strip() != "-"],
            "title": c[idx["title"]],
            "gate": c[idx["gate_cmd"]],
        })
    return out


def select(tasks: list[dict], cap: int) -> tuple[list[dict], list[dict]]:
    tasks.sort(key=lambda t: (t["layer"], t["id"]))
    batch, skipped = [], []
    for t in tasks:
        if len(batch) >= cap:
            skipped.append({"id": t["id"], "why": "cap"})
            continue
        hit = next((b for b in batch if b["owner"] == t["owner"] or conflict(b["domains"], t["domains"])), None)
        if hit:
            skipped.append({"id": t["id"], "why": f"conflict:{hit['id']}"})
            continue
        batch.append(t)
    return batch, skipped


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="算 ready 子集（§6.5）")
    ap.add_argument("--cap", type=int, default=6)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--nodes", default=str(NODES))
    args = ap.parse_args(argv)
    p = pathlib.Path(args.nodes)
    if not p.is_file():
        print(f"[wbs_ready] 缺 {p}（先跑 utils/wbs_graph_export.py）", file=sys.stderr)
        return 2
    tasks = parse(p)
    batch, skipped = select(tasks, max(1, args.cap))
    if args.json:
        print(json.dumps({"batch": batch, "skipped": skipped}, ensure_ascii=False))
        return 0
    print(f"[wbs_ready] planned={len(tasks)} ready={len(batch)} skipped={len(skipped)} cap={args.cap}")
    for i, t in enumerate(batch, 1):
        dom = ";".join(t["domains"]) or "-"
        print(f"  {i}. {t['id']}  owner={t['owner']}  layer={t['layer']}  domains={dom}  gate={t['gate'][:40]}")
    if skipped:
        print("  skipped: " + ", ".join(f"{s['id']}({s['why']})" for s in skipped[:8]))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
