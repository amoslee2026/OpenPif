#!/usr/bin/env python3
"""check_timing_gated_paths.py — 枚举 `OPENPIF_CFG_TIMING` 门控实体并判 TB 覆盖

动机（2026-12-02）：TIMING 档路径（F1 的 `sq_fifo`/索引分配）默认档不实例化，官方
19/97 例/PERF i10 零覆盖；`sq_fifo` 复位 bug 靠 CoreMark cycle 2376 才撞到。

扫描 `rtl/**/*.sv` 的 `ifdef OPENPIF_CFG_TIMING` 真分支与 `ifndef` 的 else：
  inst / decl / always（块内首个非 automatic 赋值 LHS）/ stmt（区域内
  `assign <sig> =`、`<sig>[...] =`，补 spec 三类外的门控组合选择，如 `sq_idx_o`）。
`localparam` 记 param；嵌套非 TIMING 宏按父状态继承（保守不漏）。

覆盖：在 `verification/tb/unit`、`verification/tb/integration`、`verification/testcases`、`utils/dbg` 文本里搜实体名字面量；
任一 TB 出现 `OPENPIF_CFG_TIMING` 也算 covered（分别标证据），否则 NOCOVER。
棘轮 `--baseline --ratchet` 只对**新增 NOCOVER**返回 1（key=file,kind,name，无行号）。
局限：字面量≠功能覆盖；层次引用/宏别名可能漏；不展开 `include`。
用法: uv run --no-project python utils/check_timing_gated_paths.py
      [--tsv F] [--baseline B --ratchet] [--rtl-dir DIR] [--roots a,b]
退出码: 0=无新增（或未开 ratchet）/1=有新增/2=用法或基线错误
"""
import argparse
import os
import pathlib
import re
import sys

TIMING = "OPENPIF_CFG_TIMING"
DIRECTIVE = re.compile(r"^\s*`(ifdef|ifndef|elsif|else|endif)\b\s*(\w+)?")
INST_MOD = re.compile(r"\b(openpif_[A-Za-z0-9_]+)\b")
DECL = re.compile(r"^\s*(input|output|inout|logic|wire|reg|bit|localparam)\b(.*)$")
ALWAYS = re.compile(r"\balways(_comb|_ff|_latch)?\b")
LHS = re.compile(r"(?:\A|^|[;{}]|\bbegin\b|\bend\b)\s*([A-Za-z_]\w*)"
                 r"(?:\s*\[[^\]]*\]|\s*\.[A-Za-z_]\w*)*\s*(<=|=(?!=))", re.M)
STMT = re.compile(r"^\s*(?:assign\s+)?([A-Za-z_]\w*)(?:\s*\[[^\]]*\])?\s*(<=|=(?!=))", re.M)
BLOCK = re.compile(r"\bbegin\b|;")
TOK = re.compile(r"\bbegin\b|\bend\b|;")
IDENT = re.compile(r"[A-Za-z_]\w*")
WS = re.compile(r"\s*")
TEXT_EXT = {".sv", ".svh", ".v", ".vh", ".S", ".s", ".c", ".h", ".cpp", ".py", ".sh",
            ".md", ".ld", ".json", ".txt", ".f", ".vlt", ".cfg", ".yml", ".yaml",
            ".toml", ".mk", ".tcl"}
KIND_RANK = {"ff": 0, "inst": 1, "comb": 2, "assign": 3, "decl": 4, "param": 5}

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


def block_end(seg, pos):  # always 块尾（无 begin 时止于 ';'）
    m = BLOCK.search(seg, pos)
    if not m or seg[m.start()] == ";":
        semi = seg.find(";", pos)
        return semi + 1 if semi >= 0 else len(seg)
    depth = 0
    for t in TOK.finditer(seg, pos):
        tok = t.group()
        if tok == "begin":
            depth += 1
        elif tok == "end":
            depth -= 1
            if depth == 0:
                return t.end()
    return len(seg)


def active_ranges(lines):  # TIMING 定义时才编译的行区间（含块内指令行）
    out, stack, active, cur = [], [], False, None
    for i, line in enumerate(lines):
        m = DIRECTIVE.match(line)
        if not m:
            if active:
                cur[1] = i
            continue
        op, mac, parent = m.group(1), m.group(2), active
        if op in ("ifdef", "ifndef"):
            t, first = mac == TIMING, mac == TIMING and op == "ifdef"
            stack.append([t, first, parent])       # [is_timing, first, base]
            na = first if t else parent
        elif op == "elsif":
            st = stack[-1] if stack else [False, False, parent]
            na = True if mac == TIMING else (False if st[0] else st[2])
        elif op == "else":
            st = stack[-1] if stack else [False, False, parent]
            if st[0]:
                st[1] = not st[1]
            na = st[1] if st[0] else st[2]
        else:
            na = stack.pop()[2] if stack else parent
        if not na and cur: out.append(cur); cur = None
        if na and cur is None: cur = [i + 1, i + 1]
        active = na
    if cur:
        out.append(cur)
    return out


