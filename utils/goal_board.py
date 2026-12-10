#!/usr/bin/env python3
"""goal_board.py —— 把 `plan/ongoing/goal.tsv` 的 11 条 SC 一次性跑到"可判"状态。

与 `goal_check.py` 的分工：
- `goal_check --verify`：只校验台账 schema/证据完整性（秒级，不判达成）；
- `goal_check --run`：签核用，逐条跑 check_cmd；
- **本脚本**：日常巡检用。逐条跑 check_cmd（带超时），把结果 + **证据新鲜度** + **负责人** 打成一张表，
  并列出"红了但没人负责"的条目（这是唯一需要人介入的信号）。

用法：
    uv run --no-project python utils/goal_board.py                # 跑全部 SC
    uv run --no-project python utils/goal_board.py --only SC-1-02,SC-1-11
    uv run --no-project python utils/goal_board.py --timeout 60
输出：终端表 + `plan/ongoing/goal_board.md`（供人读与 diff）。
退出码：0 = 全绿且无未归属红项；1 = 有红项；2 = 台账读不了。
"""
from __future__ import annotations

import argparse
import csv
import datetime as dt
import io
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
# 路径适配（2026-11-29）：payload sync（a5eebde5d）后台账唯一正确路径是 `plan/goal.tsv`
# （`utils/goal_check.py` 的 `_guard_wrong_path()` 明确禁止 `plan/ongoing/goal.tsv`）；
# 老路径仅作旧检出的兜底。
_GOAL_CANDIDATES = (ROOT / "plan" / "goal.tsv", ROOT / "plan" / "ongoing" / "goal.tsv")
GOAL = next((p for p in _GOAL_CANDIDATES if p.is_file()), _GOAL_CANDIDATES[0])
OUT = ROOT / "plan" / "ongoing" / "goal_board.md"

# SC → 负责的工作线（无人认领的红项要在报告里单列，这才是「补齐缺口」的入口）
OWNER = {
    "SC-1-01": "W11 回归（SharedSimv 落地后跑全量 100 例）",
    "SC-1-02": "W11 回归（同指纹上重跑 unit 56 套）",
    "SC-1-03": "official TB（已绿，保持）",
    "SC-1-04": "ACT4/RISCOF（已绿，保持）",
    "SC-1-05": "K-W12 boot（时基对齐 → 续跑）",
    "SC-1-06": "lint（保持 errors=0）",
    "SC-1-07": "VCS 全树编译（保持 rc=0）",
    "SC-1-08": "覆盖率（waived，仅报告参考）",
    "SC-1-09": "FE-F1 / 缺口台账（Fe4Wide + FetchMmu）",
    "SC-1-10": "DC 综合（synth gate G1–G7）",
    "SC-1-11": "性能（CoreMark ≥2.0，Fe4Wide/FetchMmu 收口后）",
}


def rows() -> list[dict]:
    """读 `goal.tsv`：**CSV/TSV 语义，与 `utils/goal_check.py` 的 `csv.DictReader` 同口径**。

    2026-11-29 修复：原实现用 `line.split("\\t")` 裸切、不解 CSV 引号 ⇒ 台账里形如
    `"test -f … && jq -e '.x==""PASS""' …"` 的 `check_cmd` 会把外层引号一起交给 `bash -c`，
    直接 rc=127（`command not found`），使这些 SC 结构性无法变绿；`goal_check.py --run`
    因走 `csv.DictReader` 没有该问题。台账本身是合法 CSV 转义，不改台账。
    字段仍按**表头名**取值（不硬编码列号）。
    """
    if not GOAL.is_file():
        return []
    # 逐行丢弃空行与 `#` 注释后再交给 csv（保持与旧实现一致的行级跳过；台账单元格内无换行）
    lines = [ln for ln in GOAL.read_text(encoding="utf-8", errors="ignore").splitlines()
             if ln.strip() and not ln.lstrip().startswith("#")]
    out = []
    hdr = None
    for f in csv.reader(io.StringIO("\n".join(lines)), delimiter="\t"):
        if hdr is None:
            hdr = f
            continue
        if len(f) < len(hdr):
            continue
        out.append(dict(zip(hdr, f)))
    return out


def run(r: dict, timeout: int) -> tuple[bool, str]:
    cmd = r.get("check_cmd", "-").strip()
    if not cmd or cmd == "-":
        return True, "skip(no cmd)"
    try:
        p = subprocess.run(cmd, shell=True, executable="/bin/bash", cwd=ROOT,
                           capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return False, f"timeout>{timeout}s"
    tail = [x.strip() for x in (p.stdout + p.stderr).splitlines() if x.strip()]
    return p.returncode == 0, (tail[-1][:140] if tail else f"rc={p.returncode}")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--timeout", type=int, default=120)
    a = ap.parse_args(argv)

    rs = [r for r in rows() if not r.get("id", "").startswith("G-")]  # G 行是 Goal 汇总，不单独跑
    if not rs:
        print(f"读不到 {GOAL}")
        return 2
    want = {s.strip() for s in a.only.split(",") if s.strip()}
    if want:
        rs = [r for r in rs if r.get("id") in want]

    table, reds = [], []
    for r in rs:
        sid = r.get("id", "?")
        status = r.get("status", "?")
        if status in ("waived", "abandoned"):
            table.append((sid, status, "waived", "—", OWNER.get(sid, "-")))
            continue
        ok, note = run(r, a.timeout)
        verdict = "GREEN" if ok else "RED"
        table.append((sid, status, verdict, note, OWNER.get(sid, "-")))
        if not ok:
            reds.append((sid, r.get("statement", "")[:80], note, OWNER.get(sid, "**无人认领**")))

    w = max(len(t[0]) for t in table) + 1
    print(f"{'SC':<{w}} {'台账':<9} {'实测':<7} {'负责线'}")
    print("-" * 100)
    for sid, st, v, note, own in table:
        print(f"{sid:<{w}} {st:<9} {v:<7} {own}")
        if v == "RED":
            print(f"{'':<{w}}   ↳ {note}")

    stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    lines = [f"# Goal board（{stamp}）", "",
             f"- 来源：`plan/ongoing/goal.tsv`；超时 {a.timeout}s/条",
             f"- 绿 {sum(1 for t in table if t[2] in ('GREEN','waived'))} / 共 {len(table)}", "",
             "| SC | 台账状态 | 实测 | 负责线 | 备注 |", "|---|---|---|---|---|"]
    for sid, st, v, note, own in table:
        lines.append(f"| {sid} | {st} | {v} | {own} | {note} |")
    if reds:
        lines += ["", "## 红项（需要动工作，不是改台账）", ""]
        for sid, stmt, note, own in reds:
            lines.append(f"- **{sid}** — {stmt}…（负责：{own}）")
    OUT.write_text("\n".join(lines) + "\n")
    print(f"\n[board] 已写 {OUT.relative_to(ROOT)}；红项 {len(reds)} 条")
    return 0 if not reds else 1


if __name__ == "__main__":
    sys.exit(main())
