#!/usr/bin/env python3
# code_size_check.py — 代码文件行数门（spec/design/guidelines/logic_implementation_guideline.md §1 文件规模 / §9 门禁）
#
# 规则：手写代码文件（RTL / Go / Python / shell / C++）单文件 ≤ limit 行（默认 600，含注释与空行）。
# 存量超限文件登记在 spec/design/oversized_files.tsv：只许持平或下降，不许增长；新增文件超限即违规。
#
# 用法:
#   python3 utils/code_size_check.py             # 门禁，退出码 0 = 通过，1 = 违规，2 = 用法/环境错误
#   python3 utils/code_size_check.py --list      # 列出当前所有超限文件（含已登记），用于更新基线
#   python3 utils/code_size_check.py --limit N   # 换阈值（默认 600）；--root DIR 换仓库根
#
# 统计口径：物理行数（同 wc -l）。排除生成物 rtl/gen/**、构建目录 build*/obj/、Verilator 产物 V*.cpp。
import argparse
import os
import sys

SCAN_ROOTS = ("rtl", "models/model_v2", "utils", "verification/tb")
EXTS = (".sv", ".svh", ".v", ".go", ".py", ".sh", ".cpp")
# 生成物与上游代码不在口径内：rtl/gen 生成 IP、rtl/mem 生成 SRAM 双视图（手改即 §6/§11 违规）、
# models/model_v2/cmd/coremark/port 的 EEMBC 移植文件。手写生成器模板（rtl/mem/tmpl/*.tpl、utils/gen_*.py）照常计。
EXCLUDE_PREFIX = ("rtl/gen/", "rtl/mem/", "models/model_v2/cmd/coremark/port/")
EXCLUDE_SEGMENTS = ("build", "obj")
BASELINE_REL = os.path.join("spec", "design", "oversized_files.tsv")


def excluded(relpath):
    if relpath.startswith(EXCLUDE_PREFIX):
        return True
    parts = relpath.split(os.sep)
    for part in parts[:-1]:
        if part in EXCLUDE_SEGMENTS or part.startswith("build"):
            return True
    name = parts[-1]
    # Verilator 生成物：Vtop*.cpp / V*.h
    if name.startswith("V") and name.endswith((".cpp", ".h")):
        return True
    return False


def iter_sources(root):
    for scan in SCAN_ROOTS:
        base = os.path.join(root, scan)
        if not os.path.isdir(base):
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            dirnames[:] = sorted(d for d in dirnames
                                 if d not in EXCLUDE_SEGMENTS and not d.startswith("build"))
            for name in sorted(filenames):
                if not name.endswith(EXTS):
                    continue
                rel = os.path.relpath(os.path.join(dirpath, name), root)
                if excluded(rel):
                    continue
                yield rel


def count_lines(path):
    with open(path, "rb") as fh:
        return sum(1 for _ in fh)


def load_baseline(path):
    """返回 {relpath: (baseline_lines, owner, split_plan)}。文件缺失时返回空表并告警。"""
    baseline = {}
    if not os.path.isfile(path):
        print("warn: baseline 缺失 %s（所有超限文件都会判违规）" % path, file=sys.stderr)
        return baseline
    with open(path, "r", encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            cols = line.split("\t")
            if len(cols) < 2:
                print("error: %s:%d 列数 < 2（file<TAB>lines<TAB>owner<TAB>split_plan）"
                      % (path, lineno), file=sys.stderr)
                sys.exit(2)
            rel = cols[0].strip()
            try:
                n = int(cols[1])
            except ValueError:
                print("error: %s:%d 行数不是整数: %r" % (path, lineno, cols[1]), file=sys.stderr)
                sys.exit(2)
            owner = cols[2].strip() if len(cols) > 2 else ""
            plan = cols[3].strip() if len(cols) > 3 else ""
            baseline[rel] = (n, owner, plan)
    return baseline


def main(argv):
    ap = argparse.ArgumentParser(description="代码文件行数门（≤600 行 / 存量只减不增）")
    ap.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ap.add_argument("--limit", type=int, default=600)
    ap.add_argument("--baseline", default=None)
    ap.add_argument("--list", action="store_true", help="只列出超限文件（含已登记），不判退出码")
    args = ap.parse_args(argv)

    root = os.path.abspath(args.root)
    baseline_path = args.baseline or os.path.join(root, BASELINE_REL)
    baseline = load_baseline(baseline_path)
    if args.limit <= 0:
        print("error: --limit 必须为正整数", file=sys.stderr)
        return 2

    oversized = []
    for rel in iter_sources(root):
        n = count_lines(os.path.join(root, rel))
        if n > args.limit:
            oversized.append((rel, n))
    oversized.sort(key=lambda item: (-item[1], item[0]))

    if args.list:
        for rel, n in oversized:
            tag = "registered" if rel in baseline else "NEW"
            print("%s\t%d\t%s" % (rel, n, tag))
        return 0

    violations = []
    for rel, n in oversized:
        if rel not in baseline:
            violations.append((rel, n, "新增超限（未登记基线）"))
        elif n > baseline[rel][0]:
            violations.append((rel, n, "存量增长：%d → %d（基线 %d）"
                               % (baseline[rel][0], n, baseline[rel][0])))

    stale = sorted(set(baseline) - {rel for rel, _ in oversized})

    print("# code_size_check: limit=%d oversized=%d registered=%d violations=%d"
          % (args.limit, len(oversized), len(baseline), len(violations)))
    if oversized:
        print("file\tlines\tbaseline\tstatus")
        for rel, n in oversized:
            base = baseline.get(rel, (None, "", ""))[0]
            if rel not in baseline:
                status = "NEW"
            elif n > base:
                status = "GROW"
            else:
                status = "ok"
            print("%s\t%d\t%s\t%s" % (rel, n, base if base is not None else "-", status))
    for rel, n, why in violations:
        print("VIOLATION\t%s\t%d\t%s" % (rel, n, why))
    for rel in stale:
        print("note\t%s\t-: 基线条目已不再超限（拆分完成？请删除该行）" % rel)

    if violations:
        print("FAIL: %d 处违反 §1 文件规模规则（≤%d 行）；按职责拆分，不要删注释压行数"
              % (len(violations), args.limit))
        return 1
    print("PASS: 手写代码文件均 ≤%d 行，存量超限文件未增长" % args.limit)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
