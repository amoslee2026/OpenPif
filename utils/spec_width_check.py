#!/usr/bin/env python3
"""Cross-check RTL packed struct widths against the numbers claimed in the docs.

Source of truth (computed): rtl/common/openpif_types_pkg.sv + openpif_params_pkg.sv.
Claims (declared): spec/design/microarch/{interface,backend,rename_dispatch}.md and
spec/design/area_power.md, each located by a regex on a documented line.

Exit code 0 only when every claim matches the RTL.  Claims are located by content
regex over the whole doc; a moved line is reported as a warning (never a failure),
and only a missing claim is an error.  `--self-test` injects synthetic mismatches
in memory (repo docs untouched) and asserts the checker detects them.
"""

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TYPES = ROOT / "rtl" / "common" / "openpif_types_pkg.sv"
PARAMS = ROOT / "rtl" / "common" / "openpif_params_pkg.sv"
DOCS = {
    "interface": ROOT / "spec" / "design" / "microarch" / "interface.md",
    "backend": ROOT / "spec" / "design" / "microarch" / "backend.md",
    "rename": ROOT / "spec" / "design" / "microarch" / "rename_dispatch.md",
    "area": ROOT / "spec" / "design" / "area_power.md",
}


# --------------------------------------------------------------------------- #
# minimal SV expression / typedef parser
# --------------------------------------------------------------------------- #
def strip_comments(text):
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def _split_top(s, sep):
    """Split on `sep` at bracket depth 0."""
    out, buf, depth = [], [], 0
    i = 0
    while i < len(s):
        c = s[i]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        if depth == 0 and s.startswith(sep, i):
            out.append("".join(buf))
            buf = []
            i += len(sep)
            continue
        buf.append(c)
        i += 1
    out.append("".join(buf))
    return out


def _clog2(n):
    n = int(n)
    return 0 if n <= 1 else (n - 1).bit_length()


def rewrite_ternary(e):
    """Rewrite the first SV `cond ? a : b` into a Python conditional."""
    if "?" not in e:
        return e
    idx = e.index("?")
    depth, start = 0, 0
    for i in range(idx, -1, -1):
        c = e[i]
        if c in ")]}":
            depth += 1
        elif c in "([{":
            if depth == 0:
                start = i + 1
                break
            depth -= 1
    depth, colon = 0, None
    for j in range(idx + 1, len(e)):
        c = e[j]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == ":" and depth == 0:
            colon = j
            break
    if colon is None:
        raise ValueError(f"cannot parse ternary: {e!r}")
    depth, end = 0, len(e)
    k = colon + 1
    while k < len(e):
        c = e[k]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            if depth == 0:
                break
            depth -= 1
        elif c == "," and depth == 0:
            break
        k += 1
    end = k
    cond, a, b = e[start:idx], e[idx + 1:colon], e[colon + 1:end]
    return (e[:start] + f"(({rewrite_ternary(a)}) if ({rewrite_ternary(cond)}) "
            f"else ({rewrite_ternary(b)}))" + e[end:])


def sv_eval(expr, params):
    """Evaluate a constant SV width expression (ints, $clog2, ?:)."""
    e = rewrite_ternary(expr.replace("$clog2", "clog2")).strip()
    e = e.replace("/", "//")
    # SV 布尔运算符 → Python（2026-12-02）：参数值里会出现 `ENABLE_RVV && VEC_EXEC_READY`
    # 这类表达式，直接 eval 会 SyntaxError。顺序敏感：先 `&&`/`||` 再单个 `!`。
    e = e.replace("&&", " and ").replace("||", " or ")
    e = e.replace("===", "==").replace("!==", "!=")
    e = re.sub(r"!(?!=)", " not ", e)
    names = {"clog2": _clog2, "True": True, "False": False}
    names.update(params)
    return int(eval(e, {"__builtins__": {}}, names))  # noqa: S307 - constants only


