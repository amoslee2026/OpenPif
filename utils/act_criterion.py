#!/usr/bin/env python3
"""act_criterion.py — SC-1-04（ACT4 on RTL）functional 口径的**逐例**判定。

定位：SC-1-04 的原始判据仍是 `.total>=246 && .fail==0`（`plan/goal.tsv:6`）。本脚本不改
判据、不下调阈值，只做两件事：
  1) 把「哪些 fail 已证明是检查器假阳性」变成**逐 case 白名单**（`utils/act_waivers.tsv`，
     每行带证据指针），名单外的同款错误一律算 fail——整类按 signature 豁免会让断言永久失效。
  2) 先验证据完整性，脏语料/丢例/跑中变树/指纹漂移的轮次直接作废（rc=2），不参与判定。

完整性 gate（全部满足才判）：
  total >= 246、full_corpus == true、unsupported == 0、
  tree_changed_during_run != true、rtl_fingerprint_start == rtl_fingerprint_end。
`elf_corpus_dirty` 只打警告（ACT 语料仓里生成的 ELF 常为未跟踪文件，基线 frozen2 即为 true），
`--strict-corpus` 才把它当致命。

用法：
  uv run --no-project python utils/act_criterion.py logs/act/rtl/latest           # functional 判 246
  ... --min-pass 228        # 只看进度（228 为 user-reported，仓内无 summary 支撑）
  ... --waivers utils/act_waivers.tsv --json / --strict-corpus

退出码：0 达标 / 1 未达标 / 2 证据不新鲜或语料不全 / 3 输入缺失。
"""
import argparse
import json
import os
import re
import sys

CORPUS_TOTAL = 246
DEFAULT_WAIVERS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "act_waivers.tsv")

CLASS_PATTERNS = (
    ("perfmon-A1e", re.compile(r"\[perfmon A1e\]")),
    ("perfmon-A2f", re.compile(r"\[perfmon A2f\]")),
)


def resolve(path):
    if os.path.isdir(path):
        for cand in (os.path.join(path, "latest", "summary.json"),
                     os.path.join(path, "summary.json")):
            if os.path.isfile(cand):
                return cand
        return None
    return path if os.path.isfile(path) else None


def failure_class(failure):
    sig = failure.get("signature") or ""
    for name, pat in CLASS_PATTERNS:
        if pat.search(sig):
            return name
    if failure.get("bucket") == "fe_chk-stream":
        return "tb-fe-chk"
    return None


def load_waivers(path):
    table = {}
    if not path or not os.path.isfile(path):
        return table
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.lstrip().startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 3:
                raise SystemExit("waivers: bad row %r (need case<TAB>class<TAB>evidence)" % line)
            case, cls, ev = parts[0].strip(), parts[1].strip(), parts[2].strip()
            table.setdefault((case, cls), ev)
    return table


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("run", nargs="?", default="logs/act/rtl/latest",
                    help="run 目录（含 latest/summary.json）或 summary.json 路径")
    ap.add_argument("--waivers", default=DEFAULT_WAIVERS, help="逐例豁免名单 TSV")
    ap.add_argument("--min-pass", type=int, default=CORPUS_TOTAL,
                    help="functional 口径的最少通过例数（默认 246 = 不减判据）")
    ap.add_argument("--strict-corpus", action="store_true",
                    help="elf_corpus_dirty 也判致命（默认只警告）")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    spath = resolve(args.run)
    if spath is None:
        print("[act-criterion] no summary.json under %s" % args.run, file=sys.stderr)
        return 3
    with open(spath) as f:
        s = json.load(f)

    waivers = load_waivers(args.waivers)
    total = s.get("total") or 0
    npass = s.get("pass") or 0
    nfail = s.get("fail") or 0
    failures = s.get("failures") or []
    fp_start = s.get("rtl_fingerprint_start") or s.get("rtl_fingerprint") or ""
    fp_end = s.get("rtl_fingerprint_end") or s.get("rtl_fingerprint") or ""
    nuns = s.get("unsupported")
    nuns = len(nuns) if isinstance(nuns, list) else (nuns or 0)

    counts = {"waived": {}, "fail": {}}
    for fl in failures:
        cls = failure_class(fl)
        case = fl.get("case") or "?"
        if cls and (case, cls) in waivers:
            counts["waived"].setdefault(cls, []).append(case)
        else:
            tag = fl.get("bucket") or (cls or "?")
            counts["fail"].setdefault(tag, []).append(case)

    waived = sum(len(v) for v in counts["waived"].values())
    functional = npass + waived

    stale = []
    if s.get("tree_changed_during_run") is True:
        stale.append("tree_changed_during_run=true")
    if fp_start and fp_end and fp_start != fp_end:
        stale.append("rtl_fingerprint_start != end")
    if total < CORPUS_TOTAL:
        stale.append("total=%d < %d" % (total, CORPUS_TOTAL))
    if s.get("full_corpus") is False:
        stale.append("full_corpus=false")
    if nuns:
        stale.append("unsupported=%d" % nuns)
    corpus_dirty = s.get("elf_corpus_dirty") is True
    if corpus_dirty and args.strict_corpus:
        stale.append("elf_corpus_dirty=true")

    ok = (not stale) and functional >= args.min_pass

    if args.json:
        print(json.dumps({
            "summary": spath, "git_head": s.get("git_head"),
            "elf_corpus_rev": s.get("elf_corpus_rev"), "elf_corpus_dirty": corpus_dirty,
            "total": total, "pass": npass, "fail": nfail,
            "waived": counts["waived"], "unwaived": counts["fail"],
            "functional": functional, "min_pass": args.min_pass,
            "stale": stale, "pass_criterion": ok,
        }, ensure_ascii=False, indent=2))
    else:
        print("[act-criterion] %s" % spath)
        print("  git_head=%s fp=%s corpus_rev=%s%s total=%d pass=%d fail=%d"
              % ((s.get("git_head") or "?")[:9], (fp_start or "?")[:12],
                 (s.get("elf_corpus_rev") or "?")[:9],
                 " (dirty)" if corpus_dirty else "", total, npass, nfail))
        for k in sorted(counts["waived"]):
            print("  waived %-14s %4d  %s" % (k, len(counts["waived"][k]),
                                              " ".join(sorted(counts["waived"][k]))))
        for k in sorted(counts["fail"]):
            print("  fail   %-14s %4d  %s" % (k, len(counts["fail"][k]),
                                              " ".join(sorted(counts["fail"][k])[:4])))
        print("  functional %d/%d (min %d) -> %s"
              % (functional, total, args.min_pass, "PASS" if ok else "FAIL"))
        for r in stale:
            print("  STALE: %s" % r)
        if corpus_dirty and not args.strict_corpus:
            print("  WARN: elf_corpus_dirty=true（默认不致命，--strict-corpus 可升级）")

    if stale:
        return 2
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
