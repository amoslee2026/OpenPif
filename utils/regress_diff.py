#!/usr/bin/env python3
"""regress_diff.py — legacy/directed 回归报告的「(case, status, 失败形态)」级比对。

为什么不能只比名字集：2026-11-28 实测有 4 例 **名字没变、失败形态从 `tohost=0x…` 变成
`max_cycles`**（`m3_fault / m3_mmu_cov / m3_mmu_cov2 / m6_mmu_nonleaf_ad2`）——只比名字会
把"性质变坏"当成同源。本工具把失败形态（`max_cycles` / `tohost=0x…` / `no result.json` …
从报告的判据列提取）也纳入键。

**比的是报告的判据列**（`max_cycles` / `tohost=0x…` …）。若要追 `result.json` 的字段级差异
（如 `reason`、`tohost` 数值），那是另一套键，需另做工具——2026-11-28 曾因此误判成"4 例失败形态漂移"（实为 `result.json` 字段 vs 判据列的口径混用，且读到的是仓根 `logs/` 的 11-27 陈旧快照）。

用法：
    python3 utils/regress_diff.py <base regress.md> <new regress.md> [--verbose]

退出码：0 = 键集完全一致；1 = 有差异（打印 only_base / only_new）；2 = 参数/文件错误。
兼容 Python 3.6（本机默认解释器）。
"""
import re
import sys

ROW = re.compile(r'^\|\s*([A-Za-z0-9_.\-]+)\s*\|\s*([A-Za-z0-9_]+)\s*\|\s*(PASS|FAIL|ERROR)(.*)\|\s*$')


def form_of(tail):
    """从行尾提取失败形态：max_cycles / tohost=0x… / no result.json / 其它首个非空判据。"""
    t = tail.strip()
    for pat, name in (
        (r'max_cycles', 'max_cycles'),
        (r'tohost=0x[0-9a-fA-F]+', None),
        (r'no result\.json', 'no_result_json'),
        (r'tohost\s+未到|tohost 未到', 'tohost_missing'),
    ):
        m = re.search(pat, t)
        if m:
            return m.group(0) if name is None else name
    if 'stuck' in t:
        return 'stuck'
    if 'crc' in t:
        return 'crc'
    return 'other'


def rows(path):
    out = {}
    with open(path, 'r', errors='replace') as f:
        for line in f:
            m = ROW.match(line.rstrip('\n'))
            if not m:
                continue
            case, _grp, status, tail = m.groups()
            if case.lower() in ('case', '---'):
                continue
            if status == 'PASS':
                out[(case, 'PASS', '-')] = True
            else:
                out[(case, status, form_of(tail))] = True
    return set(out)


def main(argv):
    if len(argv) < 3:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        print("用法: python3 utils/regress_diff.py <base.md> <new.md> [--verbose]", file=sys.stderr)
        return 2
    base_p, new_p = argv[1], argv[2]
    verbose = '--verbose' in argv
    try:
        base, new = rows(base_p), rows(new_p)
    except IOError as e:
        print("读取失败: %s" % e, file=sys.stderr)
        return 2

    only_base = sorted(base - new)
    only_new = sorted(new - base)
    print("base 键 %d，new 键 %d" % (len(base), len(new)))
    print("only_base(新树缺失) %d，only_new(新树新增) %d" % (len(only_base), len(only_new)))
    for tag, rows_ in (("only_base", only_base), ("only_new", only_new)):
        for case, status, form in rows_:
            if status == 'PASS' and not verbose:
                continue
            print("  %-9s %-32s %-6s %s" % (tag, case, status, form))
    ok = not only_base and not only_new
    print("VERDICT: %s" % ("IDENTICAL（含失败形态）" if ok else "DIFFERS"))
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv))