def parse_instance(seg, m):  # m 是模块名；返回 (实例名, 模块名) 或 None
    k = m.end() + WS.match(seg[m.end():]).end()
    if seg[k:k + 1] in (":", ".", "(", ")"):
        return None
    if seg[k:k + 1] == "#":
        p = seg.find("(", k)
        if p < 0:
            return None
        _, k = balanced(seg, p)
        k += 1 + WS.match(seg[k + 1:]).end()
    mm = IDENT.match(seg, k)
    if not mm:
        return None
    j = mm.end() + WS.match(seg[mm.end():]).end()
    if seg[j:j + 1] != "(":
        return None
    prev = seg[max(0, m.start() - 16):m.start()].strip()
    if re.search(r"\b(module|endmodule|import|typedef|interface)$", prev):
        return None
    return mm.group(), m.group(1)


def region_entities(seg, base_line):
    ents, seen = [], set()

    def add(off, kind, name, detail=""):
        if kind in KIND_RANK and name and (kind, name) not in seen:
            seen.add((kind, name))
            ents.append({"line": base_line + seg.count("\n", 0, off), "kind": kind,
                         "name": name, "detail": detail, "evidence": ""})

    for m in INST_MOD.finditer(seg):
        inst = parse_instance(seg, m)
        if inst:
            add(m.start(), "inst", inst[1], inst[0])
    for m in STMT.finditer(seg):
        ls, le = seg.rfind("\n", 0, m.start()) + 1, seg.find("\n", m.start())
        txt = seg[ls:le if le >= 0 else len(seg)]
        if "automatic" not in txt and m.group(1) not in ("assign", "localparam"):
            add(m.start(), "assign", m.group(1))
    for m in ALWAYS.finditer(seg):
        e, name = block_end(seg, m.end()), ""
        for lm in LHS.finditer(seg, m.end(), e):
            ls, le = seg.rfind("\n", 0, lm.start()) + 1, seg.find("\n", lm.start())
            if "automatic" not in seg[ls:le if le >= 0 else len(seg)]:
                name = lm.group(1)
                break
        fallback = f"always@{base_line + seg.count(chr(10), 0, m.start())}"
        add(m.start(), "ff" if m.group(1) == "_ff" else "comb", name or fallback, m.group(0))
    pos = 0
    for line in seg.split("\n"):
        m = DECL.match(line)
        if m:
            kind = "param" if m.group(1) == "localparam" else "decl"
            for part in m.group(2).split("=")[0].split(","):
                ids = IDENT.findall(part)
                nm = ids[-1] if ids else ""
                if nm and nm not in ("logic", "wire", "reg", "bit", "signed", "unsigned"):
                    add(pos, kind, nm)
        pos += len(line) + 1
    return ents


def scan_rtl(root):
    raw = []
    for dp, dn, fn in os.walk(root):
        dn.sort()
        for f in sorted(fn):
            if not f.endswith(".sv"):
                continue
            path = os.path.join(dp, f); rel = os.path.relpath(path, root).replace(os.sep, "/")
            try:
                code = blank_code(open(path, encoding="utf-8", errors="replace").read())
            except OSError as exc:
                print(f"[warn] skip {path}: {exc}", file=sys.stderr); continue
            lines = code.split("\n")
            for a, b in active_ranges(lines):
                for e in region_entities("\n".join(lines[a:b + 1]), a + 1):
                    raw.append(dict(e, file=rel))
    best = {}  # 同文件同名只留最危险的 kind
    for e in raw:
        k = (e["file"], e["name"])
        if k not in best or KIND_RANK[e["kind"]] < KIND_RANK[best[k]["kind"]]:
            best[k] = e
    return sorted(best.values(), key=lambda e: (e["file"], e["line"], e["kind"]))


