#!/usr/bin/env python3
"""check_comb_asserts.py — 枚举 `always_comb` 内 SIM 断言的「跨组合锥 delta」风险

机制（2026-12-02，连续 6 次 Verilator 绿 / VCS 红）：两个来自不同组合锥的信号做
比较时，一侧多一级 mux 就比另一侧晚一个 delta 稳定，VCS 在 delta 窗口能采到中间
态 ⇒ 误报（Verilator 调度不同 ⇒ 不报）。修法：判据逐字不变，采样移到 always_ff。

扫描（轻量正则/配对，不用第三方 parser）：注释与字符串涂白 → `always_comb` 按
begin/end 配对取块（`endcase`/`endmodule` 因词边界不计；无 begin 止于 `;`）→
块内枚举 `assert (…)`/`assert property (…)` 与未被 assert 包裹的 `$error`/
`$fatal`（取最近 `if (…)`/`assert (…)` 为条件）→ 条件取括号深度最小的比较，无
比较取 `&&`/`||` 两侧；两侧各取最外层标识符（剥 `~`/`!`/括号/位选/cast，
`$isunknown(x)` 取 `x`）。

等级（启发式，依据写进 `*_src` 列）：HIGH = 两侧都可定位、至少一侧组合源且来源不同
（典型：mux 输出 vs 输入源、input vs 本文件 assign）；MEDIUM = 一侧定位不到驱动（层次/
包/例化/函数）且两侧不同源；LOW = 同源、常量/参数、两侧皆 flop 或两侧皆 input。

局限（自检/记录档，非精确判据）：不展开层次/包/函数，外部符号记 `?`（全大写按
参数）；多驱动只看身份集合；无守卫 case `$error` 记无条件；基线 key 不含行号。

用法：`uv run --no-project python utils/check_comb_asserts.py [--tsv F]
[--baseline B --ratchet] [--rtl-dir DIR]`。退出码 0 = 无新增 HIGH（或未开
ratchet）/ 1 = 有新增 HIGH / 2 = 用法或基线错误。细则见
`reports/experiment/comb-asserts-audit-20261202.md`。
"""
import argparse
import os
import re
import sys

LEVEL_ORDER = {"HIGH": 0, "MEDIUM": 1, "LOW": 2}
ALWAYS_RE = re.compile(r"\balways(_comb|_ff)?\b")
BEGIN_SCAN = re.compile(r"\bbegin\b|;")
COUNT_TOK = re.compile(r"\bbegin\b|\bend\b|;")
ASSERT_RE = re.compile(r"\bassert\s*(?:property\s*)?\(")
ERR_RE = re.compile(r"\$(?:error|fatal)\s*\(")
CMP_RE = re.compile(r"===|!==|==|!=|<=|>=|<|>")
LOGIC_OP = re.compile(r"&&|\|\|")
ASSIGN_RE = re.compile(r"(?:^|;|\bbegin\b|\bend\b|\belse\b)\s*([A-Za-z_]\w*)"
                       r"(?:\s*\[[^\]]*\]|\s*\.[A-Za-z_]\w*)*\s*(<=|=(?!=))", re.M)
CONT_ASSIGN_RE = re.compile(r"^\s*assign\s+([A-Za-z_]\w*)", re.M)
PARAM_RE = re.compile(r"\b(?:parameter|localparam|genvar)\b([^\n;]*)")
PORT_RE = re.compile(r"\b(input|output|inout)\b([^\n;()]*)")
IDENT_RE = re.compile(r"[A-Za-z_]\w*")
UPPER_CONST_RE = re.compile(r"^[A-Z][A-Z0-9_]*$")
CAST_RE = re.compile(r"^(?:[A-Za-z_]\w*|\d[\d_]*)\s*'\s*\(")
SYSFN_RE = re.compile(r"^\$(\w+)\s*\(")
ARG_TAKING = {"isunknown", "onehot", "onehot0", "countones", "bits"}


def blank_code(text):
    """把 //、/* */、字符串内容涂成空格，保留换行与字符位置。"""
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


def balanced(text, open_idx):  # text[open_idx]=='(' → (内文, 匹配 ')' 的下标)
    depth = 0
    for i in range(open_idx, len(text)):
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                return text[open_idx + 1:i], i
    return text[open_idx + 1:], len(text)


