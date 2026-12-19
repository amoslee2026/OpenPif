#!/usr/bin/env python3
"""vcs_warncheck.py — VCS 日志告警分诊（编译日志为主，也可喂仿真日志）。

动机（2026-11-24，I-129）：`rc=0` 只说明"没有 `Error-`"，**不说明没有高危告警**。
当天的 VCS 停摆就是被 rc=0 掩盖的：

    Warning-[IPDW] Second declaration for 'csr_mxstatus' ignored（先前按 1 bit wire 声明）
    Warning-[INAV] Bit/part-select for non-array variable : csr_mxstatus[15]
    Warning-[PCWM-W] 1-bit expression connected to 64-bit port "o_mxstatus"

VCS 因此把 `MX.MM` 取成 X，`hello_world`/`plic_int` 50k 拍 idle，而编译 rc=0。
本工具把这类"编译通过但语义已错"的告警从噪声里挑出来，并要求**逐条登记**放行。

分级
  fatal      默认判失败（--strict 之外也失败）：ICPD/IPDW/INAV/PCWM*/XMRE/SE/NCE
             —— 多驱动、隐式网/重复声明、越界位选、端口位宽不符、跨模块引用失败
  suspicious 只报告（--strict 时判失败）：SIOB/ENUMASSIGN/TBIFASL/MODNAME/...
  runtime    `RT-*`（如 RT-NCMUCS：unique case 条件不匹配）只计数，不进判定
  info       其余（LCA_*/VICIU/NOTE 等）

放行清单：`utils/vcs_warn_allow.txt`，每行 `CODE  <位置正则>  # 理由`；
命中即从 fatal/suspicious 里移出，但仍列在报告里（保证"放行是显式的"）。

用法
  python3 utils/vcs_warncheck.py [--log FILE ...] [--out MD] [--strict]
                                [--allow FILE] [--max-items N] [--self-test]
  无 --log 时的默认输入（存在即读）：logs/vcs_compile/latest/compile.log、
  logs/vendor_tb/vcs/latest/compile.log
退出码：0 = 无非放行 fatal（--strict 时还要求无非放行 suspicious）；1 = 有；2 = 用法/输入缺失
"""
import argparse
import os
import re
import sys
import tempfile

FATAL = {
    "ICPD": "同一变量被多个驱动源驱动（initial vs always 等）",
    "IPDW": "标识符重复声明（先前按隐式线网/别处声明处理）——VCS 会沿用**先前的**声明",
    "INAV": "对非数组变量做位/段选择（通常是隐式 1 bit 网 + 越界取 X）",
    "PCWM": "端口连接位宽不符",
    "PCWM-W": "端口连接位宽不符",
    "PCWM-E": "端口连接位宽不符",
    "XMRE": "跨模块引用解析失败",
    "SE": "system error（仿真器内部错误）",
    "NCE": "未定义的 case 条件（unique case 无匹配）",
    "MCWM": "模块连接位宽不符",
}
SUSPICIOUS = {
    "SIOB": "位选择越界（生成代码常见，仍需确认）",
    "ENUMASSIGN": "向 enum 变量赋了非 enum 表达式",
    "TBIFASL": "task 体不影响敏感表（always 块里调 task 可能漏敏感）",
    "MODNAME": "模块名与文件名不一致",
    "IWNF": "隐式线网（未声明就使用）",
    "WIDTH": "位宽不匹配",
    "LATCH": "推断出锁存器",
    "COMBDLY": "组合逻辑中的延时",
}
RT_RE = re.compile(r"^Warning-\[(RT-[A-Z0-9_]+)\]")
W_RE = re.compile(r"^(?:Warning|Error)-\[([A-Za-z0-9_.\-]+)\]")
LOC_RE = re.compile(
    r"(?:^|[\s\"'(])([A-Za-z0-9_./$\-]+\.(?:sv|svh|v|vh|vhd))\"?,?\s*:?\s*(\d+)"
)


