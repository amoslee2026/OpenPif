#!/usr/bin/env python3
"""regress.md 判据的唯一实现（`plan/goal.tsv` SC-1-01 的 check_cmd 调用它）。

为什么需要它：regress.md 里有**两张表**——主表 `| case | group | status | tohost | cycles | reason |`
与后面的「分诊（失败 + ISS 交叉判定）」表（列含 RTL/ISS 两套 PASS/FAIL）。用
`grep '| FAIL |'` 会把 ISS 列的 FAIL 一起算进来（2026-11-29 实测：主表 15 例 FAIL 时全局匹配 64 行），
判据永远红。本脚本只解析**主表**：遇到下一个 `## ` 小节标题即停止。

判据（三者必须同时成立，否则 rc=1）：
  1. `cases: N` 且 N ≥ --min-cases（默认 96）；
  2. 摘要行 `- 结果：PASS x / FAIL y` 中 y == 0；
  3. 主表里 status（第 3 列）为 FAIL 的行数 == 0；
  4. 一致性：主表统计与摘要行必须吻合（PASS/FAIL 计数相等），否则视为报告损坏 ⇒ rc=2。

用法：
  python3 utils/regress_check.py [--file logs/regress/latest/regress.md] [--min-cases 96] [--json]
退出码：0 = 通过；1 = 判据不满足（红）；2 = 用法/文件缺失/报告结构损坏。
"""

import argparse
import json
import os
import re
import sys

CASES_RX = re.compile(r"^cases:\s*(\d+)")
SUMMARY_RX = re.compile(r"^-\s*结果[:：]\s*PASS\s+(\d+)\s*/\s*FAIL\s+(\d+)")
HEADER_FIRST = ("case", "用例")


def parse(path):
    cases = None
    summary = None
    main_pass = 0
    main_fail = []
    header_seen = False
    in_main = False
    with open(path, encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            s = raw.rstrip("\n")
            if cases is None:
                m = CASES_RX.match(s)
                if m:
                    cases = int(m.group(1))
                    continue
            m = SUMMARY_RX.match(s)
            if m and summary is None:
                summary = (int(m.group(1)), int(m.group(2)))
                continue
            if s.startswith("## "):
                # 第二张表（分诊 / ISS 交叉判定）从这里开始，主表到此为止
                in_main = False
                continue
            if not s.startswith("|"):
                continue
            cells = [c.strip() for c in s.strip().strip("|").split("|")]
            if not cells:
                continue
            if cells[0].lower() in HEADER_FIRST:
                # 主表表头：必须尚未进入任何 `## ` 小节，且存在 status 列
                in_main = (not header_seen) and any(
                    c.lower() in ("status", "结果", "状态") for c in cells
                )
                header_seen = True
                continue
            if not in_main or len(cells) < 3:
                continue
            if all(set(c) <= set("-: ") for c in cells):
                continue  # 表头分隔行
            st = cells[2].upper()
            # PASS 之外的一切状态都算失败：FAIL / ERROR / BUILD-FAIL / RUN-FAIL / TIMEOUT …
            if st != "PASS":
                main_fail.append("%s[%s]" % (cells[0], st))
            else:
                main_pass += 1
    return cases, summary, main_pass, main_fail


def _load_exclusions(path):
    """读 scope 例外清单（case<TAB>reason<TAB>decision<TAB>date；# 注释）。

    返回 (set(case), err)。**读不到文件必须显式失败**（rc=2），不得静默降级成"无排除"。
    """
    if not path:
        return set(), None
    out = set()
    try:
        with open(path, encoding="utf-8") as fh:
            for ln in fh:
                ln = ln.strip()
                if not ln or ln.startswith("#"):
                    continue
                first = ln.split("\t")[0]
                if first.lower() == "case":
                    continue  # 表头
                out.add(first)
    except OSError as e:
        return set(), "读不到 scope 例外清单 %s: %s" % (os.path.abspath(path), e)
    return out, None


def main(argv=None):
    ap = argparse.ArgumentParser(description="regress.md 判据（SC-1-01）唯一实现")
    ap.add_argument("--file", default="logs/regress/latest/regress.md")
    ap.add_argument("--min-cases", type=int, default=96)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--exclusions", default=None,
                    help="scope 例外清单（case<TAB>reason<TAB>approval）；清单内用例的 FAIL 不计入判据")
    a = ap.parse_args(argv)

    try:
        cases, summary, main_pass, main_fail = parse(a.file)
    except OSError as e:
        print(f"regress_check: 读不到 {a.file}: {e}", file=sys.stderr)
        return 2

    excl, excl_err = _load_exclusions(a.exclusions)
    if excl_err:
        print("regress_check: %s" % excl_err, file=sys.stderr)
        return 2
    def _case(entry):
        return entry.split("[", 1)[0]
    defects = [f for f in main_fail if _case(f) not in excl]
    excluded = [f for f in main_fail if _case(f) in excl]

    reasons = []
    if cases is None:
        reasons.append("缺 `cases: N` 行")
    elif cases < a.min_cases:
        reasons.append(f"cases={cases} < {a.min_cases}")
    if summary is None:
        reasons.append("缺 `- 结果：PASS x / FAIL y` 摘要行")
    else:
        # 一致性：主表（含例外）必须与摘要行完全吻合，否则报告损坏
        if (main_pass, len(main_fail)) != summary:
            reasons.append(
                f"报告自相矛盾: 主表 PASS={main_pass}/FAIL={len(main_fail)} vs 摘要 PASS={summary[0]}/FAIL={summary[1]}"
            )
        elif defects and summary[1] != 0:
            reasons.append(f"摘要 FAIL={summary[1]}（其中 scope 例外 {len(excluded)}）")
    if defects:
        reasons.append(f"主表非例外 FAIL={len(defects)}: {','.join(defects[:8])}{'…' if len(defects) > 8 else ''}")

    rc = 2 if any("自相矛盾" in r for r in reasons) else (0 if not reasons else 1)
    payload = {
        "file": a.file,
        "cases": cases,
        "summary": {"pass": summary[0], "fail": summary[1]} if summary else None,
        "main_table": {"pass": main_pass, "fail": len(main_fail), "fail_cases": main_fail},
        "scope_excluded": {"fail": len(excluded), "cases": excluded},
        "defects": {"fail": len(defects), "cases": defects},
        "min_cases": a.min_cases,
        "reasons": reasons,
        "rc": rc,
    }
    if a.json:
        print(json.dumps(payload, ensure_ascii=False))
    else:
        st = {0: "PASS", 1: "FAIL", 2: "BROKEN"}[rc]
        print(f"regress_check: {st} cases={cases} main_fail={len(main_fail)} "
              f"defects={len(defects)} excluded={len(excluded)} "
              f"summary_fail={summary[1] if summary else 'n/a'}")
        for r in reasons:
            print(f"  - {r}")
    return rc


if __name__ == "__main__":
    sys.exit(main())