def block_extent(text, pos):
    """从 always 关键字位置 pos 起算块尾（不含）；无 begin 时止于 `;`。"""
    m = BEGIN_SCAN.search(text, pos)
    if not m or text[m.start()] == ";":
        semi = text.find(";", pos)
        return (semi + 1) if semi >= 0 else len(text)
    depth = 0
    for t in COUNT_TOK.finditer(text, pos):
        tok = t.group()
        if tok == "begin":
            depth += 1
        elif tok == "end":
            depth -= 1
            if depth == 0:
                return t.end()
    return len(text)


def find_always_blocks(text):
    """[(kind, start, end, line)]；kind ∈ {comb, ff}（无时钟沿的 always 归 comb）。"""
    blocks, pos = [], 0
    while True:
        m = ALWAYS_RE.search(text, pos)
        if not m:
            return blocks
        end = block_extent(text, m.end())
        g = m.group(1)
        if g in ("_comb", "_ff"):
            kind = "comb" if g == "_comb" else "ff"
        else:
            head = text[m.start():min(end, m.start() + 240)]
            cut = head.find("begin")
            head = head if cut < 0 else head[:cut]
            kind = "ff" if ("posedge" in head or "negedge" in head) else "comb"
        blocks.append((kind, m.start(), end, text.count("\n", 0, m.start()) + 1))
        pos = max(end, m.end())


def representative(expr):
    """返回 (标识符或 CONST, 是否常量)；剥一元/括号/位选/cast，`$isunknown(x)`→x。"""
    s = expr
    for _ in range(8):
        s = s.strip()
        while s.startswith("(") and s.endswith(")"):
            inner, close = balanced(s, 0)
            if close != len(s) - 1:
                break
            s = inner.strip()
        if not s:
            break
        if s[:1] in ("~", "!"):
            s = s[1:]; continue
        if s[:1] in ("+", "-") and len(s) > 1 and (s[1].isdigit() or s[1] == "'"):
            s = s[1:]; continue
        m = CAST_RE.match(s)
        if m:
            inner, close = balanced(s, s.index("(", m.start()))
            if not s[close + 1:].strip():
                s = inner; continue
        m = SYSFN_RE.match(s)
        if m:
            inner, close = balanced(s, s.index("(", m.start()))
            if not s[close + 1:].strip() and m.group(1) in ARG_TAKING:
                s = inner.split(",")[0]; continue
            return "CONST", True
        break
    s = s.strip()
    if (not s or re.match(r"^(?:\d[\d_]*)?'[sS]?[bodhBODH]", s)
            or re.match(r"^'[01]$", s) or re.match(r"^\d[\d_]*$", s)):
        return "CONST", True
    m = IDENT_RE.search(s)
    return (m.group(), False) if m else ("CONST", True)


def depth_maps(cond):  # (每字符前的圆括号深度, 方括号深度)
    par, brk, p, b = [], [], 0, 0
    for ch in cond:
        par.append(p); brk.append(b)
        p += (ch == "(") - (ch == ")")
        b += (ch == "[") - (ch == "]")
    return par, brk


def operand_bounds(cond, a, b, par, brk):  # (a,b) 深度上的左右操作数，忽略 `[...]`
    d, start, end = par[a], 0, len(cond)
    for i in range(a - 1, -1, -1):
        if par[i] < d or (par[i] == d and brk[i] == 0 and cond[i] in ",?:"):
            start = i + 1; break
        if par[i] == d and brk[i] == 0 and cond[i:i + 2] in ("&&", "||"):
            start = i + 2; break
    for i in range(b, len(cond)):
        if par[i] < d or (par[i] == d and cond[i] == ")"):
            end = i; break
        if par[i] == d and brk[i] == 0 and (cond[i:i + 2] in ("&&", "||") or cond[i] in ",?:"):
            end = i; break
    return cond[start:a], cond[b:end]


def pick_pair(cond):  # 优先比较运算符，其次逻辑运算符；取括号深度最小的一处
    par, brk = depth_maps(cond)
    for rx in (CMP_RE, LOGIC_OP):
        cand = [(par[m.start()], m) for m in rx.finditer(cond) if brk[m.start()] == 0]
        if cand:
            _, m = min(cand, key=lambda x: x[0])
            return operand_bounds(cond, m.start(), m.end(), par, brk)
    return None