def parse_allow(path):
    """返回 [(code, compiled_regex, raw)]。"""
    out = []
    if not path or not os.path.isfile(path):
        return out
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split(None, 1)
            code = parts[0]
            pat = parts[1].strip() if len(parts) > 1 else ""
            try:
                rx = re.compile(pat) if pat else None
            except re.error:
                out.append((code, None, line + "   # <bad regex, treated as no-location>")); continue
            out.append((code, rx, line))
    return out


def scan(path, max_items):
    """返回 {'codes': {...}, 'errors': [...], 'errcodes': [...], 'lines': N}

    `Error-[CODE]` 与 `Warning-[CODE]` 同一形态；错误码单独收进 `errcodes`，
    由调用方并入 fatal（编译没通过时，告警统计只覆盖"报错前已解析的部分"）。
    """
    res = {"codes": {}, "errors": [], "errcodes": [], "lines": 0}
    if not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8", errors="replace") as fh:
        lines = fh.read().split("\n")
    res["lines"] = len(lines)
    for i, line in enumerate(lines):
        m = W_RE.match(line.strip())
        if not m:
            if line.startswith("Error") and not line.startswith("Error-["):
                res["errors"].append(line.strip()[:200])
            continue
        code = m.group(1)
        loc = ""
        msg = ""
        for j in range(i + 1, min(i + 5, len(lines))):
            lm = LOC_RE.search(lines[j])
            if lm and not loc:
                loc = "%s:%s" % (lm.group(1), lm.group(2))
            if not msg and lines[j].strip() and not lm:
                msg = lines[j].strip()[:120]
        tgt = res["errcodes"] if line.strip().startswith("Error-[") else res["codes"]
        if tgt is res["errcodes"]:
            tgt.append((code, loc or "-", msg))
        else:
            tgt.setdefault(code, []).append((loc or "-", msg))
    for c in res["codes"]:
        res["codes"][c] = res["codes"][c][:max_items]
    return res


def classify(code):
    if code in FATAL:
        return "fatal"
    if RT_RE.match("Warning-[%s]" % code):
        return "runtime"
    if code in SUSPICIOUS:
        return "suspicious"
    return "info"


def allowed(code, loc, msg, allow):
    """按 `位置 + 告警正文` 一起匹配，行号漂移不失效。"""
    hay = (loc or "") + " " + (msg or "")
    for ac, rx, _raw in allow:
        if ac != code:
            continue
        if rx is None:
            return True
        if rx.search(hay):
            return True
    return False


