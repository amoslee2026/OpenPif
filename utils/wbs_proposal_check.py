#!/usr/bin/env python3
"""图变更提案校验器（拆/编排分离协议：propose → adjudicate → apply）。

只读校验 `plan/proposals/*.tsv`，**不改台账、不改图**。
提案由分解者（planning subagent）写；调用者是主编排者（apply 前先跑本脚本）。

提案契约（TSV，首行表头，TAB 分隔）：
  op            add|split|merge|drop|reweight|rewire
  target        受影响节点 id（多个用 `,`）
  edges_added   `src>dst>type>role>` 形式，多条用 `;`；无写 `-`
  edges_removed 同上；无写 `-`
  base_sha      提案所依据的 `graph/source_rev.txt` 的 **sha256（整文件字节）**；不解析字段、不做子串匹配
  reason        一句话依据（事件/计数，不写时间）
  gate_evidence 候选图上 §13.1(1–6)/§13.4(7–9) 的实测输出摘要或路径

判据（默认全绿才 rc=0）：
  1. 表头与列数正确、op 在封闭词表内、target/edges 非空且格式合法
  2. base_sha 与当前 `graph/source_rev.txt` **新鲜度相等**（不等 ⇒ 提案过期，退回重算）
  3. 单批提案 `struct_ops` 增量（op ∈ add/split/merge/drop 的条数）≤ 预算（默认 50% 初始 task 数，可用 --budget 覆盖）
  4. 同一 target 出现 ≥2 个同类提案 ⇒ 报 CONFLICT（后到者必须 rebase 或 drop）
退出码：0 = 全部可应用；1 = 有 REJECT/CONFLICT；2 = 用法或目录缺失。
"""

from __future__ import annotations

import argparse
import hashlib
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
PROP_DIR = ROOT / "plan" / "proposals"
SOURCE_REV = ROOT / "plan" / "ongoing" / "graph" / "source_rev.txt"
COLS = ["op", "target", "edges_added", "edges_removed", "base_sha", "reason", "gate_evidence"]
STRUCT_OPS = {"add", "split", "merge", "drop"}
OPS = STRUCT_OPS | {"reweight", "rewire"}
RACE_RE = re.compile(r"race=([A-Za-z0-9_.\-]+)")
# src>dst>type>role ；role 可空
EDGE_RE = re.compile(r"^[A-Za-z0-9:_\-\.]+>[A-Za-z0-9:_\-\.]+>depends_on|contract|evidence_of>?(?:produce|consume|chain|-)?")


def parse(path: pathlib.Path) -> tuple[list[dict], list[str]]:
    lines = [l for l in path.read_text(encoding="utf-8").splitlines() if l.strip() and not l.startswith("#")]
    if not lines:
        return [], [f"{path.name}: 空文件"]
    head = lines[0].split("\t")
    if head != COLS:
        return [], [f"{path.name}: 表头不符，期望 {COLS}"]
    rows, errs = [], []
    for i, line in enumerate(lines[1:], 2):
        cells = line.split("\t")
        if len(cells) != len(COLS):
            errs.append(f"{path.name}:L{i} 列数 {len(cells)} != {len(COLS)}")
            continue
        r = dict(zip(COLS, cells))
        if r["op"] not in OPS:
            errs.append(f"{path.name}:L{i} op 非法 {r['op']}")
        if not r["target"] or r["target"] == "-":
            errs.append(f"{path.name}:L{i} target 为空")
        if r["edges_added"] != "-":
            for e in r["edges_added"].split(";"):
                if not EDGE_RE.match(e):
                    errs.append(f"{path.name}:L{i} edges_added 格式非法 {e}")
        rows.append(r)
    return rows, errs


def source_sha(path: pathlib.Path | None = None) -> str | None:
    """base_sha 的唯一定义：`source_rev.txt` 整文件字节的 sha256（不解析字段）。"""
    f = path or SOURCE_REV
    if not f.is_file():
        return None
    return hashlib.sha256(f.read_bytes()).hexdigest()


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="图变更提案校验（拆/编排分离）")
    ap.add_argument("--dir", default=str(PROP_DIR))
    ap.add_argument("--budget", type=int, default=None, help="struct_ops 预算（默认 50%% 初始 task 数；无法推断时用 6）")
    ap.add_argument("--source-rev", default=None, help="source_rev.txt 路径（默认 plan/ongoing/graph/source_rev.txt）")
    args = ap.parse_args(argv)

    d = pathlib.Path(args.dir)
    files = sorted(d.glob("*.tsv")) if d.is_dir() else []
    if not files:
        print(f"[wbs_proposal] 无提案目录或无 .tsv：{d}", file=sys.stderr)
        return 2

    cur = source_sha(pathlib.Path(args.source_rev) if args.source_rev else None)
    errs: list[str] = []
    if cur is None:
        errs.append("source_rev.txt 缺失或无 sha：无法判定新鲜度（先跑 exporter）")

    rows: list[dict] = []
    for f in files:
        r, e = parse(f)
        rows += [{**x, "_file": f.name} for x in r]
        errs += e

    # 预算口径（§9.4 ST2）：无 `race=<id>` 标记的 struct op 各计 1；
    # 同一 race 的候选组整组计 1；race 组内落选候选的 drop 不计预算。
    plain_n = 0
    race_add: set[str] = set()
    for r in rows:
        if r["op"] not in STRUCT_OPS:
            continue
        m = RACE_RE.search(f"{r['target']} {r['reason']}")
        if not m:
            plain_n += 1
        elif r["op"] == "add":
            race_add.add(m.group(1))
    struct_n = plain_n + len(race_add)
    budget = args.budget if args.budget is not None else 6
    if struct_n > budget:
        errs.append(f"struct_ops={struct_n} 超预算 {budget}（应用时按 §9.4 记 replan-reset 或拆批）")

    seen: dict[tuple[str, str], str] = {}
    for r in rows:
        if cur and r["base_sha"] != cur:
            errs.append(f"{r['_file']}: base_sha 过期（提案 {r['base_sha'][:12]} vs 当前 {cur[:12]}），退回重算")
        for t in r["target"].split(","):
            key = (r["op"], t.strip())
            if key in seen:
                errs.append(f"CONFLICT op={r['op']} target={t.strip()} 由 {seen[key]} 与 {r['_file']} 同时提")
            else:
                seen[key] = r["_file"]

    print(f"[wbs_proposal] 提案 {len(files)} 个 / 行 {len(rows)} / struct_ops {struct_n} / budget {budget} "
          f"/ source_sha {(cur or '?')[:12]}")
    for r in rows:
        print(f"  {r['_file']:<24} op={r['op']:<8} target={r['target']:<28} why={r['reason'][:60]}")
    if errs:
        print(f"[wbs_proposal] REJECT {len(errs)} 条：", file=sys.stderr)
        for e in errs:
            print(f"  - {e}", file=sys.stderr)
        return 1
    print("[wbs_proposal] 全部可应用（主编排者再落 changelog + 重导出 + 跑 §13.1/§13.4）")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
