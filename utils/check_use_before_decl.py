#!/usr/bin/env python3
"""check_use_before_decl.py — 找「先用后声明 ⇒ 隐式网络（VER-954 类）」的文件

动机（2026-12-02，第 7 例）：`u_exec_top ... .vec_set_rd(vec_set_rd)` 在声明之前出现，
`logic vec_set_rd;` 在其后。Verilator 容忍 ⇒ 全绿；stock DC 按序解析，先造隐式网络、
再遇显式 `logic` ⇒ `VER-954 already been defined`，`dc_qor.json.valid=false` 但 rc=0。

扫描（每文件独立）：注释/字符串/带尺寸数字字面量涂白，`` ` `` 指令行跳过；声明只收
模块顶层（`input/output/inout/logic/reg/wire/bit/localparam/parameter`，先剥 `[..]`
再取末标识符；`begin/end` 块内、`typedef`、`function/task` 内与函数形参不算）；
使用取标识符首次出现（跳过模块/例化名、`.`/`::`、宏行）。首次出现早于声明 ⇒
  HIGH：出现在模块例化端口连接内（最可能 VER-954）；MED：只出现在 assign/表达式。
棘轮 `--baseline --ratchet` 只对**新增 HIGH** 返回 1（key=file,level,name，无行号）。
局限：只判本文件内声明（包/层次引用不算）；宏生成/`include` 不展开；跨作用域同名
仍可能有个别误报。
用法: uv run --no-project python utils/check_use_before_decl.py
      [--tsv F] [--baseline B --ratchet] [--rtl-dir DIR]
退出码: 0=无新增 HIGH（或未开 ratchet）/1=有新增/2=用法或基线错误
"""
import argparse
import bisect
import os
import re
import sys

IDENT = re.compile(r"[A-Za-z_]\w*")
DECL = re.compile(r"^\s*(input|output|inout|logic|reg|wire|bit|localparam|parameter)\b(.*)$",
                  re.M)
WS = re.compile(r"\s*")
LIT = re.compile(r"\b\d[\d_]*'[sS]?[bodhBODH][0-9a-fA-FxXzZ_?]+|'\s*[01]\b")
RESERVED = {
    "always", "always_comb", "always_ff", "assign", "automatic", "begin", "bit", "case",
    "end", "endcase", "endfunction", "endmodule", "endtask", "for", "foreach", "function",
    "generate", "genvar", "if", "import", "inout", "input", "int", "integer", "logic",
    "module", "output", "parameter", "localparam", "reg", "return", "signed", "task",
    "typedef", "unsigned", "wire", "while", "else", "elseif", "unique", "priority",
    "assert", "cover", "property", "disable", "default", "casez", "casex", "struct",
    "union", "enum", "packed", "break", "continue", "class", "new", "super", "this",
}

def blank_code(text):  # //、/* */、字符串涂白，保留换行/列位置
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c == '"':
            out.append('"'); i += 1
            while i < n:
                d = text[i]
                if d == "\\" and i + 1 < n:
                    out.append("  "); i += 2; continue
                if d == '"':
                    out.append('"'); i += 1; break
                out.append("\n" if d == "\n" else " "); i += 1
            continue
        if c == "/" and text[i + 1:i + 2] in ("/", "*"):
            if text[i + 1] == "/":
                j = text.find("\n", i); j = n if j < 0 else j
                out.append(" " * (j - i))
            else:
                j = text.find("*/", i + 2); j = n if j < 0 else j + 2
                out.append("".join("\n" if ch == "\n" else " " for ch in text[i:j]))
            i = j; continue
        out.append(c); i += 1
    return "".join(out)

def sk(code, k):  # 跳过空白
    return k + WS.match(code[k:]).end()

def balanced(text, p):  # text[p]=='(' → (内文, 匹配 ')')
    depth = 0
    for i in range(p, len(text)):
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                return text[p + 1:i], i
    return text[p + 1:], len(text)

def inst_spans(code):  # 例化连接表区间 + 模块名/例化名偏移
    spans, names = [], set()
    for m in IDENT.finditer(code):
        if m.group() in RESERVED or code[code.rfind("\n", 0, m.start()) + 1:m.start()].strip():
            continue
        k = sk(code, m.end())
        if code[k:k + 1] == "#":
            p = code.find("(", k)
            if p < 0:
                continue
            k = sk(code, balanced(code, p)[1] + 1)
        mm = IDENT.match(code, k)
        if not mm or mm.group() in RESERVED:
            continue
        j = sk(code, mm.end())
        if code[j:j + 1] != "(":
            continue
        spans.append((j, balanced(code, j)[1]))
        names.update((m.start(), mm.start()))
    return spans, names

def assign_spans(code):  # assign 右值区间（'=' 到 ';'）
    spans = []
    for m in re.finditer(r"\bassign\b", code):
        i = m.end()
        while i < len(code) and code[i] != ";":
            if code[i] == "=" and code[i + 1:i + 2] != "=" and code[i - 1] not in "=!<>":
                semi = code.find(";", i)
                spans.append((i, semi if semi >= 0 else len(code))); break
            i += 1
    return spans

