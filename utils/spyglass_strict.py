#!/usr/bin/env python3
"""spyglass_strict.py — 把 SpyGlass lint 结果按「综合友好性」严格口径分诊。

为什么存在
    `bb-invoke-spyglass` 产出的是原始违规清单（`errors[]/warnings[]/infos[]`）。
    清单里的数字本身不是结论：本仓 2026-12-02 实测 `lint/lint_functional_rtl` 报
    136 条 `SYNTH_89`，但这些规则里既有「真会综合出 latch / 组合环」的硬伤，也有
    「风格建议」。用户口径是**严格、盯综合友好**（避免对综合不友好的编码风格），
    所以需要一份**固定规则家族 → 阻断/记录**的判据，并且可逐条挂理由豁免。

用法
    uv run --no-project python utils/spyglass_strict.py \
        --report designs/openpif_func/lint/lint_<stamp>_spyglass.json \
        [--waivers utils/spyglass_waivers.txt] [--out reports/.../spyglass-strict-<date>.md]

退出码
    0 = 无未豁免的严格违规（strict_pass=true）
    1 = 存在未豁免的严格违规（strict_pass=false）
    2 = 输入不可用（文件缺失/JSON 解析失败/工具本身 abort，即 valid=false 且无违规）
"""

from __future__ import annotations

import argparse
import json
import sys
from collections import Counter
from pathlib import Path

# 规则家族 → 为什么阻断（都直接对应「综合结果与 RTL 意图不一致」）
STRICT_FAMILIES = [
    ("InferLatch", "推断出锁存器（always_comb 分支不完备）"),
    ("SYNTH_", "综合行为与 RTL 不一致（always 类型/mux 推断/位宽等）"),
    ("W164", "组合逻辑环 / 敏感表不完备"),
    ("W415", "输出无负载（死逻辑，综合后被优化掉）"),
    ("W528", "同一信号多驱动"),
    ("W18", "case 语句不完备（隐含 latch 风险）"),
    ("STARC05", "STARC 综合友好性规则族"),
]


def load_waivers(path: Path | None) -> list[tuple[str, str, str]]:
    """waivers 行格式：rule<TAB>path_substring<TAB>reason（# 开头为注释）。"""
    if not path or not path.is_file():
        return []
    out = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        out.append((parts[0], parts[1], parts[2]))
    return out


def family_of(rule: str) -> tuple[str, str] | None:
    for fam, why in STRICT_FAMILIES:
        if rule.startswith(fam):
            return fam, why
    return None


def waived(rule: str, file: str, waivers: list[tuple[str, str, str]]) -> str | None:
    for wrule, wpath, reason in waivers:
        if rule != wrule:
            continue
        if wpath and wpath not in file:
            continue
        return reason
    return None


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="SpyGlass 综合友好性严格分诊")
    ap.add_argument("--report", required=True, type=Path, help="bb-invoke-spyglass 产出的 JSON")
    ap.add_argument("--waivers", type=Path, default=Path("utils/spyglass_waivers.txt"))
    ap.add_argument("--out", type=Path, default=None, help="写 Markdown 报告")
    a = ap.parse_args(argv)

    if not a.report.is_file():
        print(f"spyglass_strict: 报告不存在：{a.report}", file=sys.stderr)
        return 2
    try:
        doc = json.loads(a.report.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        print(f"spyglass_strict: JSON 解析失败：{exc}", file=sys.stderr)
        return 2

    tool_ok = bool(doc.get("valid"))
    items = []
    for sev_key in ("errors", "warnings", "infos"):
        for it in doc.get(sev_key) or []:
            sev = (it.get("severity") or "").lower()
            if sev in ("info",):
                continue
            fam = family_of(it.get("rule") or "")
            if not fam:
                continue
            items.append((fam[0], fam[1], it))

    waivers = load_waivers(a.waivers)
    blocked, excused = [], []
    for fam, why, it in items:
        rule = it.get("rule") or "?"
        fpath = str(it.get("file") or it.get("reported_file") or "?")
        reason = waived(rule, fpath, waivers)
        row = {
            "rule": rule,
            "family": fam,
            "why": why,
            "file": fpath,
            "line": it.get("line"),
            "msg": (it.get("msg") or "")[:160],
        }
        (excused if reason else blocked).append({**row, "waiver": reason})

    verdict = "PASS" if tool_ok and not blocked else "FAIL"
    counted = Counter(r["family"] for r in blocked)

    lines = [
        "# SpyGlass 综合友好性严格分诊",
        "",
        f"- 报告：`{a.report}`",
        f"- 工具有效：**{'true' if tool_ok else 'false'}**"
        + ("" if tool_ok else "（`valid=false` ⇒ 数字不可当结论，先修工具口径/语法）"),
        f"- 严格族违规（未豁免）：**{len(blocked)}**；已豁免：{len(excused)}",
        f"- **verdict：{verdict}**",
        "",
        "## 按族计数（未豁免）",
        "",
        "| 族 | 计数 | 含义 |",
        "|---|---|---|",
    ]
    for fam, why in STRICT_FAMILIES:
        lines.append(f"| `{fam}` | {counted.get(fam, 0)} | {why} |")
    lines += ["", "## 未豁免明细（前 50）", "", "| 规则 | 文件:行 | 消息 |", "|---|---|---|"]
    for r in blocked[:50]:
        lines.append(f"| `{r['rule']}` | `{r['file']}:{r['line']}` | {r['msg']} |")
    if excused:
        lines += ["", "## 已豁免", "", "| 规则 | 文件:行 | 理由 |", "|---|---|---|"]
        for r in excused[:50]:
            lines.append(f"| `{r['rule']}` | `{r['file']}:{r['line']}` | {r['waiver']} |")

    text = "\n".join(lines) + "\n"
    if a.out:
        a.out.parent.mkdir(parents=True, exist_ok=True)
        a.out.write_text(text, encoding="utf-8")
    print(f"spyglass_strict: verdict={verdict} strict={len(blocked)} waived={len(excused)} tool_ok={tool_ok}")
    return 0 if verdict == "PASS" else 1


if __name__ == "__main__":
    raise SystemExit(main())