def parse_params(path, base=None):
    text = strip_comments(path.read_text(encoding="utf-8"))
    params, defined = dict(base or {}), set()
    pending: list[tuple[str, str]] = []
    stack = []  # [parent_active, current_active, any_branch_taken]

    def active():
        return stack[-1][1] if stack else True

    for raw in text.splitlines():
        line = raw.strip()
        m = re.match(r"`(ifdef|ifndef)\s+(\w+)", line)
        if m:
            parent = active()
            val = m.group(2) in defined
            if m.group(1) == "ifndef":
                val = not val
            stack.append([parent, parent and val, val])
            continue
        if re.match(r"`else\b", line):
            if stack:
                parent = stack[-1][0]
                branch = not stack[-1][2]
                stack[-1][1] = parent and branch
                stack[-1][2] = True
            continue
        if re.match(r"`endif\b", line):
            if stack:
                stack.pop()
            continue
        if not active():
            continue
        m = re.match(r"(?:parameter|localparam)\s+(?:int|bit|logic(?:\s*\[[^\]]*\])?)\s+(\w+)"
                     r"\s*=\s*([^;]+);", line)
        if not m or "'" in m.group(2):
            continue
        name, expr = m.group(1), m.group(2)
        pending.append((name, expr))
    # 两遍求值（2026-12-02）：参数可以引用**后定义**的其它参数（如
    # `RVV_VEC_PORT = ENABLE_RVV && VEC_EXEC_READY`），一遍 eval 会 NameError。
    for _ in range(4):
        left = []
        for name, expr in pending:
            try:
                params[name] = sv_eval(expr, params)
            except NameError:
                left.append((name, expr))
            except Exception as exc:  # pragma: no cover - malformed pkg
                raise SystemExit(f"cannot evaluate parameter {name} = {expr!r}: {exc}")
        if not left:
            break
        pending = left
    for name, expr in pending:
        # 仍解析不了 ⇒ 依赖的是**本包之外**的常量；按"特性默认关"取 0，并留一行提示。
        print(f"[spec_width] warn: {name} = {expr!r} 引用外部常量，按 0 处理", file=sys.stderr)
        params[name] = 0
    return params


class SVPkg:
    def __init__(self, path, params):
        self.params = params
        text = strip_comments(path.read_text(encoding="utf-8"))
        self.enums = {}   # name -> (width, {enum: value})
        self.structs = {}  # name -> [(field, type_or_None, dims)]
        for m in re.finditer(r"typedef\s+enum\s+logic\s*\[([^\]]+)\]\s*\{(.*?)\}\s*(\w+)\s*;",
                             text, re.S):
            width = self.range_width(m.group(1))
            vals = {}
            for item in _split_top(m.group(2), ","):
                im = re.match(r"\s*(\w+)\s*=\s*(?:\d*)?'[sS]?[dD](\d+)", item)
                if im:
                    vals[im.group(1)] = int(im.group(2))
            self.enums[m.group(3)] = (width, vals)
        for m in re.finditer(r"typedef\s+struct\s+packed\s*\{(.*?)\}\s*(\w+)\s*;",
                             text, re.S):
            fields = []
            for stmt in m.group(1).split(";"):
                stmt = stmt.strip()
                if not stmt:
                    continue
                fm = re.match(r"(?:logic)\s*((?:\[[^\]]+\])*)\s+(\w+)$", stmt)
                if fm:
                    dims = re.findall(r"\[([^\]]+)\]", fm.group(1))
                    fields.append((fm.group(2), "logic", dims))
                    continue
                fm = re.match(r"(\w+)\s+(\w+)$", stmt)
                if fm:
                    fields.append((fm.group(2), fm.group(1), []))
                    continue
                raise SystemExit(f"{path.name}: unparsed struct field {stmt!r}")
            self.structs[m.group(2)] = fields
        self._cache = {}

    def range_width(self, rng):
        parts = _split_top(rng, ":")
        if len(parts) != 2:
            raise SystemExit(f"bad range [{rng}]")
        hi, lo = (sv_eval(p, self.params) for p in parts)
        return hi - lo + 1 if hi >= lo else lo - hi + 1

    def width(self, name):
        if name == "logic":
            return 1
        if name in self._cache:
            return self._cache[name]
        if name in self.enums:
            w = self.enums[name][0]
        elif name in self.structs:
            w = sum(self.field_width(f, t, d) for f, t, d in self.structs[name])
        else:
            raise SystemExit(f"unknown type {name}")
        self._cache[name] = w
        return w

    def field_width(self, fname, ftype, dims):
        w = self.width(ftype)
        for d in dims:
            w *= self.range_width(d)
        return w

    def field(self, sname, fname):
        for f, t, d in self.structs[sname]:
            if f == fname:
                return self.field_width(f, t, d)
        return None

    def has(self, sname, fname):
        return any(f == fname for f, _, _ in self.structs[sname])

    def struct_width(self, sname):
        return self.width(sname)


