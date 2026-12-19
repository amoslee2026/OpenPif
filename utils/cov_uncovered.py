#!/usr/bin/env python3
"""cov_uncovered.py — URG text 报告（modinfo.txt）→ uncovered.tsv。

输入：`urg -format both` 生成的 `modinfo.txt`（按 module definition 分节，
`Module Instance` 分节只有分数表，被跳过）。
输出：TSV，表头 `file line type count item`：
  line   未覆盖源码行（count = 该行记录的执行总次数）
  branch 未覆盖分支，按源码行聚合（count = 未覆盖 outcome 数，item = IF/CASE）
  cond   未覆盖条件，按（行, 表达式）聚合（count = 未覆盖组合数）
  toggle 未覆盖信号/端口（line = 0，item = 信号名，count = 三个翻转方向中为 No 的个数）
  fsm    未覆盖状态/迁移（item = "<fsm>:<state|edge>"）

只保留 rtl/ 下的文件（cm_hier 已把 TB 排除在覆盖子树外，这里再兜一层）。

文件归属：VCS 把 `` `include`` 展开后的行记在**主文件**名下，modinfo 的
`Source File(s)` 只列主文件。Line 分节自带 `FILE:` 标注（精确）；Branch/Cond
按明细区源码文本回推，FSM 按状态变量名出现次数回推。回推不了的少数行走
WARN 统计（`multi-file rows fell back to primary file`）。
"""
import re
import sys
from pathlib import Path

RE_MOD = re.compile(r"^Module : (\S+)\s*$")
RE_INST = re.compile(r"^Module Instance :")
RE_SRC = re.compile(r"^Source File\(s\) :")
RE_SEC = re.compile(r"^(Line|Cond|Toggle|FSM|Branch) Coverage for Module : (\S+)\s*$")
RE_LINE = re.compile(r"^\s*(\d+)\s+(\d+)/(\d+)\s+==>")
RE_BRS = re.compile(r"^(IF|CASE)\s+(\d+)\s+(\d+)\s+(\d+)\s")
RE_COND_LINE = re.compile(r"^\s*LINE\s+(\d+)\s*$")
RE_COND_EXPR = re.compile(r"^\s*EXPRESSION\s+(.+?)\s*$")
RE_COND_ROW = re.compile(r"^\s*([01](?:\s+[01])+)\s+(Covered|Not Covered)\s*$")
RE_TOGGLE = re.compile(
    r"^(\S+)\s+(Yes|No)\s+(Yes|No)\s+(Yes|No)(?:\s+(INPUT|OUTPUT|INOUT))?\s*$")
RE_FSM_NAME = re.compile(r"^Summary for FSM :: (\S+)\s*$")
RE_FSM_EDGE = re.compile(r"^(\S+)\s+(\d+)\s+(Covered|Not Covered)\s*$")
# 模块由 `include 拆成多个文件时，Line 分节用 `FILE:` 标注当前文件；
# Branch/Cond/FSM 分节没有该标注，靠明细区的源码文本/FSM 名回推。
RE_FILE = re.compile(r"^\s*FILE:\s*(\S+)\s*$")
RE_DETAIL_SRC = re.compile(r"^\s*(\d+)\s\s+(\S.*)$")

ROOT = Path(__file__).resolve().parent.parent
_SRC = {}


def norm_file(p):
    p = p.strip()
    i = p.find("/rtl/")
    if i >= 0:
        return p[i + 1:]
    return p if p.startswith("rtl/") else p


def norm_ws(s):
    return " ".join(s.split())


def src_text(f):
    if f not in _SRC:
        p = ROOT / f
        _SRC[f] = p.read_text(errors="replace") if p.is_file() else ""
    return _SRC[f]


def src_lines(f):
    if f + "\0lines" not in _SRC:
        _SRC[f + "\0lines"] = src_text(f).splitlines()
    return _SRC[f + "\0lines"]


