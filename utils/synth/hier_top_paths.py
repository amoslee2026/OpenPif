#!/usr/bin/env python3
"""hier_top_paths.py — 把 PT 的 timing_max.rpt 解析成「top-N 违例路径 + 归属块」表

为什么需要：全核网表里块是 `u_<inst>/...` 这种层次名，报告读者要的是「这条路径属于哪个块」。
本脚本把 endpoint/startpoint 的第一级层次名当成归属（`u_fpu_top` → 顶层实例 → blocks.tsv 的 top）。

用法：
  python3 utils/synth/hier_top_paths.py --rpt logs/synth/hier/sta-*/tt/timing_max.rpt [--n 10]
输出：markdown 表（| # | slack | group | startpoint | endpoint | 归属实例 | levels |）
"""
import argparse
import glob
import re
import sys


def parse(path):
    paths = []
    cur = None
    for line in open(path, encoding="utf-8", errors="replace"):
        s = line.strip()
        if s.startswith("Startpoint:"):
            if cur:
                paths.append(cur)
            cur = {"start": s.split(":", 1)[1].strip(), "end": "", "group": "",
                   "slack": None, "levels": 0}
            continue
        if cur is None:
            continue
        if s.startswith("Endpoint:"):
            cur["end"] = s.split(":", 1)[1].strip()
        elif s.startswith("Path Group:"):
            cur["group"] = s.split(":", 1)[1].strip()
        elif s.startswith("slack "):
            m = re.search(r"slack\s*\([^)]*\)\s*(-?[\d.]+)", s)
            if m:
                cur["slack"] = float(m.group(1))
            else:
                m = re.search(r"slack\s*(-?[\d.]+)", s)
                if m:
                    cur["slack"] = float(m.group(1))
        elif re.search(r"\(\S*BWP240", s):
            cur["levels"] += 1     # 每个含 BWP 单元的行 = 一级
    if cur:
        paths.append(cur)
    return [p for p in paths if p["slack"] is not None]


def owner(name):
    """`u_fpu_top/u_x/... (rising edge...)` → u_fpu_top"""
    n = name.split("(")[0].strip()
    for sep in ("/", "."):
        if sep in n:
            return n.split(sep)[0]
    return "-"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpt", required=True, help="PT timing_max.rpt（可含通配）")
    ap.add_argument("--n", type=int, default=10)
    a = ap.parse_args()
    files = sorted(glob.glob(a.rpt))
    if not files:
        sys.exit("no report matched: %s" % a.rpt)
    paths = parse(files[-1])
    paths.sort(key=lambda p: p["slack"])
    print("| # | slack ns | group | startpoint | endpoint | 归属实例 | levels |")
    print("| --- | --- | --- | --- | --- | --- | --- |")
    for i, p in enumerate(paths[: a.n], 1):
        print("| %d | %.4f | %s | `%s` | `%s` | `%s`/`%s` | %d |" % (
            i, p["slack"], p["group"], p["start"].split("(")[0].strip(),
            p["end"].split("(")[0].strip(), owner(p["start"]), owner(p["end"]), p["levels"]))
    print()
    print("共解析 %d 条路径（来自 %s）" % (len(paths), files[-1]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
