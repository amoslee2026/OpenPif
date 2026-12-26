#!/usr/bin/env python3
"""Report logic levels (cell count) of the worst timing paths per block.

Reads DC `report_timing` outputs (timing.rpt) and emits a markdown table sorted
by cell count, so RTL work targets structural depth first (levels), then slack.

Usage:
  python3 utils/timing_path_levels.py [--out reports/timing/high_level_paths.md] DIR [DIR...]

DIR may be a block report directory, a run directory, or a tree containing
`**/report/timing.rpt`. LEVELS_MAX (default 30) flags paths worth restructuring.
"""
import argparse
import glob
import os
import re
import sys

START = re.compile(r"^\s*Startpoint:\s*(.+?)\s*$")
END = re.compile(r"^\s*Endpoint:\s*(.+?)\s*$")
SLACK = re.compile(r"^\s*slack\s+\((VIOLATED|MET)\)\s+(-?[0-9.]+)")
# 只数标准单元（实例名 + 引脚），不数模块端口线；同一实例的多个引脚（CP/Q/Z）只记一次。
CELL = re.compile(r"^\s*(\S+)/[A-Za-z0-9_\[\]]+\s+\((\S+)\)\s+(-?[0-9.]+)")


def parse(path):
    paths, cur = [], None
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            m = START.match(line)
            if m:
                cur = {"start": m.group(1), "end": "", "slack_ns": None, "cells": set()}
                paths.append(cur)
                continue
            if cur is None:
                continue
            m = END.match(line)
            if m and not cur["end"]:
                cur["end"] = m.group(1)
                continue
            m = SLACK.match(line)
            if m and cur["slack_ns"] is None:
                cur["slack_ns"] = float(m.group(2))
                continue
            m = CELL.match(line)
            if m and "BWP" in m.group(2):
                cur["cells"].add(m.group(1))
    for p in paths:
        p["levels"] = len(p["cells"])
        del p["cells"]
    return paths


def collect(roots):
    files = []
    for root in roots:
        if os.path.isfile(root):
            files.append(root)
        else:
            files += glob.glob(os.path.join(root, "**", "timing.rpt"), recursive=True)
    return sorted(set(files))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("roots", nargs="+")
    ap.add_argument("--out", default="reports/timing/high_level_paths.md")
    ap.add_argument("--levels-max", type=int, default=30)
    args = ap.parse_args()

    rows = []
    for path in collect(args.roots):
        block = os.path.basename(os.path.dirname(os.path.dirname(os.path.dirname(path))))
        tag = path.split("/blk-")[-1].split("/")[0] if "/blk-" in path else block
        for p in parse(path):
            if p["levels"] <= 0:
                continue
            rows.append((tag, p))
    if not rows:
        print("no timing paths found", file=sys.stderr)
        return 2
    seen, uniq = set(), []
    for tag, p in rows:
        key = (p["start"], p["end"], p["slack_ns"])
        if key in seen:
            continue
        seen.add(key)
        uniq.append((tag, p))
    rows = uniq
    rows.sort(key=lambda r: (-r[1]["levels"], r[1]["slack_ns"] or 0))

    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    with open(args.out, "w", encoding="utf-8") as fh:
        fh.write("# High logic-level paths\n\n")
        fh.write(f"Generated from {len(collect(args.roots))} timing reports by "
                 "`utils/timing_path_levels.py`.\n\n")
        fh.write("| block | levels | slack (ps) | startpoint | endpoint |\n")
        fh.write("|---|---:|---:|---|---|\n")
        for tag, p in rows[:80]:
            flag = " **RTL**" if p["levels"] >= args.levels_max else ""
            slack = f"{p['slack_ns'] * 1000:.1f} ps" if p["slack_ns"] is not None else "?"
            fh.write(f"| {tag}{flag} | {p['levels']} | {slack} | `{p['start']}` | `{p['end']}` |\n")
    print(f"wrote {args.out}: {len(rows)} paths, "
          f"{sum(1 for _, p in rows if p['levels'] >= args.levels_max)} over {args.levels_max} levels")
    return 0


if __name__ == "__main__":
    sys.exit(main())