# --------------------------------------------------------------------------- #
# claims
# --------------------------------------------------------------------------- #
# Each claim: id, symbol, doc key, documented line, regex with one/two numeric
# capture groups, and the expected declared value.  `computed` is filled from RTL.
CLAIMS = [
    # ---- IQ entry layout (backend.md §3.2, 204 b after ftq_id widening (I-549))
    dict(id="iq_entry_width", symbol="iq_entry", doc="backend", line=94,
         regex=r"每项\s*(\d+)\s*bit", expected=204),
    dict(id="iq_module_entries", symbol="iq.entries+width", doc="backend", line=53,
         regex=r"(\d+)\s*/\s*(\d+)\s*/\s*(\d+)\s*项\s*×\s*(\d+)\s*bit",
         expected=(128, 40, 96, 204)),
    dict(id="iq_param_entries", symbol="iq.entries", doc="rename", line=40,
         regex=r"IQ_INT/FP/MEM=(\d+)/(\d+)/(\d+)", expected=(128, 40, 96)),
    dict(id="iq_area_entries", symbol="iq.entries+width", doc="area", line=113,
         regex=r"→\s*\((\d+)\+(\d+)\+(\d+)\)\s*×\s*(\d+)\s*b",
         expected=(128, 40, 96, 204)),
    dict(id="iq_area_total", symbol="iq.total_bits", doc="area", line=113,
         regex=r"=\s*([\d,]+)\s*b（现行）", expected=53856),
    dict(id="iq_area_growth", symbol="iq.count+width", doc="area", line=174,
         regex=r"128\s*→\s*(\d+)\s*项，每项\s*(\d+)\s*b", expected=(264, 204)),
    dict(id="iq_br_mask_br_id", symbol="iq.br_mask/br_id", doc="backend", line=104,
         regex=r"`br_mask`\s*/\s*`br_id`\s*\|\s*(\d+)\s*/\s*(\d+)\s*\|",
         expected=(16, 3)),
    dict(id="iq_br_id_param", symbol="params.BR_ID_W", doc="backend", line=104,
         regex=r"`BR_ID_W=(\d+)`", expected=3),
    # ---- interface.md: uop_t fields ----------------------------------------
    dict(id="uop_btype_ftq_id", symbol="uop.btype/ftq_id", doc="interface", line=131,
         regex=r"`btype\[2:0\]`\s*/\s*`ftq_id\[3:0\]`\s*\|\s*(\d+)\s*/\s*(\d+)\s*\|",
         expected=(3, 4)),
    dict(id="uop_exc_cause", symbol="uop.exc_cause", doc="interface", line=133,
         regex=r"1\s*/\s*(\d+)\s*/\s*`VA_W`", expected=5),
    dict(id="uop_br_mask", symbol="uop.br_mask", doc="interface", line=136,
         regex=r"`br_mask`\s*/\s*`br_id`\s*\|\s*(\d+)\s*/\s*`BR_ID_W`",
         expected=16),
    dict(id="uop_vec_ctl", symbol="vec_ctl_t", doc="interface", line=142,
         regex=r"`is_vec`\s*/\s*`vec_ctl`\s*\|\s*1\s*/\s*(\d+)", expected=21),
    dict(id="fetch_w_param", symbol="params.FETCH_W", doc="interface", line=55,
         regex=r"\|\s*`FETCH_W`\s*\|\s*(\d+)\s*\|", expected=64),
    # ---- rename_dispatch.md: ROB entry + 8-bank storage ---------------------
    dict(id="rob_total", symbol="rob_entry_t", doc="rename", line=152,
         regex=r"合计\s*\*\*(\d+)\s*b/项\*\*", expected=236),
    dict(id="rob_bank_width", symbol="rob_entry_t", doc="rename", line=53,
         regex=r"8×32×(\d+)\s*b", expected=236),
    dict(id="rob_storage_width", symbol="rob_entry_t", doc="rename", line=156,
         regex=r"8 bank × 32 项 × (\d+) b", expected=236),
    dict(id="rob_exc_cause", symbol="rob_entry_t.exc_cause", doc="rename", line=139,
         regex=r"`exc_cause`\s*/\s*`exc_tval`\s*\|\s*(\d+)\s*/\s*39", expected=5),
    dict(id="rob_vec_ctl", symbol="vec_ctl_t", doc="rename", line=150,
         regex=r"`vec_ctl`\s*\|\s*(\d+)\s*\|", expected=21),
    # ---- area_power.md -----------------------------------------------------
    dict(id="area_rob_bits", symbol="rob_entry_t", doc="area", line=110,
         regex=r"ROB\s*\|\s*256\s*×\s*(\d+)\s*b", expected=236),
    dict(id="area_rob_width", symbol="rob_entry_t", doc="area", line=152,
         regex=r"`rob_entry_t`\s*为\s*\*\*(\d+)\s*b\*\*", expected=236),
    dict(id="area_rob_unchanged", symbol="rob_entry_t", doc="area", line=205,
         regex=r"ROB 仍 256 × (\d+) b", expected=236),
    dict(id="area_iq_width", symbol="iq_entry", doc="area", line=154,
         regex=r"为\s*\*\*(\d+)\s*b\*\*（旧值 180 b）", expected=204),
    dict(id="prf_ports", symbol="prf.ports_read_write", doc="area", line=111,
         regex=r"（(\d+) 读/(\d+) 写口）", expected=(6, 8)),
    dict(id="prf_ports_decision", symbol="prf.ports_write_read", doc="area", line=180,
         regex=r"14（(\d+)W\+(\d+)R）", expected=(8, 6)),
]

