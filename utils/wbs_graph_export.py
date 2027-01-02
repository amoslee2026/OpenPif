#!/usr/bin/env python3
"""WBS 图导出器：从台账导出 `plan/ongoing/graph/{nodes.tsv,edges.tsv,source_rev.txt,crit_path.sha256}`。

口径见 `docs/wbs-flow-graph/07-contract.md §14.3`。**只读台账，派生可重建**；幂等（同源 ⇒ 同输出）。

输入（存在才读）：
  plan/ongoing/goal.tsv           G/SC 行 → goal / criterion 节点
  plan/ongoing/wbs.md             §2 track 表（owner/文件域/gate/依赖）、§3 K 索引（任务卡）
  plan/ongoing/task_status.tsv    状态/owner 覆盖
输出：4 个派生文件 + stdout 统计与**未闭合项警告**（缺 produce 边的 artifact、无证据的 criterion 等）。
退出码：0 = 已导出（允许带警告）；1 = 台账结构不可解析；2 = 缺输入。
"""

from __future__ import annotations

import argparse
import hashlib
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
LEDGER = ROOT / "plan" / "ongoing"
OUT = LEDGER / "graph"
NODE_COLS = ["id", "kind", "parent", "title", "status", "owner", "file_domains", "weight",
             "gate_cmd", "evidence", "evidence_rev", "layer", "on_crit_path", "dispatches",
             "last_touched_round", "note"]
EDGE_COLS = ["src", "dst", "type", "role", "contract_key", "approved_by", "evidence", "view", "note"]
GOAL_COLS = ["id", "parent", "statement", "check_cmd", "producer_cmd", "evidence", "evidence_rev",
             "status", "last_check", "waiver"]