def driver_map(text):  # sig -> set((kind, 块首行))；kind ∈ {comb, ff, assign}
    drv, inputs, params = {}, set(), set()
    for m in CONT_ASSIGN_RE.finditer(text):
        drv.setdefault(m.group(1), set()).add(("assign", text.count("\n", 0, m.start()) + 1))
    for kind, s, e, line in find_always_blocks(text):
        for m in ASSIGN_RE.finditer(text[s:e]):
            drv.setdefault(m.group(1), set()).add((kind, line))
    for m in PARAM_RE.finditer(text):
        for seg in m.group(1).split(","):
            ids = IDENT_RE.findall(seg.split("=")[0])
            if ids:
                params.add(ids[-1])
    for m in PORT_RE.finditer(text):
        if m.group(1) in ("input", "inout"):
            for seg in m.group(2).split(","):
                ids = IDENT_RE.findall(seg.split("=")[0])
                if ids:
                    inputs.add(ids[-1])
    return drv, inputs, params


def src_of(name, const, drv, inputs, params):
    if const:
        return "const", {"const"}
    if name in params or UPPER_CONST_RE.match(name):
        return "param", {"const"}
    if name in drv:
        return (",".join(f"{k}@{ln}" for k, ln in sorted(drv[name], key=lambda x: (x[1], x[0]))),
                {k for k, _ in drv[name]})
    return ("input", {"input"}) if name in inputs else ("?", set())


def classify(left_expr, right_expr, drv, inputs, params):
    ln, lc = representative(left_expr)
    rn, rc = representative(right_expr)
    ls, lk = src_of(ln, lc, drv, inputs, params)
    rs, rk = src_of(rn, rc, drv, inputs, params)
    if lc or rc or lk == {"const"} or rk == {"const"} or ln == rn:
        return "LOW", ls, rs, ln, rn
    if not lk or not rk:
        return "MEDIUM", ls, rs, ln, rn
    if lk <= {"ff", "input"} and rk <= {"ff", "input"}:
        return "LOW", ls, rs, ln, rn
    if lk == rk == {"comb"} and drv.get(ln) and drv.get(ln) == drv.get(rn):
        return "LOW", ls, rs, ln, rn
    return "HIGH", ls, rs, ln, rn


def guard_before(body, err_pos):
    """$error 之前最近的 assert/if 守卫；返回 (kind, cond) 或 (None, '')。"""
    window, best = body[:err_pos], None
    for m in re.finditer(r"\b(assert\s*(?:property\s*)?|if)\s*\(", window):
        cond, close = balanced(window, m.end() - 1)
        if ";" not in window[close + 1:]:
            best = ("assert" if m.group(1).startswith("assert") else "if", cond)
    return best if best else (None, "")


def make_row(rel, line, cond, drv, inputs, params):
    norm = re.sub(r"\s+", " ", cond).strip()
    if not norm:
        return {"file": rel, "line": line, "level": "LOW", "left": "-", "left_src": "-",
                "right": "-", "right_src": "-", "text": "(unconditional $error)"}
    pair = pick_pair(norm)
    if pair is None:
        level, ls, rs, ln, rn = "LOW", "?", "?", representative(norm)[0], ""
    else:
        level, ls, rs, ln, rn = classify(pair[0], pair[1], drv, inputs, params)
    return dict(file=rel, line=line, level=level, left=ln, left_src=ls,
                right=rn, right_src=rs, text=norm)


def scan_file(rel, text):  # (rows, 该文件的断言 site 计数)
    code = blank_code(text)
    blocks = find_always_blocks(code)
    drv, inputs, params = driver_map(code)
    rows, seen = [], set()

    def add(line, cond):
        row = make_row(rel, line, cond, drv, inputs, params)
        if (line, row["text"]) not in seen:
            seen.add((line, row["text"]))
            rows.append(row)

    inv = {"comb": 0, "ff": 0, "none": 0}
    for kind, s, e, _ in blocks:
        body = code[s:e]
        for m in ASSERT_RE.finditer(body):
            inv[kind] += 1
            if kind == "comb":
                add(code.count("\n", 0, s + m.start()) + 1, balanced(body, m.end() - 1)[0])
        for m in ERR_RE.finditer(body):
            inv[kind] += 1
            if kind != "comb":
                continue
            gkind, gcond = guard_before(body, m.start())
            if gkind != "assert":      # assert 分支已枚举
                add(code.count("\n", 0, s + m.start()) + 1, gcond)
    occupied = [(s, e) for _, s, e, _ in blocks]
    for rx in (ERR_RE, ASSERT_RE):
        for m in rx.finditer(code):
            if not any(s <= m.start() < e for s, e in occupied):
                inv["none"] += 1
    return rows, inv


