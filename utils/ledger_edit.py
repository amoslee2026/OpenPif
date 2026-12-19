#!/usr/bin/env python3
"""ledger_edit.py — 台账单点安全编辑（Main 专用）

为什么存在：`plan/ongoing/ledger_review.tsv` 只允许编排者（Main）写入；并行
subagent 只回报行内容，不落盘。即便如此，Main 的读改写仍可能与自己的其它
检查并发，或被半写状态读到。本脚本提供：

  * flock 排他锁（与并发调用互斥）；
  * 原子替换（同目录 temp + os.replace，读者永不见半截文件）；
  * 列数/ID 唯一性校验。

用法:
  utils/ledger_edit.py --set B-05 owner=RtlBackFix status=fixed evidence='...'
  utils/ledger_edit.py --add --id O-03 --severity minor --file-line rtl/x.sv:1 \
      --issue '...' --owner TBD-x --status open --repro '...'
  utils/ledger_edit.py --check

字段名与表头一致: id severity file_line issue owner status repro
"""
import argparse
import fcntl
import os
import sys
import tempfile

LEDGER = "plan/ongoing/ledger_review.tsv"
LOCKFILE = "plan/ongoing/.ledger.lock"
COLS = ["id", "severity", "file_line", "issue", "owner", "status", "repro"]


def load():
    with open(LEDGER, encoding="utf-8") as f:
        lines = f.read().splitlines()
    if not lines:
        sys.exit("ledger empty")
    header = lines[0].split("\t")
    if header != COLS:
        sys.exit(f"unexpected header: {header}")
    rows = []
    seen = set()
    for ln in lines[1:]:
        if not ln.strip():
            continue
        f = ln.split("\t")
        if len(f) != len(COLS):
            sys.exit(f"bad column count ({len(f)}) in row: {ln[:80]}")
        if f[0] in seen:
            sys.exit(f"duplicate id: {f[0]}")
        seen.add(f[0])
        rows.append(f)
    return rows


def save(rows):
    d = os.path.dirname(os.path.abspath(LEDGER))
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".ledger.", text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write("\t".join(COLS) + "\n")
            for r in rows:
                if len(r) != len(COLS):
                    sys.exit(f"refuse to write bad row: {r}")
                for field in r:
                    if "\t" in field or "\n" in field or "\r" in field:
                        sys.exit(f"refuse to write field with TAB/CR/LF: {field[:60]!r}")
                f.write("\t".join(r) + "\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, LEDGER)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--set", nargs="+", metavar="ID k=v", default=None)
    ap.add_argument("--add", action="store_true")
    ap.add_argument("--check", action="store_true")
    for c in COLS:
        ap.add_argument("--" + c.replace("_", "-"), dest=c)
    # 长文本走文件：shell 双引号里含反引号/$(...) 会被展开，落进台账就成了残缺文本
    # （2026-11-25 I-198 实测：`[trapin]` 被当成命令执行）。--issue-file/--repro-file
    # 直接读文件，不做任何 shell 解析。
    ap.add_argument("--issue-file", dest="issue_file")
    ap.add_argument("--repro-file", dest="repro_file")
    args = ap.parse_args()
    def _read(p):
        with open(p, encoding="utf-8") as f:
            return f.read().strip()
    if args.issue_file:
        args.issue = _read(args.issue_file)
    if args.repro_file:
        args.repro = _read(args.repro_file)

    # 锁必须加在永不替换的锁文件上：save() 会 os.replace 台账 inode，
    # 若锁在被替换的文件上，后到进程打开的是新 inode，互斥失效。
    with open(LOCKFILE, "a+", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        rows = load()
        if args.check:
            print(f"ok rows={len(rows)} ids_unique=1 cols=7")
            return
        if args.add:
            if not (args.id and args.severity and args.file_line and args.owner and args.status):
                sys.exit("--add needs id/severity/file-line/issue/owner/status")
            if any(r[0] == args.id for r in rows):
                sys.exit(f"duplicate id {args.id}")
            rows.append([args.id, args.severity, args.file_line, args.issue or "-",
                         args.owner, args.status, args.repro or "-"])
        if args.set:
            pairs = list(args.set)
            target = pairs[0]
            if args.issue is not None:
                pairs.append("issue=" + " ".join(str(args.issue).split()))
            if args.repro is not None:
                pairs.append("repro=" + " ".join(str(args.repro).split()))
            hit = [r for r in rows if r[0] == target]
            if not hit:
                sys.exit(f"no row {target}")
            for kv in pairs[1:]:
                if "=" not in kv:
                    sys.exit(f"expected k=v, got {kv}")
                k, v = kv.split("=", 1)
                if k not in COLS:
                    sys.exit(f"unknown column {k}")
                hit[0][COLS.index(k)] = v
        save(rows)
        print(f"ok rows={len(rows)}")


if __name__ == "__main__":
    main()