def typedef_spans(code):  # typedef ... ;（struct 字段排除区）
    spans = []
    for m in re.finditer(r"\btypedef\b", code):
        depth, i = 0, m.end()
        while i < len(code):
            if code[i] in "({":
                depth += 1
            elif code[i] in ")}":
                depth = max(0, depth - 1)
            elif code[i] == ";" and depth == 0:
                break
            i += 1
        spans.append((m.start(), i))
    return spans

def func_spans(code):  # function/task ... endfunction/endtask
    spans = []
    for m in re.finditer(r"\b(function|task)\b", code):
        e = re.search(r"\bend(function|task)\b", code[m.end():])
        spans.append((m.start(), m.end() + e.end() if e else len(code)))
    return spans

def module_headers(code):  # [(module match, 头部 ';')]，每文件可能多模块
    out = []
    for m in re.finditer(r"\bmodule\b", code):
        depth, i = 0, m.end()
        while i < len(code):
            if code[i] == "(":
                depth += 1
            elif code[i] == ")":
                depth = max(0, depth - 1)
            elif code[i] == ";" and depth == 0:
                break
            i += 1
        out.append((m, i))
    return out

def block_depths(code, starts):  # 每行行首 begin/end 深度（module 顶层 = 0）
    depths, depth, n = [], 0, len(starts)
    for i, a in enumerate(starts):
        seg = code[a:starts[i + 1]] if i + 1 < n else code[a:]
        depths.append(depth)
        depth += len(re.findall(r"\bbegin\b", seg)) - len(re.findall(r"\bend\b", seg))
    return depths

def func_arg_names(code, fspans):  # 函数形参名（跨作用域消歧）
    names = set()
    for a, b in fspans:
        for m in re.finditer(r"\b(input|output|inout)\b([^;)]*)", code[a:b]):
            for part in m.group(2).split(","):
                ids = [x for x in IDENT.findall(part) if x not in RESERVED]
                if ids:
                    names.add(ids[-1])
    return names

def decl_map(code, starts, skip, depths, shadow):  # name -> (声明行, kind)，只收模块顶层
    decl, lines = {}, set()
    for m in DECL.finditer(code):
        if any(a <= m.start() < b for a, b in skip):
            continue
        line = bisect.bisect_right(starts, m.start())
        if depths[line - 1] > 0:
            continue
        lines.add(line)
        for part in m.group(2).split("=")[0].split(","):
            ids = [x for x in IDENT.findall(re.sub(r"\[[^\]]*\]", " ", part))
                   if x not in RESERVED]
            if ids and ids[-1] not in shadow:
                name = ids[-1]
                if name not in decl or line < decl[name][0]:
                    decl[name] = (line, m.group(1))
    for h, hend in module_headers(code):  # 非 ANSI 头里的端口也算声明
        hl = bisect.bisect_right(starts, h.start())
        for t in IDENT.finditer(code, h.end(), hend):
            nm = t.group()
            if nm not in RESERVED and nm not in shadow and \
                    (nm not in decl or hl < decl[nm][0]):
                decl[nm] = (hl, "port")
    return decl, lines

def first_use(code, decl, skip_pos, starts, skip):  # name -> (偏移, 行)，首次出现
    first = {}
    for m in IDENT.finditer(code):
        name = m.group()
        if name in RESERVED or name not in decl or m.start() in skip_pos:
            continue
        if any(a <= m.start() < b for a, b in skip):
            continue
        if code[code.rfind("\n", 0, m.start()) + 1:m.start() + 1].lstrip().startswith("`"):
            continue
        if code[m.start() - 1:m.start()] in (".", ":"):
            continue
        first.setdefault(name, (m.start(), bisect.bisect_right(starts, m.start())))
    return first

def scan_file(rel, text):
    code = LIT.sub(lambda m: " " * (m.end() - m.start()), blank_code(text))
    spans, names = inst_spans(code)
    asg = assign_spans(code)
    starts = [0] + [mm.end() for mm in re.finditer("\n", code)]
    tdef, fspans = typedef_spans(code), func_spans(code)
    decl, decl_lines = decl_map(code, starts, tdef + fspans, block_depths(code, starts),
                                func_arg_names(code, fspans))
    rows = []
    for name, (off, line) in first_use(code, decl, names, starts, tdef).items():
        dl = decl[name][0]
        if line >= dl or line in decl_lines:
            continue
        if any(a <= off < b for a, b in spans):
            level, ctx = "HIGH", "inst"
        elif any(a <= off < b for a, b in asg):
            level, ctx = "MED", "assign"
        else:
            level, ctx = "MED", "expr"
        rows.append({"file": rel, "line": line, "level": level, "name": name,
                     "decl_line": dl, "ctx": ctx})
    return rows

INCLUDE_RE = re.compile(r'^[ \t]*`include[ \t]+"([^"]+)"', re.M)