def collect(root):
    rows, inv = [], {"comb": 0, "ff": 0, "none": 0}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for fn in sorted(filenames):
            if not fn.endswith(".sv"):
                continue
            path = os.path.join(dirpath, fn)
            rel = os.path.relpath(path, root).replace(os.sep, "/")
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
            except OSError as exc:
                print(f"[warn] skip {path}: {exc}", file=sys.stderr); continue
            frows, finv = scan_file(rel, text)
            rows.extend(frows)
            for k in inv:
                inv[k] += finv[k]
    rows.sort(key=lambda r: (LEVEL_ORDER[r["level"]], r["file"], r["line"], r["left"]))
    return rows, inv


def base_key(row):
    return (row["file"], row["left"], row["right"], row["text"])


def load_baseline(path):
    keys, levels = set(), {}
    with open(path, "r", encoding="utf-8") as fh:
        for raw in fh:
            f = raw.rstrip("\n").split("\t")
            if len(f) < 8 or f[0].startswith("#"):
                continue
            row = {"file": f[0], "level": f[2], "left": f[3], "right": f[5], "text": f[7]}
            keys.add(base_key(row)); levels[base_key(row)] = row["level"]
    return keys, levels


def write_tsv(path, rows):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        for r in rows:
            fh.write("\t".join([r["file"], str(r["line"]), r["level"], r["left"],
                                r["left_src"], r["right"], r["right_src"],
                                r["text"].replace("\t", " ")]) + "\n")


def print_human(root, rows, inv):
    cur = None
    for r in rows:
        if r["level"] != cur:
            cur = r["level"]
            print(f"\n== {cur} ==")
        print(f"{os.path.join(root, r['file'])}:{r['line']}  {r['level']:<6} {r['left']} vs "
              f"{r['right']}  [{r['left_src']} | {r['right_src']}]  {r['text'][:96]}")
    c = {lv: sum(1 for r in rows if r["level"] == lv) for lv in LEVEL_ORDER}
    print(f"\n[scope] 断言 site：always_comb={inv['comb']} always_ff={inv['ff']} "
          f"initial/module 级={inv['none']} 合计={sum(inv.values())}")
    print(f"[comb] 清单 {len(rows)} 条：HIGH={c['HIGH']} MEDIUM={c['MEDIUM']} "
          f"LOW={c['LOW']}（root={root}）")


def main(argv=None):
    ap = argparse.ArgumentParser(description="always_comb 内 SIM 断言的跨锥 delta 风险清单")
    ap.add_argument("--rtl-dir", default="rtl", help="扫描根目录（默认 rtl）")
    ap.add_argument("--tsv", help="把全量结果写成 TSV")
    ap.add_argument("--baseline", help="基线 TSV（与 --ratchet 搭配）")
    ap.add_argument("--ratchet", action="store_true", help="只对基线之外的新 HIGH 返回 1")
    args = ap.parse_args(argv)
    if not os.path.isdir(args.rtl_dir):
        print(f"[error] rtl dir not found: {args.rtl_dir}", file=sys.stderr); return 2
    if args.ratchet and not args.baseline:
        print("[error] --ratchet requires --baseline PATH", file=sys.stderr); return 2
    if args.baseline and not os.path.isfile(args.baseline):
        print(f"[error] baseline not found: {args.baseline}", file=sys.stderr); return 2
    rows, inv = collect(args.rtl_dir)
    print_human(args.rtl_dir, rows, inv)
    if args.tsv:
        write_tsv(args.tsv, rows)
        print(f"[tsv] wrote {len(rows)} rows -> {args.tsv}")
    if not args.ratchet:
        return 0

    keys, levels = load_baseline(args.baseline)
    new_high = [r for r in rows if r["level"] == "HIGH" and
                (base_key(r) not in keys or levels.get(base_key(r)) != "HIGH")]
    if not new_high:
        print("[ratchet] PASS：无新增 HIGH（基线条目与非 HIGH 一律不阻断）")
        return 0
    print(f"[ratchet] FAIL：{len(new_high)} 条基线之外的 HIGH ——")
    for r in new_high:
        print(f"  {os.path.join(args.rtl_dir, r['file'])}:{r['line']}  {r['left']} vs "
              f"{r['right']}  [{r['left_src']} | {r['right_src']}]  {r['text'][:96]}")
    return 1

if __name__ == "__main__": sys.exit(main())