# exc_cause_e values MUST equal architectural RISC-V mcause numbers.
MCAUSE = {
    "EXC_INST_MISALIGN": 0, "EXC_INST_ACCESS": 1, "EXC_ILLEGAL": 2,
    "EXC_BREAKPOINT": 3, "EXC_LOAD_MISALIGN": 4, "EXC_LOAD_ACCESS": 5,
    "EXC_STORE_MISALIGN": 6, "EXC_STORE_ACCESS": 7, "EXC_ECALL_U": 8,
    "EXC_ECALL_S": 9, "EXC_ECALL_M": 11, "EXC_INST_PAGE_FAULT": 12,
    "EXC_LOAD_PAGE_FAULT": 13, "EXC_STORE_PAGE_FAULT": 15, "EXC_NONE": 31,
}
LSQ_REQUIRED = ["issued", "completed", "committed", "wb_ack", "pc",
                "replay_cnt", "exc_tval", "nc", "merge_of", "fault"]


def iq_entry_width(pkg):
    """Sum of the backend.md §3.2 IQ layout (IQ-local fields + uop copies).

    IQ stores one dst_preg (not the 3-wide uop_t vector) and compresses
    replay_pri to 1 bit, so the total is not uop_t's width.
    """
    p = pkg.params
    parts = {
        "valid": 1,
        "rob_tag": pkg.field("uop_t", "rob_tag"),
        "fu": pkg.width("fu_e"),
        "iq_tag": 6,
        "src_preg": 3 * p["PREG_W"],
        "src_ready": 3,
        "src_cyc": 3 * 3,
        "dst_preg": p["PREG_W"],
        "imm": 64,
        "pc": p["VA_W"],
        "pred_lat": 4,
        "replay_pri": 1,
        "is_load": 1,
        "is_store": 1,
        "amo_op": pkg.width("amo_op_e"),
        "mem_size": pkg.width("mem_size_e"),
        "unsigned": 1,
        "br_mask": pkg.field("uop_t", "br_mask"),
        "br_id": p["BR_ID_W"],
    }
    # Fields the IQ table copies verbatim from uop_t must agree with RTL.
    copies = {"rob_tag": "rob_tag", "fu": "fu", "src_preg": "src_preg",
              "src_ready": "src_ready", "imm": "imm", "pc": "pc",
              "pred_lat": "pred_lat", "is_load": "is_load",
              "is_store": "is_store", "amo_op": "amo_op",
              "mem_size": "mem_size", "unsigned": "mem_unsigned",
              "br_mask": "br_mask", "br_id": "br_id"}
    for iq_name, uop_name in copies.items():
        w = pkg.field("uop_t", uop_name)
        if w is None:
            raise SystemExit(f"uop_t lacks IQ field {uop_name}")
        if w != parts[iq_name]:
            raise SystemExit(f"IQ field {iq_name}: table {parts[iq_name]} b "
                             f"!= uop_t.{uop_name} {w} b")
    return sum(parts.values())