def run(paths, allow_path, out_path, strict, max_items):
    allow = parse_allow(allow_path)
    buckets = {"fatal": [], "suspicious": [], "runtime": [], "info": []}
    allowed_rows, missing, total_lines = [], [], 0
    err_lines = []
    for p in paths:
        res = scan(p, max_items)
        if res is None:
            missing.append(p)
            continue
        total_lines += res["lines"]
        err_lines += res["errors"]
        # `Error-[CODE]`：编译没通过 —— 它们本身进 fatal，且告警覆盖不完整
        for code, loc, msg in res.get("errcodes", []):
            buckets["fatal"].append(("Error-" + code, loc, msg, p))
        for code, locs in sorted(res["codes"].items()):
            sev = classify(code)
            for loc, msg in locs:
                row = (code, loc, msg, p)
                if allowed(code, loc, msg, allow):
                    allowed_rows.append(row)
                else:
                    buckets[sev].append(row)
    n_fatal = len(buckets["fatal"])
    n_susp = len(buckets["suspicious"])
    n_err = len(err_lines) + sum(1 for r in buckets["fatal"] if r[0].startswith("Error-"))
    ok = (n_fatal == 0) and (n_err == 0) and (not strict or n_susp == 0)
    verdict = "PASS" if ok else "FAIL"

    def table(rows):
        if not rows:
            return ["（无）", ""]
        seen = {}
        for code, loc, msg, _p in rows:
            seen.setdefault(code, []).append(loc + (" " + msg if msg else ""))
        out = ["| code | 次数 | 位置 / 首条信息（前若干） | 含义 |", "|---|---|---|---|"]
        for code, items in sorted(seen.items()):
            meaning = FATAL.get(code) or SUSPICIOUS.get(code) or "—"
            out.append("| `%s` | %d | %s | %s |" %
                       (code, len(items),
                        "; ".join("<br>".join(x.split(" ", 1)) if " " in x else "`%s`" % x
                                  for x in items[:3]) or "—", meaning))
        out.append("")
        return out

    md = []
    md.append("# VCS 告警分诊（vcs_warncheck）\n")
    md.append("- 输入：%s" % (", ".join("`%s`" % p for p in paths if p not in missing) or "（无）"))
    if missing:
        md.append("- **缺失输入**：%s" % ", ".join("`%s`" % p for p in missing))
    md.append("- 日志行数：%d；`Error` 行：%d" % (total_lines, len(err_lines)))
    if n_err:
        md.append("- **日志含编译错误（`Error-[...]`/`Error:`）：compile 未通过，"
                  "下列告警统计只覆盖报错前已解析的部分**")
    md.append("- 判定：**%s**（fatal %d / suspicious %d / 显式放行 %d；strict=%s）" %
              (verdict, n_fatal, n_susp, len(allowed_rows), "on" if strict else "off"))
    md.append("- 口径：`rc=0` 只代表没有 `Error-`；**`fatal` 级告警在 rc=0 时同样判失败**"
              "（2026-11-24 I-129：IPDW/INAV/PCWM-W 曾在 rc=0 下让 `MX.MM` 取 X）\n")
    md.append("## 高危（阻塞）\n")
    md += table(buckets["fatal"])
    md.append("## 可疑（需人工核对；`--strict` 下阻塞）\n")
    md += table(buckets["suspicious"])
    md.append("## 已显式放行（`%s`）\n" % (allow_path or "-"))
    if allowed_rows:
        md.append("| code | 位置 | 日志 |")
        md.append("|---|---|---|")
        for code, loc, msg, p in allowed_rows:
            md.append("| `%s` | `%s` %s | `%s` |" % (code, loc, ("— " + msg) if msg else "", p))
        md.append("")
    else:
        md.append("（无）\n")
    md.append("## 运行期（`RT-*`，只计数）\n")
    md += table(buckets["runtime"])
    md.append("## 其它\n")
    md += table(buckets["info"])
    if err_lines:
        md.append("## `Error` 行（非 `Error-[CODE]` 形态）\n")
        md.append("```")
        md += err_lines[:10]
        md.append("```")
    text = "\n".join(md) + "\n"
    if out_path and out_path != "-":
        os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
        with open(out_path, "w", encoding="utf-8") as fh:
            fh.write(text)
    summary = ("WARNCHECK=%s fatal=%d suspicious=%d allowed=%d errors=%d%s" %
               (verdict, n_fatal, n_susp, len(allowed_rows), n_err,
                "" if not missing else " missing=%d" % len(missing)))
    print(summary)
    if out_path and out_path != "-":
        print("[warncheck] 报告：%s" % out_path)
    for code, loc, msg, _p in buckets["fatal"][:6]:
        print("  FATAL  %-10s %s  %s" % (code, loc, msg[:80]))
    for code, loc, msg, _p in buckets["suspicious"][:6]:
        print("  SUSP   %-10s %s  %s" % (code, loc, msg[:80]))
    return (0 if ok else 1), (2 if missing and not any(p not in missing for p in paths) else 0)


SELFTEST_LOG = """\
Chronologic VCS simulator copyright 1991-2023
Warning-[IPDW] Identifier previously declared
rtl/core/openpif_core_top.sv, 2908
  Second declaration for identifier 'csr_mxstatus' ignored
  Identifier 'csr_mxstatus' previously declared as wire.
Warning-[INAV] Index into non-array variable
rtl/core/openpif_core_top.sv, 2074
  "csr_mxstatus[15]"
Warning-[PCWM-W] Port connection width mismatch
rtl/core/openpif_core_top.sv, 2974
  The following 1-bit expression is connected to 64-bit port "o_mxstatus"
Warning-[IPDW] Identifier previously declared
rtl/lsu/openpif_lsu.sv, 1643
  Second declaration for identifier 'gf' ignored
Warning-[TBIFASL] Task body won't affect sensitivity list
rtl/exec/mdu/openpif_mul.sv, 210
Warning-[RT-NCMUCS] No condition matches in statement
Error-[SE] Segmentation fault
"""