def parse(modinfo):
    items = {}          # (file, line, type, item) -> count
    ambiguous = set()   # include-based rows that needed source-text/FSM-name回推
    unresolved = set()  # include-based rows that fell back to the primary file

    cur_mod = None
    files = []          # Source File(s) 列表（通常是主文件）
    inc_files = []      # Line 分节 FILE: 标注出的 include 文件
    cur_file = ""
    detail_text = {}    # 行号 -> 归一化源码文本（Branch/Cond 明细区）
    reading_src = False
    section = None
    cond_line = None
    cond_expr = ""
    fsm_name = ""
    pending = []        # Branch 汇总行（明细区在其后，延后到分节结束再定位）

    def candidates():
        out = []
        for f in files + inc_files:
            if f not in out:
                out.append(f)
        return out

    def resolve_branch(ln, mod):
        txt = detail_text.get(ln)
        if txt:
            hits = []
            for c in candidates():
                lines = src_lines(c)
                if 0 < ln <= len(lines) and norm_ws(lines[ln - 1]) == txt:
                    hits.append(c)
            if len(hits) == 1:
                ambiguous.add(mod)
                return hits[0]
            if hits:
                ambiguous.add(mod)
                return hits[0]
        if len(candidates()) > 1:
            unresolved.add(mod)
        return files[0] if files else ""

    def resolve_fsm(name, mod):
        base = re.sub(r"_\d+$", "", name.split(":")[0])
        best, best_n = "", 0
        for c in candidates():
            n = len(re.findall(r"\b" + re.escape(base) + r"\b", src_text(c)))
            if n > best_n:
                best, best_n = c, n
        if best_n == 0:
            if len(candidates()) > 1:
                unresolved.add(mod)
            return files[0] if files else ""
        ambiguous.add(mod)
        return best

    def flush_pending():
        for ln, cnt, kind, mod in pending:
            add("branch", ln, cnt, kind, mod, resolve_branch(ln, mod))
        pending.clear()

    def add(ftype, line, count, item, mod, file=""):
        f = file or (cur_file or (files[0] if files else ""))
        if not f.startswith("rtl/"):
            return
        if ftype == "cond":
            item = item[:120]
        key = (f, int(line), ftype, item)
        if ftype == "cond":
            items[key] = items.get(key, 0) + int(count)
        else:
            items[key] = max(items.get(key, 0), int(count))

    for line in modinfo.read_text(errors="replace").splitlines():
        m = RE_MOD.match(line)
        if m:
            flush_pending()
            cur_mod, files = m.group(1), []
            inc_files, cur_file, detail_text = [], "", {}
            reading_src, section, cond_line = False, None, None
            continue
        if RE_INST.match(line):
            flush_pending()
            cur_mod, reading_src, section = None, False, None
            continue
        if RE_SRC.match(line):
            reading_src = True
            continue
        if reading_src:
            s = line.strip()
            if s.startswith("/") or s.startswith("rtl/"):
                files.append(norm_file(s))
                continue
            if s:
                reading_src = False

        m = RE_SEC.match(line)
        if m:
            flush_pending()
            section = m.group(1)
            cond_line = None
            continue
        if cur_mod is None or section is None:
            continue

        if section == "Line":
            m = RE_FILE.match(line)
            if m:
                cur_file = norm_file(m.group(1))
                if cur_file not in inc_files:
                    inc_files.append(cur_file)
                continue
            m = RE_LINE.match(line)
            if m:
                ln, cov, tot = map(int, m.groups())
                if cov == 0:
                    add("line", ln, tot, "", cur_mod)
            continue

        if section == "Branch":
            m = RE_DETAIL_SRC.match(line)
            if m:
                ln, txt = int(m.group(1)), norm_ws(m.group(2))
                detail_text.setdefault(ln, txt)
                continue
            m = RE_BRS.match(line)
            if m:
                kind, ln, tot, cov = m.group(1), int(m.group(2)), int(m.group(3)), int(m.group(4))
                if cov < tot:
                    pending.append((ln, tot - cov, kind, cur_mod))
            continue

        if section == "Cond":
            m = RE_DETAIL_SRC.match(line)
            if m:
                ln, txt = int(m.group(1)), norm_ws(m.group(2))
                detail_text.setdefault(ln, txt)
                continue
            m = RE_COND_LINE.match(line)
            if m:
                cond_line, cond_expr = int(m.group(1)), ""
                continue
            m = RE_COND_EXPR.match(line)
            if m:
                cond_expr = m.group(1)
                continue
            if cond_line is not None:
                m = RE_COND_ROW.match(line)
                if m and m.group(2) == "Not Covered":
                    add("cond", cond_line, 1, cond_expr, cur_mod,
                        resolve_branch(cond_line, cur_mod))
            continue

        if section == "Toggle":
            m = RE_TOGGLE.match(line)
            if m:
                nos = sum(1 for g in m.groups()[1:4] if g == "No")
                if nos:
                    add("toggle", 0, nos, m.group(1), cur_mod)
            continue

        if section == "FSM":
            m = RE_FSM_NAME.match(line)
            if m:
                fsm_name = m.group(1)
                continue
            m = RE_FSM_EDGE.match(line)
            if m and m.group(3) == "Not Covered":
                item = "%s:%s" % (fsm_name, m.group(1))
                add("fsm", int(m.group(2)), 1, item, cur_mod,
                    resolve_fsm(fsm_name, cur_mod))
            continue

    flush_pending()
    rows = [(f, ln, t, c, it) for (f, ln, t, it), c in items.items()]
    rows.sort(key=lambda r: (r[0], r[1], r[2], r[4]))
    return rows, ambiguous, unresolved


def main():
    if len(sys.argv) != 3:
        sys.stderr.write("usage: cov_uncovered.py <modinfo.txt> <uncovered.tsv>\n")
        return 2
    rows, ambiguous, unresolved = parse(Path(sys.argv[1]))
    out = Path(sys.argv[2])
    out.parent.mkdir(parents=True, exist_ok=True)
    with out.open("w") as fh:
        fh.write("file\tline\ttype\tcount\titem\n")
        for f, ln, t, c, it in rows:
            fh.write("%s\t%d\t%s\t%d\t%s\n" % (f, ln, t, c, it))
    counts = {}
    for r in rows:
        counts[r[2]] = counts.get(r[2], 0) + 1
    print("uncovered rows=%d %s" % (len(rows), counts))
    if ambiguous:
        print("multi-file modules resolved via source text/FSM name: %d" % len(ambiguous))
    if unresolved:
        print("WARN: multi-file rows fell back to primary file: %d" % len(unresolved))
    return 0


if __name__ == "__main__":
    sys.exit(main())
