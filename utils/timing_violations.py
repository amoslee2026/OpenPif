#!/usr/bin/env python3
"""timing_violations.py — rank DC timing violations by slack and summarise per block.

Reads DC `report_timing` dumps (same format as `timing_path_levels.py`: a directory
tree containing `**/timing.rpt`, or an explicit file) and answers the two questions a
timing pass asks first:
  1. which blocks are violating and by how much (worst slack, violating path count);
  2. what are the top-N violating paths (startpoint / endpoint / levels / slack).

Usage:
  python3 utils/timing_violations.py DIR [DIR ...] [--top 20] [--out reports/timing/violations.md]

Exit code: 0 = parsed; 1 = no timing paths found; 2 = argument error.
"""
import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from timing_path_levels import collect, parse  # noqa: E402


def tag_of(path):
    """Block run directory: parent of the `report/` dir, or `blk-<tag>` segment."""
    if "/blk-" in path:
        return path.split("/blk-")[-1].split("/")[0]
    parent = os.path.dirname(path)
    if os.path.basename(parent) == "report":
        parent = os.path.dirname(parent)
    return os.path.basename(parent)


def clean_pin(name):
    return name.split(" (")[0]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("roots", nargs="+")
    ap.add_argument("--top", type=int, default=20)
    ap.add_argument("--out", default=None, help="optional markdown output path")
    a = ap.parse_args()

    files = collect(a.roots)
    if not files:
        print("no timing.rpt found under: %s" % " ".join(a.roots), file=sys.stderr)
        return 1

    blocks = {}   # tag -> {n, nviol, worst, worst_path}
    all_paths = []
    seen = set()
    for path in files:
        tag = tag_of(path)
        b = blocks.setdefault(tag, {"n": 0, "nviol": 0, "worst": None, "worst_path": None})
        for p in parse(path):
            if p["slack_ns"] is None:
                continue
            key = (tag, p["start"], p["end"], p["levels"], p["slack_ns"])
            if key in seen:
                continue
            seen.add(key)
            b["n"] += 1
            all_paths.append((tag, p))
            if p["slack_ns"] < 0:
                b["nviol"] += 1
            if b["worst"] is None or p["slack_ns"] < b["worst"]:
                b["worst"] = p["slack_ns"]
                b["worst_path"] = p

    if not all_paths:
        print("timing reports contained no constrained paths", file=sys.stderr)
        return 1

    order = sorted(blocks.items(), key=lambda kv: (kv[1]["worst"] is None,
                                                    kv[1]["worst"] if kv[1]["worst"] is not None else 0))
    nviol = sum(b["nviol"] for b in blocks.values())
    worst = min(p["slack_ns"] for _, p in all_paths)

    lines = []
    lines.append("# Timing violations summary")
    lines.append("")
    lines.append("Reports: %d, paths: %d, violating (slack<0): %d, worst slack: %.1f ps"
                 % (len(files), len(all_paths), nviol, worst * 1000))
    lines.append("")
    lines.append("| block | worst slack (ps) | violated | paths | worst start | worst end | levels |")
    lines.append("|---|---:|---:|---:|---|---|---:|")
    for tag, b in order:
        if b["worst"] is None:
            continue
        wp = b["worst_path"]
        lines.append("| %s | %.1f ps | %d | %d | `%s` | `%s` | %d |"
                     % (tag, b["worst"] * 1000, b["nviol"], b["n"],
                        clean_pin(wp["start"]), clean_pin(wp["end"]), wp["levels"]))
    lines.append("")
    lines.append("## Top %d violating paths (worst slack first)" % a.top)
    lines.append("")
    lines.append("| block | slack (ps) | levels | startpoint | endpoint |")
    lines.append("|---|---:|---:|---|---|")
    viol = [(t, p) for t, p in all_paths if p["slack_ns"] < 0]
    viol.sort(key=lambda tp: tp[1]["slack_ns"])
    for tag, p in viol[:a.top]:
        lines.append("| %s | %.1f ps | %d | `%s` | `%s` |"
                     % (tag, p["slack_ns"] * 1000, p["levels"],
                        clean_pin(p["start"]), clean_pin(p["end"])))
    text = "\n".join(lines) + "\n"

    if a.out:
        os.makedirs(os.path.dirname(a.out) or ".", exist_ok=True)
        with open(a.out, "w", encoding="utf-8") as fh:
            fh.write(text)
        print("wrote %s (blocks=%d violating_paths=%d worst=%.1f ps)"
              % (a.out, len(blocks), nviol, worst * 1000))
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
