#!/usr/bin/env python3
"""File-size gate: code <= 600 lines, SKILL.md <= 500, docs <= 800.

Pre-existing large files are grandfathered in `utils/file_size_allowlist.txt`
as `path<TAB>max_lines`; they may shrink but not grow. New files must meet the
threshold outright. Run from the repo root:

    uv run python utils/check_file_sizes.py            # gate
    uv run python utils/check_file_sizes.py --update   # rewrite allowlist
"""
from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

CODE_SUFFIX = {".sv", ".svh", ".v", ".vh", ".py", ".sh", ".go", ".c", ".h"}
DOC_SUFFIX = {".md"}
CODE_LIMIT = 600
SKILL_LIMIT = 500
DOC_LIMIT = 800
ALLOWLIST = Path("utils/file_size_allowlist.txt")


def limit_for(path: Path) -> int | None:
    name = path.name
    if name == "SKILL.md":
        return SKILL_LIMIT
    if path.suffix in CODE_SUFFIX:
        return CODE_LIMIT
    if path.suffix in DOC_SUFFIX:
        return DOC_LIMIT
    return None


def tracked() -> list[Path]:
    out = subprocess.run(["git", "ls-files", "-z"], capture_output=True, check=True)
    return [Path(p) for p in out.stdout.decode().split("\0") if p]


def load_allow() -> dict[str, int]:
    if not ALLOWLIST.exists():
        return {}
    data = {}
    for line in ALLOWLIST.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        path, _, cap = line.partition("\t")
        data[path] = int(cap)
    return data


def count_lines(path: Path) -> int:
    try:
        with path.open("r", errors="replace") as fh:
            return sum(1 for _ in fh)
    except OSError:
        return 0


def scan() -> dict[str, tuple[int, int]]:
    """path -> (lines, limit) for every file over its limit."""
    over: dict[str, tuple[int, int]] = {}
    for path in tracked():
        limit = limit_for(path)
        if limit is None or not path.is_file():
            continue
        n = count_lines(path)
        if n > limit:
            over[path.as_posix()] = (n, limit)
    return over


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--update", action="store_true",
                    help="rewrite the allowlist from the current tree")
    args = ap.parse_args()
    over = scan()
    allow = load_allow()

    if args.update:
        lines = ["# path\tmax_lines — grandfathered over-limit files (ratchet: shrink only)"]
        for path, (n, _limit) in sorted(over.items()):
            lines.append(f"{path}\t{n}")
        ALLOWLIST.write_text("\n".join(lines) + "\n")
        print(f"updated {ALLOWLIST} with {len(over)} entries")
        return 0

    hard: list[str] = []
    grown: list[str] = []
    for path, (n, limit) in sorted(over.items()):
        if path not in allow:
            hard.append(f"NEW  {path}: {n} > {limit}")
            continue
        old = allow[path]
        if n > old:
            grown.append(f"GROW {path}: {n} > {old} (limit {limit})")
    stale = [p for p in allow if p not in over]

    for line in hard + grown:
        print(line)
    if stale:
        print(f"note: {len(stale)} allowlist entries are now under limit; "
              f"run --update to drop them")
    if hard or grown:
        print(f"\nFAIL: {len(hard)} new over-limit, {len(grown)} grandfathered growth")
        return 1
    print(f"OK: {len(over)} grandfathered over-limit files, none grew")
    return 0


if __name__ == "__main__":
    sys.exit(main())