def self_test(tmpdir):
    log = os.path.join(tmpdir, "selftest.log")
    allow = os.path.join(tmpdir, "allow.txt")
    out = os.path.join(tmpdir, "warncheck.md")
    with open(log, "w", encoding="utf-8") as fh:
        fh.write(SELFTEST_LOG)
    with open(allow, "w", encoding="utf-8") as fh:
        fh.write("IPDW  openpif_lsu\\.sv:\\d+.*'gf'  # genvar gf 复用（按正文匹配，抗行号漂移）\n")
    rc_default, _ = run([log], allow, out, False, 8)
    rc_strict, _ = run([log], allow, out, True, 8)
    body = open(out, encoding="utf-8").read()
    checks = [
        ("默认（非 strict）也因 fatal 失败", rc_default == 1),
        ("strict 失败", rc_strict == 1),
        ("抓到 IPDW/INAV/PCWM-W", all(c in body for c in ("`IPDW`", "`INAV`", "`PCWM-W`"))),
        ("gf 的 IPDW 被判为放行", "`rtl/lsu/openpif_lsu.sv:1643`" in body.split("## 已显式放行")[1]),
        ("TBIFASL 进可疑", "`TBIFASL`" in body.split("## 可疑")[1].split("## ")[0]),
        ("RT-NCMUCS 只计数", "`RT-NCMUCS`" in body.split("## 运行期")[1].split("## ")[0]),
        ("Error-[SE] 计入 fatal", "`Error-SE`" in body.split("## 高危")[1].split("## ")[0]),
    ]
    # 第二条：只有放行项时严格模式应通过
    only_gf = os.path.join(tmpdir, "only_gf.log")
    with open(only_gf, "w", encoding="utf-8") as fh:
        fh.write("Warning-[IPDW] Identifier previously declared\n"
                 "rtl/lsu/openpif_lsu.sv, 1643\n  Second declaration for 'gf' ignored\n")
    rc_only, _ = run([only_gf], allow, out, True, 8)
    checks.append(("仅放行项 → strict 通过", rc_only == 0))
    bad = [name for name, ok in checks if not ok]
    for name, ok in checks:
        print("  %s %s" % ("PASS" if ok else "FAIL", name))
    print("SELFTEST %s" % ("PASS" if not bad else "FAIL"))
    return 0 if not bad else 1


def main(argv):
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("--log", action="append", default=[],
                    help="VCS 日志（可重复；默认取 logs/vcs_compile/latest/compile.log 等）")
    ap.add_argument("--out", default="", help="markdown 报告路径；`-` = 不落盘")
    ap.add_argument("--strict", action="store_true", help="suspicious 也判失败")
    ap.add_argument("--allow", default=os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                    "vcs_warn_allow.txt"))
    ap.add_argument("--max-items", type=int, default=8, help="每个 code 记录的位置条数")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args(argv)

    if args.self_test:
        return self_test(tempfile.mkdtemp(prefix="warncheck-"))

    paths = args.log
    if not paths:
        # 默认只取**一个**日志（多个日志会把同一设计的告警重复计数）
        for cand in ("logs/vcs_compile/latest/compile.log",
                     "logs/vendor_tb/vcs/latest/compile.log"):
            if os.path.isfile(cand):
                paths.append(cand)
                break
        else:
            paths.append("logs/vcs_compile/latest/compile.log")
    paths = [p for p in paths if p]
    if not any(os.path.isfile(p) for p in paths):
        print("[warncheck] 找不到任何输入日志：%s" % ", ".join(paths), file=sys.stderr)
        return 2
    rc, miss = run(paths, args.allow, args.out, args.strict, args.max_items)
    return rc if rc != 0 else miss


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