def mark_coverage(ents, roots):  # 覆盖根内一次遍历，同时找实体字面量与 TIMING 宏
    macro = False
    for root in roots:
        if not os.path.isdir(root):
            continue
        for dp, dn, fn in os.walk(root):
            for f in fn:
                p = os.path.join(dp, f)
                try:
                    if os.path.splitext(f)[1] not in TEXT_EXT or os.path.getsize(p) > 4_000_000:
                        continue
                    txt = open(p, encoding="utf-8", errors="replace").read()
                except OSError:
                    continue
                if TIMING in txt:
                    macro = True
                for e in ents:
                    if not e["evidence"] and e["name"] in txt:
                        e["evidence"] = p
    for e in ents:
        e["covered"] = "yes" if (e["evidence"] or macro) else "NOCOVER"
        if not e["evidence"] and macro:
            e["evidence"] = f"<{TIMING} in TB>"
    return macro


def load_baseline(path):
    st = {}
    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            f = raw.rstrip("\n").split("\t")
            if len(f) >= 5 and not f[0].startswith("#"):
                st[(f[0], f[2], f[3])] = f[4]
    return st

def write_tsv(path, ents):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        for e in ents:
            fh.write("\t".join([e["file"], str(e["line"]), e["kind"], e["name"],
                                e["covered"], e["evidence"], e["detail"]]) + "\n")


def report(ents, macro):
    nc = sum(1 for e in ents if e["covered"] == "NOCOVER")
    print(f"[timing] 实体 {len(ents)} = covered {len(ents) - nc} + NOCOVER {nc}"
          f"；TB 侧 {TIMING} 提及: {'yes' if macro else 'no'}")
    for e in sorted(ents, key=lambda x: (x["covered"] != "NOCOVER",
                                         KIND_RANK.get(x["kind"], 9), x["file"], x["line"])):
        ev = f"  <- {e['evidence']}" if e["evidence"] else ""
        det = f" ({e['detail']})" if e["detail"] else ""
        print(f"{e['file']}:{e['line']}  {e['kind']:<6} {e['name']}{det}  {e['covered']}{ev}")


def main(argv=None):
    ap = argparse.ArgumentParser(description="OPENPIF_CFG_TIMING 门控实体的 TB 覆盖清单")
    ap.add_argument("--rtl-dir", default="rtl")
    ap.add_argument("--tsv")
    ap.add_argument("--baseline")
    ap.add_argument("--ratchet", action="store_true")
    ap.add_argument("--roots", default="verification/tb/unit,verification/tb/integration,verification/testcases,utils/dbg")
    ap.add_argument("--tickets", default=None, help="已立案（待补 TIMING-only TB）的实体表：file<TAB>kind<TAB>name<TAB>ticket")
    args = ap.parse_args(argv)
    if not os.path.isdir(args.rtl_dir):
        print(f"[error] rtl dir not found: {args.rtl_dir}", file=sys.stderr); return 2
    if args.ratchet and not args.baseline:
        print("[error] --ratchet requires --baseline PATH", file=sys.stderr); return 2
    if args.baseline and not os.path.isfile(args.baseline):
        print(f"[error] baseline not found: {args.baseline}", file=sys.stderr); return 2
    ents = scan_rtl(args.rtl_dir)
    macro = mark_coverage(ents, [r for r in args.roots.split(",") if r])
    report(ents, macro)
    if args.tsv:
        write_tsv(args.tsv, ents)
        print(f"[tsv] wrote {len(ents)} rows -> {args.tsv}")
    tickets = {}
    if args.tickets:
        tp = pathlib.Path(args.tickets)
        if tp.is_file():
            for line in tp.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                f = line.split("\t")
                if len(f) >= 4:
                    tickets[(f[0], f[1], f[2])] = f[3]

    if not args.ratchet:
        return 0
    base = load_baseline(args.baseline)
    new = [e for e in ents if e["covered"] == "NOCOVER" and base.get((e["file"], e["kind"], e["name"])) != "NOCOVER"]
    tk = lambda e: tickets.get((e["file"], e["kind"], e["name"]))
    ticketed = [e for e in new if tk(e)]
    for e in ticketed:
        print(f"[ticket] {e['file']}:{e['line']} {e['kind']} {e['name']} -> {tk(e)}（已立案，待补 TIMING-only TB）")
    new = [e for e in new if not tk(e)]
    if not new: print("[ratchet] PASS：无新增 NOCOVER（既有 NOCOVER 与已立案项只记录）"); return 0
    print(f"[ratchet] FAIL：{len(new)} 条基线之外的 NOCOVER ——")
    for e in new:
        print(f"  {e['file']}:{e['line']}  {e['kind']} {e['name']}")
    return 1

if __name__ == "__main__":
    sys.exit(main())
