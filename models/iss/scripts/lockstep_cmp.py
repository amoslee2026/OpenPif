#!/usr/bin/env python3
"""lockstep_cmp.py —— ISS ↔ RTL 退休 trace 逐条对拍。

输入是两份 JSON Lines 退休 trace，schema 相同（冻结于
spec/design/iss_contract.md §4，RTL 侧由 verification/tb/harness/openpif_sim_main.cpp 生成）：

    seq/hart/pc/insn/len/rd/wdata/mem/csr/trap/priv

比对规则
  - 逐条比 pc、insn（按 len 掩码到实际宽度）与 len；
  - 默认还比 rd/wdata 的「有无」与取值、priv（--no-regs 关掉 rd/wdata）；
  - mem/csr/trap 属于「可观测性差异」，RTL 侧当前没有这些端口，
    因此不参与比较（见 设计计划文档 lockstep（未随仓分发）「已知差异」）；
  - 首个分歧打印前 N 后 N 条上下文与统计，退出码 1。

RTL 与 ISS 的语义差
  RTL 的退休点是 WB 级：异常/中断指令在 EX 级提交 trap，**不产生退休事件**；
  ISS 为这类指令输出一条带 trap 字段的记录（Spike --log-commits 风格），
  中断边界还会为「尚未执行」的指令输出一条记录。用 --ignore-trap 丢弃
  ISS 侧带 trap 的记录后，两侧指令流即可逐条对齐。

用法
  lockstep_cmp.py <rtl.jsonl> <iss.jsonl>
  lockstep_cmp.py rtl.jsonl iss.jsonl --ignore-trap --max-insn 1000
  lockstep_cmp.py rtl.jsonl iss.jsonl --skip-iss 12 --ctx 5 --json

退出码：0 = 一致（含空流），1 = 有分歧/长度不一致，2 = 用法或 IO 错误。

@spec-ref spec/design/iss_contract.md#4
@agent-caution: 这里只做「对齐与报告」，不做重同步（resync）。出现分歧必须先
  归因（见设计计划文档 lockstep（未随仓分发）的 waiver 表），不要靠 skip 掩盖问题。

NOTE (2026-11-13): 生成 ISS trace 时必须同时给 `--max-insn` 与 `--trace-count`；否则一旦
ISS 与 RTL 分叉成死循环，trace 会把磁盘写满（实测一次写出 5.9 GB）。
推荐直接用本地 lockstep 脚本（未随仓分发），它已内置双上限。
"""


import argparse
import json
import sys
from pathlib import Path

DEFAULT_CTX = 3

PRIV_NAME = {0: "U", 1: "S", 3: "M"}


def load_jsonl(path, label):
    """读入 JSONL；跳过空行。解析/IO 失败打印到 stderr 并以退出码 2 终止。"""
    recs = []
    try:
        with path.open("r", encoding="utf-8") as f:
            for lineno, line in enumerate(f, 1):
                line = line.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                except ValueError as exc:
                    print("[lockstep] %s:%d: 非法 JSON: %s" % (label, lineno, exc),
                          file=sys.stderr)
                    raise SystemExit(2)
                if not isinstance(rec, dict):
                    print("[lockstep] %s:%d: 不是 JSON 对象" % (label, lineno),
                          file=sys.stderr)
                    raise SystemExit(2)
                recs.append(rec)
    except OSError as exc:
        print("[lockstep] 无法读取 %s trace %s: %s" % (label, path, exc),
              file=sys.stderr)
        raise SystemExit(2)
    return recs


def insn_mask(rec):
    """按 len（字节）掩码指令字，避免 32-bit 容器与 16-bit 编码比较误报。"""
    ln = rec.get("len")
    if not isinstance(ln, int) or ln <= 0 or ln > 8:
        return (1 << 64) - 1
    return (1 << (8 * ln)) - 1


def fmt(rec):
    if rec is None:
        return "<无>"
    parts = [
        "seq=%s" % rec.get("seq"),
        "pc=0x%x" % int(rec.get("pc", 0) or 0),
        "insn=0x%x" % int(rec.get("insn", 0) or 0),
        "len=%s" % rec.get("len"),
    ]
    if "rd" in rec:
        parts.append("rd=x%s" % rec.get("rd"))
    if "wdata" in rec:
        parts.append("wdata=0x%x" % int(rec.get("wdata", 0) or 0))
    if "priv" in rec:
        priv = rec.get("priv")
        parts.append("priv=%s" % PRIV_NAME.get(priv, priv))
    if "trap" in rec:
        parts.append("trap=%s" % (rec.get("trap"),))
    return " ".join(parts)