def build_computed(pkg):
    out = {}
    for s in ["uop_t", "rob_entry_t", "lsq_entry_t", "fetch_pkt_t",
              "wb_pkt_t", "br_update_t", "vec_ctl_t"]:
        out[s] = pkg.struct_width(s)
    out["iq_entry"] = iq_entry_width(pkg)
    out["params.PREG_W"] = pkg.params["PREG_W"]
    out["params.ROB_W"] = pkg.params["ROB_W"]
    out["params.VA_W"] = pkg.params["VA_W"]
    out["params.BR_ID_W"] = pkg.params["BR_ID_W"]
    out["uop.br_mask"] = pkg.field("uop_t", "br_mask")
    out["uop.btype/ftq_id"] = (pkg.field("uop_t", "btype"),
                               pkg.field("uop_t", "ftq_id"))
    out["uop.exc_cause"] = pkg.field("uop_t", "exc_cause")
    out["rob_entry_t.exc_cause"] = pkg.field("rob_entry_t", "exc_cause")
    out["rob_entry_t(sum)"] = out["rob_entry_t"]
    p = pkg.params
    entries = (p["IQ_INT_ENTRIES"], p["IQ_FP_ENTRIES"], p["IQ_MEM_ENTRIES"])
    iqw = out["iq_entry"]
    out["iq.entries"] = entries
    out["iq.entries+width"] = entries + (iqw,)
    out["iq.count+width"] = (sum(entries), iqw)
    out["iq.total_bits"] = sum(entries) * iqw
    out["prf.ports_read_write"] = (p["CORE_WIDTH"], p["ISSUE_PORTS"])
    out["prf.ports_write_read"] = (p["ISSUE_PORTS"], p["CORE_WIDTH"])
    out["params.FETCH_W"] = p["FETCH_W"]
    out["iq.br_mask/br_id"] = (pkg.field("uop_t", "br_mask"),
                               pkg.field("uop_t", "br_id"))
    return out


