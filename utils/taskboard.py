#!/usr/bin/env python3
"""taskboard.py — 生成实时任务板（plan/ongoing/taskboard.md）

数据源（全部只读）:
  plan/ongoing/ledger_review.tsv   评审/集成缺陷台账（open 行 = 阻塞/待办）
  plan/ongoing/ledger_split.tsv    文件拆分任务
  plan/goal.tsv                    SC 门禁状态
  logs/rtl_core/latest/result.json CoreMark/ELF 最近结果
  logs/synth/latest/summary.md     综合最近结果（若存在）

用法: python3 utils/taskboard.py [--out PATH]
"""
import argparse
import json
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent


def read_tsv(p):
    p = ROOT / p
    if not p.exists():
        return []
    lines = p.read_text(encoding="utf-8").splitlines()
    if not lines:
        return []
    hdr = lines[0].split("\t")
    return [dict(zip(hdr, ln.split("\t"))) for ln in lines[1:] if ln.strip()]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="plan/ongoing/taskboard.md")
    ap.add_argument("--todo", action="store_true",
                    help="只打印建议加入 omp todo 的清单（不写文件）")
    args = ap.parse_args()

    # 台账列自 2026-12 起为：id severity slug file_line description owner status [repro]，
    # 而首行 header 仍是 5 列旧名 ⇒ 按位置归一化（否则 status 会错读成 owner）。
    _rev_lines = (ROOT / "plan/ongoing/ledger_review.tsv").read_text(encoding="utf-8").splitlines()
    rev = []
    for ln in _rev_lines:
        if not ln.strip():
            continue
        f = ln.split("\t")
        if f[0].startswith("id") and f[1].startswith("severity"):
            continue
        rev.append({
            "id": f[0],
            "severity": f[1] if len(f) > 1 else "",
            "file_line": f[2] if len(f) > 2 else "",
            "issue": f[3] if len(f) > 3 else "",
            "owner": f[4] if len(f) > 4 and len(f) > 5 else "",
            "status": (f[5] if len(f) > 5 else (f[4] if len(f) > 4 else "")),
        })
    spl = read_tsv("plan/ongoing/ledger_split.tsv")
    goal = read_tsv("plan/goal.tsv")

    def _st_norm(r):
        v = (r.get("status") or "").strip().lower().rstrip("!")
        return v.replace(" ", "_")
    OPEN_STATES = {"open", "open_", "in_progress", "in-progress", "blocked", "partial", "not-achieved", "todo"}
    open_rev = [r for r in rev if _st_norm(r) in OPEN_STATES]
    _st_unknown = sorted({_st_norm(r) for r in rev} - OPEN_STATES
                         - {"fixed", "done", "closed", "verified", "decided", "superseded", "waived", "keep"})
    _sev_norm = lambda r: (r.get("severity") or "").strip().lower().rstrip("?")
    blockers = [r for r in open_rev if _sev_norm(r) in ("blocker", "critical")]
    majors = [r for r in open_rev if _sev_norm(r) == "major"]
    minors = [r for r in open_rev if _sev_norm(r) == "minor"]
    open_spl = [r for r in spl if r.get("status") != "done"]
    open_sc = [r for r in goal if r.get("status") not in ("pass", "waived")]
    unclassified = [r for r in open_rev if _sev_norm(r) not in ("blocker", "critical", "major", "minor")]
    from collections import Counter as _C
    _dist = _C((_sev_norm(r), (r.get("status") or "").strip().lower()) for r in open_rev)

    core = {}
    # 优先取真实性能结果（run_coremark 产物），smoke 结果只作兜底
    for cand in ("logs/perf/rtl/latest/coremark.json",
                 "logs/rtl_core/latest/result.json"):
        p = ROOT / cand
        if p.exists():
            try:
                core = json.loads(p.read_text())
                core.setdefault("status", core.get("status", "pass" if core.get("crc_ok") else "fail"))
                core.setdefault("reason", "coremark")
                core.setdefault("tohost_hex", hex(core.get("tohost", 0)))
                core.setdefault("mcause", core.get("mcause", 0))
                break
            except Exception:
                core = {}

    if args.todo:
        def line(r, kind):
            print(f"- [ ] {r.get('id')} [{kind}] {r.get('issue','')[:110]} (owner {r.get('owner')})")
        print("# 建议 todo（从台账派生，按 severity 排序）")
        for r in blockers:
            line(r, "blocker")
        for r in majors:
            line(r, "major")
        for r in open_spl:
            print(f"- [ ] {r.get('id')} [split] {r.get('file')} -> {r.get('evidence','')[:90]} (owner {r.get('owner')})")
        for r in minors[:5]:
            line(r, "minor")
        return

    out = []
    out.append("# OpenPif（原 OPENPIF）实时任务板（自动生成）")
    out.append("")
    out.append("> 由 `utils/taskboard.py` 从台账/门禁/最近结果生成；不要手改。"
               "运行时视图用 `proc://` / `agent://<id>`。")
    out.append("")
    if core:
        out.append("## 最近 CoreMark/ELF 结果")
        out.append("")
        out.append(f"- status={core.get('status')} reason={core.get('reason')} "
                   f"retired={core.get('retired')} cycles={core.get('cycles')} "
                   f"ipc={core.get('ipc')} tohost={core.get('tohost_hex')} mcause={core.get('mcause')}")
        out.append("")

    def table(title, rows, cols, names=None, limit=None):
        out.append(f"## {title}（{len(rows)}）")
        out.append("")
        if not rows:
            out.append("- 无")
            out.append("")
            return
        names = names or cols
        out.append("| " + " | ".join(names) + " |")
        out.append("|" + "|".join(["---"] * len(cols)) + "|")
        for r in rows[:limit] if limit else rows:
            out.append("| " + " | ".join(str(r.get(c, "")).replace("|", "/") for c in cols) + " |")
        out.append("")

    table("阻塞（blocker open）", blockers, ["id", "file_line", "issue", "owner"], limit=30)
    table("主要待办（major open）", majors, ["id", "issue", "owner"], limit=20)
    table("次要待办（minor open）", minors, ["id", "issue", "owner"], limit=20)
    table("文件拆分队列", open_spl, ["id", "file", "baseline_lines", "owner", "status"], limit=20)
    table("SC 门禁未通过", open_sc, ["id", "statement", "status"], limit=40)
    # 旧行把「领域标签」写在 severity 列（perf/timing/verif…），按标签汇总而不是逐行铺开
    _unc_rows = [{"severity": k, "count": v}
                 for k, v in sorted(_C(_sev_norm(r) for r in unclassified).items(),
                                    key=lambda kv: -kv[1])]
    table("未归类待办（severity 列为领域标签，按标签计数；明细见台账）", _unc_rows,
          ["severity", "count"], names=["severity/领域", "open 行数"], limit=40)
    out.append("## 综合最近结果")
    out.append("")
    cands = sorted((ROOT / "logs/synth").glob("*/summary.md"),
                   key=lambda q: q.stat().st_mtime, reverse=True)
    if cands:
        out.append(f"> 源：`{cands[0].relative_to(ROOT)}`（最近一份；非 latest 软链）")
        out.append("")
        txt = cands[0].read_text(encoding="utf-8", errors="replace").splitlines()
        out.extend(txt[:25])
    else:
        out.append("- 无可用 `logs/synth/*/summary.md`")
    out.append("")

    dst = ROOT / args.out
    dst.write_text("\n".join(out) + "\n", encoding="utf-8")
    print(f"wrote {dst} (blockers={len(blockers)} major={len(majors)} minor={len(minors)} splits={len(open_spl)} unclassified={len(unclassified)})")
    print("[dist] severity/status:", dict(sorted(_dist.items(), key=lambda kv: (-kv[1], kv[0]))))
    if _st_unknown:
        print(f"[dist] unknown status values: {len(_st_unknown)} distinct (前 5: {_st_unknown[:5]})")


if __name__ == "__main__":
    main()