def compare_one(a, b, check_regs):
    """比较一对记录（a=RTL，b=ISS），返回差异描述列表（空 = 一致）。"""
    diffs = []

    if a.get("pc") != b.get("pc"):
        diffs.append("pc 0x%x != 0x%x" % (int(a.get("pc", 0) or 0),
                                          int(b.get("pc", 0) or 0)))

    mask = min(insn_mask(a), insn_mask(b))
    ia = int(a.get("insn", 0) or 0) & mask
    ib = int(b.get("insn", 0) or 0) & mask
    if ia != ib:
        diffs.append("insn 0x%x != 0x%x" % (ia, ib))

    if "len" in a and "len" in b and a["len"] != b["len"]:
        diffs.append("len %s != %s" % (a["len"], b["len"]))

    if check_regs:
        has_a, has_b = "rd" in a, "rd" in b
        if has_a != has_b:
            diffs.append("rd 有无不一致（rtl=%s iss=%s）" % (has_a, has_b))
        elif has_a:
            if a.get("rd") != b.get("rd"):
                diffs.append("rd x%s != x%s" % (a.get("rd"), b.get("rd")))
            wa, wb = a.get("wdata"), b.get("wdata")
            if (wa is None) != (wb is None):
                diffs.append("wdata 有无不一致")
            elif wa is not None and int(wa) != int(wb):
                diffs.append("wdata 0x%x != 0x%x" % (int(wa), int(wb)))

    if "priv" in a and "priv" in b and a["priv"] != b["priv"]:
        pa, pb = a["priv"], b["priv"]
        diffs.append("priv %s != %s" % (PRIV_NAME.get(pa, pa), PRIV_NAME.get(pb, pb)))
    return diffs


def report_divergence(idx, rtl, iss, diffs, ctx):
    print("[lockstep] DIVERGE 第 %d 条（0-based，过滤后）" % idx)
    print("  reason : %s" % "; ".join(diffs))
    print("  rtl    : %s" % fmt(rtl[idx] if idx < len(rtl) else None))
    print("  iss    : %s" % fmt(iss[idx] if idx < len(iss) else None))
    print("  上下文（idx: rtl | iss）:")
    lo, hi = max(0, idx - ctx), idx + ctx
    for k in range(lo, hi + 1):
        mark = ">>" if k == idx else "  "
        r = fmt(rtl[k]) if k < len(rtl) else "<无>"
        s = fmt(iss[k]) if k < len(iss) else "<无>"
        print("  %s[%6d] %s  |  %s" % (mark, k, r, s))


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="ISS ↔ RTL 退休 trace 逐条比对（JSON Lines / lockstep）",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    ap.add_argument("rtl", type=Path,
                    help="RTL 侧 trace（openpif_sim_main.cpp --retire-trace 输出）")
    ap.add_argument("iss", type=Path,
                    help="ISS 侧 trace（openpifiss --trace 输出）")
    ap.add_argument("--ignore-trap", action="store_true",
                    help="丢弃 ISS 侧带 trap 字段的记录（RTL 不退休异常/中断指令）")
    ap.add_argument("--max-insn", type=int, default=0,
                    help="最多比较多少条（0 = 全量）")
    ap.add_argument("--skip-rtl", type=int, default=0, help="RTL 流跳过前 N 条")
    ap.add_argument("--skip-iss", type=int, default=0, help="ISS 流跳过前 N 条")
    ap.add_argument("--no-regs", action="store_true",
                    help="只比 pc/insn/len，不比 rd/wdata")
    ap.add_argument("--ctx", type=int, default=DEFAULT_CTX,
                    help="分歧上下文行数（前后各 N 条）")
    ap.add_argument("--json", action="store_true", help="额外输出一行机器可读结论")
    args = ap.parse_args(argv)

    rtl = load_jsonl(args.rtl, "rtl")
    iss = load_jsonl(args.iss, "iss")

    n_rtl_raw, n_iss_raw = len(rtl), len(iss)
    rtl = rtl[args.skip_rtl:]
    iss = iss[args.skip_iss:]

    dropped_trap = 0
    if args.ignore_trap:
        kept = [r for r in iss if "trap" not in r]
        dropped_trap = len(iss) - len(kept)
        iss = kept

    if args.max_insn > 0:
        rtl = rtl[: args.max_insn]
        iss = iss[: args.max_insn]

    check_regs = not args.no_regs
    n = min(len(rtl), len(iss))
    compared = 0
    diverge = None  # (idx, diffs)

    for idx in range(n):
        diffs = compare_one(rtl[idx], iss[idx], check_regs)
        compared += 1
        if diffs:
            diverge = (idx, diffs)
            break

    if diverge is None and len(rtl) != len(iss):
        # 公共前缀一致；第一个「多出来」的位置就是分歧点。
        diverge = (n, ["记录条数不一致：rtl=%d iss=%d（公共前缀 %d 条一致）"
                       % (len(rtl), len(iss), n)])

    first = None if diverge is None else int(diverge[0])
    summary = {
        "match": diverge is None,
        "rtl_records": n_rtl_raw,
        "iss_records": n_iss_raw,
        "compared": compared,
        "ignored_trap": dropped_trap,
        "rtl_used": len(rtl),
        "iss_used": len(iss),
        "first_divergence": first,
        "reason": None if diverge is None else "; ".join(diverge[1]),
    }

    if diverge is not None:
        print("[lockstep] rtl=%s  iss=%s" % (args.rtl, args.iss))
        print("[lockstep] 已比 %d 条；ignore-trap 丢弃 %d 条；"
              "rtl 用 %d/%d，iss 用 %d/%d"
              % (compared, dropped_trap, len(rtl), n_rtl_raw, len(iss), n_iss_raw))
        report_divergence(diverge[0], rtl, iss, diverge[1], args.ctx)
        if args.json:
            print(json.dumps(summary, ensure_ascii=False, sort_keys=True))
        return 1

    print("[lockstep] MATCH: %d 条逐条一致（rtl %d/%d 条，iss %d/%d 条，"
          "ignore-trap 丢弃 %d 条）"
          % (compared, len(rtl), n_rtl_raw, len(iss), n_iss_raw, dropped_trap))
    if args.json:
        print(json.dumps(summary, ensure_ascii=False, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