def structural_checks(pkg, computed):
    """RTL-side checks with no doc number: field presence and enum encoding."""
    fails, rows = [], []

    def add(symbol, ok, detail=""):
        rows.append((symbol, "-", "present" if ok else "MISSING", ok, detail))
        if not ok:
            fails.append(f"{symbol}: {detail or 'missing'}")

    for f in LSQ_REQUIRED:
        add(f"lsq_entry_t.{f}", pkg.has("lsq_entry_t", f),
            f"lsq_entry_t must declare {f}")
    add("wb_pkt_t.fflags", pkg.has("wb_pkt_t", "fflags"),
        "wb_pkt_t must carry fflags side-band")
    add("fetch_pkt_t.ftq_id", pkg.has("fetch_pkt_t", "ftq_id"),
        "fetch_pkt_t must carry ftq_id")
    add("fetch_pkt_t.fault", pkg.has("fetch_pkt_t", "fault"),
        "fetch_pkt_t must carry fault")
    fw = pkg.field("fetch_pkt_t", "data")
    want_fw = pkg.params["FETCH_W"] * 8
    add("fetch_pkt_t.data", fw == want_fw,
        f"fetch_pkt_t.data {fw} b != FETCH_W*8 = {want_fw} b")

    ew, vals = pkg.enums.get("exc_cause_e", (None, {}))
    ok_w = ew == 5
    rows.append(("exc_cause_e.width", 5, ew, ok_w,
                 "" if ok_w else f"exc_cause_e width {ew} != 5"))
    if not ok_w:
        fails.append(f"exc_cause_e: width {ew} != 5")
    bad = {k: (v, MCAUSE.get(k)) for k, v in vals.items()
           if k in MCAUSE and v != MCAUSE[k]}
    missing = sorted(set(MCAUSE) - set(vals))
    ok = not bad and not missing
    if bad:
        fails.append("exc_cause_e values != architectural mcause: " +
                     ", ".join(f"{k}={v} (want {w})" for k, (v, w) in bad.items()))
    if missing:
        fails.append("exc_cause_e missing enumerators: " + ", ".join(missing))
    rows.append(("exc_cause_e.values", "mcause", f"{len(vals)} enum", ok,
                 "" if ok else "value mismatch"))

    for sym, key in [("PREG_W", "params.PREG_W"), ("ROB_W", "params.ROB_W"),
                     ("VA_W", "params.VA_W"), ("BR_ID_W", "params.BR_ID_W"),
                     ("FETCH_W", "params.FETCH_W")]:
        rows.append((sym, "-", computed[key], True, ""))
    return fails, rows


def load_docs():
    docs = {}
    for key, path in DOCS.items():
        if not path.exists():
            raise SystemExit(f"missing doc {path}")
        docs[key] = path.read_text(encoding="utf-8").splitlines()
    return docs


def locate_claim(lines, claim):
    """Content-search the whole doc; the recorded line is only a preference."""
    rx = re.compile(claim["regex"])
    matches = [(i, m) for i, text in enumerate(lines, 1)
               for m in [rx.search(text)] if m]
    if not matches:
        return None, None
    return min(matches, key=lambda im: abs(im[0] - claim["line"]))


def doc_claim_rows(docs, computed):
    fails, warns, rows = [], [], []
    for claim in CLAIMS:
        line_no, m = locate_claim(docs[claim["doc"]], claim)
        if m is None:
            fails.append(f"{claim['id']}: claim not found in "
                         f"{DOCS[claim['doc']].relative_to(ROOT)} "
                         f"(expected line {claim['line']}, regex {claim['regex']!r})")
            rows.append((claim["symbol"], claim["expected"], computed.get(claim["symbol"]),
                         False, "doc claim missing"))
            continue
        if line_no != claim["line"]:
            warns.append(f"{claim['id']}: claim moved "
                         f"{DOCS[claim['doc']].relative_to(ROOT)}:"
                         f"{claim['line']} -> :{line_no} (content matched)")
        groups = [g.replace(",", "") for g in m.groups()]
        declared = int(groups[0]) if len(groups) == 1 else tuple(
            int(g) for g in groups)
        actual = computed.get(claim["symbol"])
        ok = declared == claim["expected"] and actual == claim["expected"]
        detail = ""
        if declared != claim["expected"]:
            detail = f"doc says {declared}, expected {claim['expected']}"
        elif actual != claim["expected"]:
            detail = f"RTL computes {actual}, doc says {declared}"
        rows.append((claim["symbol"], declared, actual, ok,
                     detail or f"{DOCS[claim['doc']].name}:{line_no}"))
        if not ok:
            fails.append(f"{claim['id']}: {detail} "
                         f"({DOCS[claim['doc']].relative_to(ROOT)}:{line_no})")
    return fails, warns, rows