def _sources(root):
    """root 下所有 .sv/.svh 的绝对路径（排序）。"""
    found = []
    for dp, dn, fn in os.walk(root):
        dn.sort()
        for f in sorted(fn):
            if f.endswith((".sv", ".svh")):
                found.append(os.path.join(dp, f))
    return found


def _resolve_include(path, inc, root):
    """`include "X" 解析：先按包含者所在目录，再按仓根（切片用仓根相对路径）。"""
    for base in (os.path.dirname(path), root):
        tgt = os.path.normpath(os.path.join(base, inc))
        if os.path.isfile(tgt):
            return tgt
    return None


def _include_targets(path, root):
    """返回该文件 `include 指向的、确实存在的绝对路径列表。"""
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError:
        return []
    out = []
    for m in INCLUDE_RE.finditer(text):
        tgt = _resolve_include(path, m.group(1), root)
        if tgt:
            out.append(tgt)
    return out


def flatten(path, root, origins, depth=0):
    """把 `include 展开成单一文本；origins 记录每个展开行的 (file, line)。"""
    if depth > 16:
        return ""
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError as exc:
        print(f"[warn] skip {path}: {exc}", file=sys.stderr); return ""
    rel = os.path.relpath(path, root).replace(os.sep, "/")
    out = []
    for i, ln in enumerate(text.split("\n")):
        m = INCLUDE_RE.match(ln)
        if m:
            tgt = _resolve_include(path, m.group(1), root)
            if tgt:
                out.append(flatten(tgt, root, origins, depth + 1))
                continue
        out.append(ln)
        origins.append((rel, i + 1))
    return "\n".join(out)


def collect(root):
    rows = []
    files = _sources(root)
    included = set()
    for path in files:
        for tgt in _include_targets(path, root):
            included.add(os.path.abspath(tgt))
    for path in files:
        # 被别的文件 include 的切片不是独立编译单元：并入其父文件一起分析
        if not path.endswith(".sv") or os.path.abspath(path) in included:
            continue
        rel = os.path.relpath(path, root).replace(os.sep, "/")
        origins = []
        text = flatten(path, root, origins)
        for r in scan_file(rel, text):
            # scan_file 的行号是展开后的行号 → 映射回 (切片文件, 原行号)
            if 1 <= r["line"] <= len(origins):
                r["file"], r["line"] = origins[r["line"] - 1]
            if 1 <= r["decl_line"] <= len(origins):
                r["decl_line"] = origins[r["decl_line"] - 1][1]
            rows.append(r)
    rows.sort(key=lambda r: (r["level"] != "HIGH", r["file"], r["line"], r["name"]))
    return rows

def load_baseline(path):
    st = {}
    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            f = raw.rstrip("\n").split("\t")
            if len(f) >= 4 and not f[0].startswith("#"):
                st[f[0], f[2], f[3]] = f[2]
    return st

def write_tsv(path, rows):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        for r in rows:
            fh.write("\t".join([r["file"], str(r["line"]), r["level"], r["name"],
                                str(r["decl_line"]), r["ctx"]]) + "\n")

def report(root, rows):
    hi = sum(1 for r in rows if r["level"] == "HIGH")
    print(f"[ubd] 共 {len(rows)}：HIGH={hi} MED={len(rows) - hi}（root={root}）")
    for r in rows:
        print(f"{os.path.join(root, r['file'])}:{r['line']}  {r['level']:<4} {r['name']}"
              f"  首用早于声明@{r['decl_line']}  ctx={r['ctx']}")

def main(argv=None):
    ap = argparse.ArgumentParser(description="先用后声明（隐式网络 VER-954）清单")
    ap.add_argument("--rtl-dir", default="rtl")
    ap.add_argument("--tsv")
    ap.add_argument("--baseline")
    ap.add_argument("--ratchet", action="store_true")
    args = ap.parse_args(argv)
    if not os.path.isdir(args.rtl_dir):
        print(f"[error] rtl dir not found: {args.rtl_dir}", file=sys.stderr); return 2
    if args.ratchet and not args.baseline:
        print("[error] --ratchet requires --baseline PATH", file=sys.stderr); return 2
    if args.baseline and not os.path.isfile(args.baseline):
        print(f"[error] baseline not found: {args.baseline}", file=sys.stderr); return 2
    rows = collect(args.rtl_dir)
    report(args.rtl_dir, rows)
    if args.tsv:
        write_tsv(args.tsv, rows)
        print(f"[tsv] wrote {len(rows)} rows -> {args.tsv}")
    if not args.ratchet:
        return 0
    base = load_baseline(args.baseline)
    new = [r for r in rows if r["level"] == "HIGH"
           and base.get((r["file"], "HIGH", r["name"])) != "HIGH"]
    if not new: print("[ratchet] PASS：无新增 HIGH（MED 与既有条目只记录）"); return 0
    print(f"[ratchet] FAIL：{len(new)} 条基线之外的 HIGH ——")
    for r in new:
        print(f"  {r['file']}:{r['line']}  {r['name']}  (decl@{r['decl_line']})")
    return 1

if __name__ == "__main__":
    sys.exit(main())
