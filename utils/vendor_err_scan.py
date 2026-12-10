#!/usr/bin/env python3
"""扫描官方 TB 的 sim.log，找出**未被 allowlist 登记**的 RTL `$error`/断言命中。

背景（2026-11-25）：VCS 的 `$error` 输出形态是
    Error: "<file>", <line>: <scope>: at time <t> ps
    <message text>
而 `run_vendor_tb.sh` 旧口径只匹配 "Assertion failed" 文本 ⇒ 带大量告警的 run 仍报 PASS
（实测 run-20261125T010706Z 共 2,695 条）。现在的规则：
  * **按消息**（file:line + 文本模板）建 allowlist，带分类与理由；
  * allowlist 之外的任何命中 = 失败（新增缺陷立刻拦）；
  * 分类 `artifact`（如复位前 X 假警）可在统计里单列，但仍必须登记。

用法：
  python3 utils/vendor_err_scan.py <sim.log> [...]            # 打印汇总；rc=1 若有未登记命中
  python3 utils/vendor_err_scan.py --report <sim.log> ...     # 打印“消息 → 次数”表
  python3 utils/vendor_err_scan.py --seed                      # 用已知消息初始化 allowlist

allowlist：utils/vendor_error_allowlist.tsv（file<TAB>line<TAB>msg_regex<TAB>class<TAB>reason<TAB>since）
  class ∈ {artifact, known-defect, tb-model}
  * artifact     复位前 X 等伪影（修断言门控后应消失）
  * known-defect 已登记的真缺陷（修好后应删除条目）
  * tb-model     TB/模型自身的 $error 提示
"""
import argparse
import collections
import re
import sys
from pathlib import Path

ALLOWLIST = Path(__file__).resolve().parent / "vendor_error_allowlist.tsv"
HIT_RE = re.compile(r'^Error: "([^"]+)", (\d+):')
TIME_RE = re.compile(r"at time (\d+) ps")


def norm(msg: str) -> str:
    """把消息文本归一：数字→N，地址→0xADDR，便于做模板。"""
    m = msg.strip().splitlines()[0] if msg.strip() else ""
    m = re.sub(r"0x[0-9a-fA-F]+", "0xADDR", m)
    m = re.sub(r"\b\d+\b", "N", m)
    return m[:160]


def scan(path: Path):
    """返回 [(file, line, tmpl, time_ps, raw_msg)]"""
    out = []
    lines = path.read_text(errors="replace").splitlines()
    i = 0
    while i < len(lines):
        m = HIT_RE.match(lines[i])
        if not m:
            i += 1
            continue
        f, ln = m.group(1), int(m.group(2))
        t = TIME_RE.search(lines[i])
        tps = int(t.group(1)) if t else -1
        msg = lines[i + 1] if i + 1 < len(lines) else ""
        if msg.startswith('"') or msg.startswith("Error:"):
            msg = ""
        out.append((f, ln, norm(msg), tps, msg.strip()))
        i += 1
    return out


def load_allow():
    rows = []
    if not ALLOWLIST.exists():
        return rows
    for raw in ALLOWLIST.read_text().splitlines():
        if not raw.strip() or raw.startswith("#"):
            continue
        parts = raw.split("\t")
        if len(parts) < 3:
            continue
        f, ln, pat = parts[0], parts[1], parts[2]
        cls = parts[3] if len(parts) > 3 else "?"
        when = parts[6] if len(parts) > 6 else "always"   # always | t0_only
        rows.append((f, ln, re.compile(pat), cls, when))
    return rows


def match(allow, f, ln, tmpl, tps):
    for af, aln, pat, cls, when in allow:
        if af not in ("*", f) or aln not in ("*", str(ln)) or not pat.search(tmpl):
            continue
        if when == "t0_only" and tps != 0:
            continue
        return cls
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("logs", nargs="+")
    ap.add_argument("--report", action="store_true", help="打印消息模板汇总表")
    ap.add_argument("--seed", action="store_true", help="据当前日志生成 allowlist 草稿")
    args = ap.parse_args()

    allow = load_allow()
    agg = collections.Counter()
    times = collections.defaultdict(list)
    unmatched = collections.Counter()
    files = {}
    for p in args.logs:
        for f, ln, tmpl, tps, _raw in scan(Path(p)):
            key = (f, ln, tmpl)
            agg[key] += 1
            times[key].append(tps)
            files.setdefault(key, set()).add(Path(p).name)
            if not args.seed and match(allow, f, ln, tmpl, tps) is None:
                unmatched[key] += 1

    if args.report or args.seed:
        print("file\tline\tmsg\tcount\tt_zero\tfirst_file")
        for key, n in agg.most_common():
            f, ln, tmpl = key
            z = sum(1 for t in times[key] if t == 0)
            print(f"{f}\t{ln}\t{tmpl}\t{n}\t{z}\t{sorted(files[key])[0]}")
        if args.seed:
            return 0

    if args.report:
        return 0

    if unmatched:
        print(f"UNREGISTERED-RTL-ERROR: {sum(unmatched.values())} hit(s)")
        for (f, ln, tmpl), n in unmatched.most_common(10):
            print(f"  {n:5d}x  {f}:{ln}  {tmpl}")
        return 1
    print(f"rtl_err_ok: {sum(agg.values())} allowlisted hit(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