def run_checks(docs=None):
    # types_pkg 的 `localparam int` 也参与宽度表达式求值：uop_t 的 FP 旁带字段
    # （fp_cmp_sel/fp_int_w）用 UOP_FP_*_W 声明，窄化/加宽改一处即三处同步。
    params = parse_params(TYPES, base=parse_params(PARAMS))
    pkg = SVPkg(TYPES, params)
    computed = build_computed(pkg)
    docs = docs if docs is not None else load_docs()
    s_fails, s_rows = structural_checks(pkg, computed)
    d_fails, warns, d_rows = doc_claim_rows(docs, computed)
    rows = s_rows + d_rows
    # One line per documented symbol for the main table.
    table = []
    for sym in ["uop_t", "rob_entry_t", "lsq_entry_t", "fetch_pkt_t", "wb_pkt_t",
                "br_update_t", "vec_ctl_t", "iq_entry", "iq.entries"]:
        claims = [c["expected"] for c in CLAIMS if c["symbol"] == sym]
        declared = claims[0] if claims else "-"
        table.append((sym, declared, computed[sym],
                      "OK" if all(c == computed[sym] for c in claims) else "MISMATCH"))
    return computed, table, rows, s_fails + d_fails, warns


def self_test():
    """Inject synthetic mismatches in memory and require detection."""
    docs = load_docs()
    _, _, _, base_fails, _ = run_checks(docs)
    if base_fails:
        print(f"SELF-TEST FAIL: clean tree does not pass: {base_fails[:3]}")
        return 1
    injected = dict(docs)
    line, m = locate_claim(docs[CLAIMS[0]["doc"]], CLAIMS[0])
    if m is None:
        print("SELF-TEST FAIL: cannot locate IQ width claim to inject")
        return 1
    injected["backend"] = list(docs["backend"])
    injected["backend"][line - 1] = injected["backend"][line - 1].replace(
        "203 bit", "204 bit")
    _, _, _, fails, _ = run_checks(injected)
    if not any("iq_entry_width" in f for f in fails):
        print(f"SELF-TEST FAIL: injected 203->204 mismatch not detected: {fails}")
        return 1
    # Second injection: poison the RTL-computed number, docs untouched.
    computed = run_checks(docs)[0]
    poisoned = dict(computed)
    poisoned["rob_entry_t"] += 1
    rtl_fails, _, _ = doc_claim_rows(docs, poisoned)
    if not any("rob_" in f or "area_rob" in f for f in rtl_fails):
        print(f"SELF-TEST FAIL: poisoned RTL width not detected: {rtl_fails}")
        return 1
    # Third injection: a moved claim line must warn, never fail.
    saved_claim = CLAIMS[0]
    try:
        CLAIMS[0] = dict(saved_claim, line=saved_claim["line"] + 2)
        drift_fails, drift_warns, _ = doc_claim_rows(docs, computed)
    finally:
        CLAIMS[0] = saved_claim
    if not any("claim moved" in w for w in drift_warns) or drift_fails:
        print(f"SELF-TEST FAIL: moved claim not warning-only: "
              f"warns={drift_warns} fails={drift_fails}")
        return 1
    # Fourth injection: stale 64/32/32 IQ counts must be caught.
    iq_poison = dict(computed)
    iq_poison["iq.entries"] = (64, 32, 32)
    iq_poison["iq.entries+width"] = (64, 32, 32, 203)
    iq_fails, _, _ = doc_claim_rows(docs, iq_poison)
    if not any("iq_module_entries" in f or "iq_param_entries" in f for f in iq_fails):
        print(f"SELF-TEST FAIL: stale IQ entry counts not detected: {iq_fails}")
        return 1
    print("SELF-TEST PASS: clean tree clean; injected doc 203->204, poisoned RTL "
          "ROB width, stale IQ counts, and moved claim line (warning only) all detected")
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--self-test", action="store_true",
                    help="inject an in-memory wrong claim and assert it is flagged")
    a = ap.parse_args()
    if a.self_test:
        return self_test()

    computed, table, rows, fails, warns = run_checks()
    print(f"{'symbol':<24}{'declared':>16}{'computed':>16}  status")
    for sym, dec, comp, status in table:
        print(f"{sym:<24}{str(dec):>16}{str(comp):>16}  {status}")
    for w in warns:
        print(f"WARN {w}")
    for f in fails:
        print(f"FAIL {f}")
    print(f"claims={len(CLAIMS)} structural={len(rows) - len(CLAIMS)} "
          f"errors={len(fails)} warnings={len(warns)}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
