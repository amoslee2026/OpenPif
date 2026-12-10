#!/usr/bin/env python3
"""rtl_diff_vs_base.py — 与导入基线做「行多重集」比对，把纯位置移动从真实改动里剔掉。

为什么需要：声明前移（DC VER-956/954 的修法）会让普通 `diff` 把同一个文件报成大改，
掩盖真正的逻辑改动；而纯移动在多重集里自然抵消（该行两侧出现次数相同）。本工具对
`rtl/**` 逐文件比较「每行出现次数」，只打印次数变化的行（`+` 新增 / `-` 删除），
移动行不出现。

用法:
  python3 utils/rtl_diff_vs_base.py                 # 默认基线 newtest/main
  python3 utils/rtl_diff_vs_base.py --base <rev> --path rtl/core
  python3 utils/rtl_diff_vs_base.py --files rtl/core/openpif_core_top.sv
退出码 0 = 无真实改动（或仅移动）；1 = 检出真实改动（属报告，不是门禁）。
"""
import argparse
import collections
import subprocess
import sys
from typing import Optional
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def base_text(rev: str, rel: str) -> Optional[str]:
    r = subprocess.run(["git", "-C", str(ROOT), "show", "{}:{}".format(rev, rel)],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return r.stdout.decode("utf-8", "replace") if r.returncode == 0 else None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="newtest/main")
    ap.add_argument("--path", default="rtl")
    ap.add_argument("--files", nargs="*")
    args = ap.parse_args()

    files = [Path(f) for f in args.files] if args.files else sorted(
        p.relative_to(ROOT) for p in (ROOT / args.path).rglob("*.*")
        if p.suffix in (".sv", ".svh", ".vh"))
    changed = 0
    for rel in files:
        rel_s = rel.as_posix()
        cur = (ROOT / rel_s)
        if not cur.exists():
            print(f"[deleted] {rel_s}")
            changed += 1
            continue
        old = base_text(args.base, rel_s)
        if old is None:
            print(f"[new]     {rel_s}")
            changed += 1
            continue
        a = collections.Counter(old.splitlines())
        b = collections.Counter(cur.read_text(encoding="utf-8").splitlines())
        del_lines = a - b
        add_lines = b - a
        if not del_lines and not add_lines:
            continue
        moved = sum(1 for l in del_lines if l in b)  # 次数减少但仍存在 -> 多半是移动
        print(f"[changed] {rel_s}  (+{sum(add_lines.values())} -{sum(del_lines.values())}, moved-ish {moved})")
        for l, n in sorted(del_lines.items()):
            print(f"  -{n}x {l.strip()[:150]}")
        for l, n in sorted(add_lines.items()):
            print(f"  +{n}x {l.strip()[:150]}")
        changed += 1
    print(f"files with real content change: {changed}")
    return 0 if changed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