def sha(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def read_goal() -> tuple[list[dict], list[str]]:
    p = LEDGER / "goal.tsv"
    if not p.is_file():
        p = ROOT / "plan" / "goal.tsv"   # 本仓真正落点是 plan/goal.tsv（2026-12-09 兼容）
    if not p.is_file():
        return [], [f"缺 {p}"]
    rows, errs, header = [], [], None
    for i, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        cells = line.split("\t")
        if header is None:
            header = cells
            if header[: len(GOAL_COLS)] != GOAL_COLS:
                errs.append(f"goal.tsv 表头不符：{header[:10]}")
            continue
        if len(cells) < len(GOAL_COLS):
            errs.append(f"goal.tsv:L{i} 列数 {len(cells)}")
            continue
        # 按表头名映射（本仓 goal.tsv 含 `milestone` 列，位置与 GOAL_COLS 不同）
        rec = {k: v.strip() for k, v in zip(header, cells)}
        rec.setdefault("milestone", "-")
        rows.append({k: rec.get(k, "") for k in GOAL_COLS})
    return rows, errs


def md_rows(text: str, prefix: str) -> list[list[str]]:
    """取 markdown 表格中以 `| <prefix>` 开头的行，返回去空白后的单元格列表。"""
    out = []
    for line in text.splitlines():
        s = line.strip()
        if not s.startswith("|"):
            continue
        cells = [c.strip().strip("`").strip() for c in s.strip("|").split("|")]
        if cells and cells[0].replace("*", "").startswith(prefix):
            out.append([c.replace("**", "").strip() for c in cells])
    return out


def domains(cell: str) -> str:
    parts = [x.strip().strip("`") for x in re.split(r"[、,，;；]", cell) if x.strip()]
    return ";".join(parts) if parts else "-"


def read_status() -> dict[str, dict]:
    p = LEDGER / "task_status.tsv"
    if not p.is_file():
        return {}
    header, out = None, {}
    for line in p.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        cells = [c.strip() for c in line.split("\t")]
        if header is None:
            header = cells
            continue
        r = dict(zip(header, cells))
        tid = r.get("task_id") or r.get("id") or r.get("K-id")
        if tid:
            # task_status.tsv 的列名是 `state`，exporter 其余代码读 `status` ⇒ 统一别名
            if "status" not in r and "state" in r:
                r["status"] = r["state"]
            out[tid] = r
    return out


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="WBS 图导出（goal.tsv + wbs.md → graph/*.tsv）")
    ap.add_argument("--out", default=str(OUT))
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args(argv)

    out = pathlib.Path(args.out)
    goals, errs = read_goal()
    if not goals:
        print(f"[wbs_export] 无可用 goal.tsv 行：{errs or '空'}", file=sys.stderr)
        return 2
    wbs = LEDGER / "wbs.md"
    if not wbs.is_file():
        print(f"[wbs_export] 缺 {wbs}", file=sys.stderr)
        return 2
    wtext = wbs.read_text(encoding="utf-8")
    status_map = read_status()

    nodes: list[dict] = []
    edges: list[dict] = []
    warn: list[str] = []

    def node(**kw) -> None:
        nodes.append({c: kw.get(c, "-") for c in NODE_COLS})

    # 1) goal / criterion
    for g in goals:
        if g["id"].startswith("G-"):
            node(id=g["id"], kind="goal", parent="-", title=g["statement"][:80], status=g["status"],
                 gate_cmd=g["check_cmd"], evidence=g["evidence"], evidence_rev=g["evidence_rev"],
                 weight="1", note="-")
    for g in goals:
        if g["id"].startswith("SC-"):
            node(id=g["id"], kind="criterion", parent=g["parent"], title=g["statement"][:80],
                 status=g["status"], gate_cmd=g["check_cmd"], evidence=g["evidence"],
                 evidence_rev=g["evidence_rev"], weight="1", note="")
    # 2) track → task 节点
    tracks: dict[str, dict] = {}
    for cells in md_rows(wtext, "T-"):
        if len(cells) < 6:
            continue
        tid, owner, dom, _deliv, gate, dep = cells[:6]
        tracks[tid] = {"owner": owner, "domains": domains(dom), "gate": gate, "dep": dep}
    krows = md_rows(wtext, "K-")
    for cells in krows:
        if len(cells) < 5 or cells[0] in {"K-id", "id"} or cells[2].lower() == "owner":
            continue  # 表头行
        kid, title, owner, crit, _win = cells[:5]
        tid = "T-" + kid.split("T-", 1)[1].rsplit("-", 1)[0] if "T-" in kid else "-"
        track = tracks.get(tid, {})
        st = status_map.get(kid, {})
        state = st.get("status") or ("done" if "done" in crit else "planned")
        node(id=kid, kind="task", parent=tid, title=title[:80], status=state,
             owner=st.get("owner") or owner or track.get("owner", "-"),
             file_domains=track.get("domains", "-"), weight="1",
             gate_cmd=track.get("gate") or crit, evidence=st.get("evidence", "-"),
             evidence_rev=st.get("evidence_rev", "-"), dispatches=st.get("dispatches", "0"),
             note=f"track:{tid}")
    # 3) artifact：来自 criterion 的 evidence 路径（可被 evidence_of 引用）
    for g in goals:
        if not g["id"].startswith("SC-") or g["evidence"] in {"-", ""}:
            continue
        art = "art:" + re.sub(r"[^0-9A-Za-z]+", "_", g["evidence"]).strip("_")[:48]
        if not any(n["id"] == art for n in nodes):
            node(id=art, kind="artifact", parent="-", title=g["evidence"][:80], status="done",
                 evidence=g["evidence"], evidence_rev=g["evidence_rev"], weight="1", note="")
        edges.append({"src": art, "dst": g["id"], "type": "evidence_of", "role": "-",
                      "contract_key": "-", "approved_by": "-", "evidence": g["evidence"],
                      "view": "verify", "note": ""})
        warn.append(f"artifact {art} 无 produce 入边（§13.1 检查 2b 会红）：wbs.md 未声明产物产出方")

    # 3b) 可选 artifacts.tsv：声明产物产出方/消费者（artifact\tproducer\tconsumers）
    amap = LEDGER / "graph" / "artifacts.tsv"
    if amap.is_file():
        for i, line in enumerate(amap.read_text(encoding="utf-8").splitlines(), 1):
            if not line.strip() or line.startswith("#") or line.startswith("artifact\t"):
                continue
            cells = [c.strip() for c in line.split("\t")]
            if len(cells) < 2:
                warn.append(f"artifacts.tsv:L{i} 列数不足")
                continue
            art, prod = cells[0], cells[1]
            cons = [c for c in (cells[2].split(",") if len(cells) > 2 else []) if c and c != "-"]
            if not any(n["id"] == art for n in nodes):
                node(id=art, kind="artifact", parent=prod, title=art, status="done",
                     evidence=art.replace("art:", ""), weight="1", note="")
            edges.append({"src": prod, "dst": art, "type": "depends_on", "role": "produce",
                          "contract_key": "-", "approved_by": "-", "evidence": "-",
                          "view": "exec", "note": ""})
            for c in cons:
                edges.append({"src": art, "dst": c, "type": "depends_on", "role": "consume",
                              "contract_key": "-", "approved_by": "-", "evidence": "-",
                              "view": "exec", "note": ""})
        # artifacts.tsv 已声明的产物不再报「无 produce 入边」（2026-11-15 修复：
        #   该 warning 原本在 3b 之前生成，补了 artifacts.tsv 也清不掉）
        _declared = {ln.split("\t")[0].strip() for ln in
                     amap.read_text(encoding="utf-8").splitlines()
                     if ln.strip() and not ln.startswith("#")}
        warn = [w for w in warn
                if not any(f"artifact {d} 无 produce 入边" in w for d in _declared)]
    else:
        warn.append("缺 plan/ongoing/graph/artifacts.tsv：artifact 无 producer ⇒ §13.1 检查 2b 必红（补该表即可闭合）")

    # 4) 分层（当前无 task 间边 ⇒ 全 layer 1）
    for n in nodes:
        if n["kind"] == "task":
            n["layer"] = "1"

    # 5) 派生指纹
    srcs = ["goal.tsv", "wbs.md", "task_status.tsv", "worktrees.tsv"]
    snap = "  ".join(f"{s}={sha(LEDGER / s)}" for s in srcs if (LEDGER / s).is_file())
    crit_ids = sorted(n["id"] for n in nodes if n["kind"] == "task" and n["on_crit_path"] == "1")
    crit_hash = hashlib.sha256("\n".join(crit_ids).encode()).hexdigest()

    if args.dry_run:
        print(f"[wbs_export] dry-run: nodes={len(nodes)} edges={len(edges)} srcs={len(snap.split())}")
        return 0

    out.mkdir(parents=True, exist_ok=True)
    (out / "nodes.tsv").write_text(
        "\t".join(NODE_COLS) + "\n" + "".join("\t".join(n[c] for c in NODE_COLS) + "\n" for n in nodes),
        encoding="utf-8")
    (out / "edges.tsv").write_text(
        "\t".join(EDGE_COLS) + "\n" + "".join("\t".join(e[c] for c in EDGE_COLS) + "\n" for e in edges),
        encoding="utf-8")
    (out / "source_rev.txt").write_text(snap + "\n", encoding="utf-8")
    (out / "crit_path.sha256").write_text(crit_hash + "\n", encoding="utf-8")
    base = sha(out / "source_rev.txt")

    kinds: dict[str, int] = {}
    for n in nodes:
        kinds[n["kind"]] = kinds.get(n["kind"], 0) + 1
    print(f"[wbs_export] {out.relative_to(ROOT)}: nodes={len(nodes)} {kinds} edges={len(edges)}")
    print(f"[wbs_export] base_sha={base}  (提案填这个值)  crit_path={crit_hash[:12]}")
    no_ev = [n["id"] for n in nodes if n["kind"] == "criterion" and n["evidence"] in {"-", ""}]
    if no_ev:
        warn.append(f"{len(no_ev)} 条 criterion 无证据（§13.1 检查 2 会红）：{', '.join(no_ev[:8])}")
    unknown_owner = [n["id"] for n in nodes if n["kind"] == "task" and n["owner"] in {"-", ""}]
    if unknown_owner:
        warn.append(f"{len(unknown_owner)} 个 task 无 owner（R3 无法判定）：{', '.join(unknown_owner[:8])}")
    for w in warn:
        print(f"[wbs_export][warn] {w}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
