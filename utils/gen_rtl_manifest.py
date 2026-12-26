#!/usr/bin/env python3
"""gen_rtl_manifest.py — 从 Verilator 的 AST 导出模块/实例/端口清单。

用途
    生成 `spec/design/rtl_hierarchy.json`：模块层级（parent/child/instance）、
    每个模块的参数与端口（方向 / 位宽表达式 / 类型 / 时钟域），供集成、评审与自动化检查。
    规范出处：`spec/ip/logic_implementation_guideline.md` §9、
    `plan/ongoing/phase3_rtl_plan.md` §2.2。

后端
    优先执行 `verilator --xml-only --xml-output <file>` 并解析 XML；Verilator >= 5.0
    移除了这两个选项（改为 `--json-only`），或者 XML 结构与预期不符时，自动回退到
    `--json-only --json-only-output <ast> --json-only-meta-output <meta>` 并解析 JSON。
    两条路径产出同一 schema；实际使用哪条写在输出的 `backend` 字段里。

退出码
    0  成功（**只有 package 时也成功**：modules 为空数组）
    2  找不到 verilator / 两种 AST 后端都失败（stderr 给出 verilator 诊断摘要）
    3  文件集为空

输出路径
    显式 `--files`（探针/测试调用）默认走 `utils/wbs_log.py`，避免覆盖设计清单：
    主 session（未设 `WBS_LOG_ID`）写 `logs/manifest/latest/rtl_hierarchy.json`；
    子代理（设了 `WBS_LOG_ID`）写 `logs/manifest/<scope>/rtl_hierarchy-<id>.json`。
    默认范围 `rtl/**/*.sv` 写 `spec/design/rtl_hierarchy.json`。
    `--out` 可显式覆盖两者；`WBS_LOG_DIR` 整目录覆盖 manifest 日志目录。

schema（version 1.0）
    {schema_version, generated_at, generator, verilator, backend, files,
     top, tops, top_ambiguous, modules: [...], instances: [...], external_deps: [...]}
    每个 module：{name, orig_name, file, line, clock_domain, clock_ports,
                  parameters: [{name, kind, value, width}],
                  ports: [{name, direction, width, width_bits, type,
                           packed_range, unpacked_dims, is_clock, clock_domain}],
                  instances: [{instance, module, file, line}]}

兼容性：本仓库默认 python3 为 3.6，故不使用 PEP 585/604 注解与 capture_output。
"""

import argparse
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from wbs_log import log_file  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_GLOB = "rtl/**/*.sv"
DEFAULT_OUT = ROOT / "spec" / "design" / "rtl_hierarchy.json"
SCHEMA_VERSION = "1.0"

CLOCK_RE = re.compile(r"(^|_)(clk|clock)(_i|_o|_n)?$|_clk(_i|_o)?$")
INTERNAL_MODULE_PREFIXES = ("$", "__V")


# ---------------------------------------------------------------------------
# 文件集
# ---------------------------------------------------------------------------
def expand_files(patterns):
    """把 glob/目录/文件统一展开为去重排序的文件列表。"""
    hits_all = []
    for pat in patterns:
        p = Path(pat)
        if p.is_dir():
            hits = sorted(str(x) for x in p.rglob("*.sv"))
        elif any(ch in pat for ch in "*?["):
            hits = sorted(glob.glob(pat, recursive=True))
        else:
            hits = [pat] if p.exists() else []
        for h in hits:
            hp = Path(h)
            if hp.is_file() and hp.suffix in (".sv", ".v"):
                hits_all.append(hp.resolve())
    seen = set()
    uniq = []
    for p in hits_all:
        if p not in seen:
            seen.add(p)
            uniq.append(p)

    # 显式三段顺序：common 包 → 各 block 的 pkg/ 包 → 其余源码。
    # Verilator 按文件顺序解析，包必须先于使用者出现；不要依赖字母顺序。
    def rank(p):
        s = str(p)
        if s.endswith("_pkg.sv") or s.endswith("_pkg.svh"):
            return (0, s)
        if "/pkg/" in s:
            return (1, s)
        return (2, s)

    return sorted(uniq, key=rank)


def rel(p):
    try:
        return str(p.resolve().relative_to(ROOT))
    except ValueError:
        return str(p)


# ---------------------------------------------------------------------------
# Verilator 调用
# ---------------------------------------------------------------------------
def _run(cmd):
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       universal_newlines=True)
    return r.returncode, (r.stdout or "") + (r.stderr or "")


def verilator_version():
    try:
        _, out = _run(["verilator", "--version"])
        first = out.strip().splitlines()
        return first[0] if first else "unknown"
    except OSError:
        return "unknown"


def run_verilator(files, workdir, backend):
    """执行 verilator，返回 (backend, paths)。失败抛 RuntimeError。"""
    common = ["--language", "1800-2017", "-Wno-fatal", "-Wno-MULTITOP"]
    xml_log = ""
    if backend in ("auto", "xml"):
        xml = workdir / "ast.xml"
        cmd = (["verilator", "--xml-only", "--xml-output", str(xml)] + common
               + [str(f) for f in files])
        rc, xml_log = _run(cmd)
        if rc == 0 and xml.is_file() and xml.stat().st_size > 0:
            return "xml", {"xml": xml, "log": xml_log}
        if backend == "xml":
            raise RuntimeError("verilator --xml-only 失败:\n" + xml_log.strip()[-2000:])

    ast = workdir / "ast.tree.json"
    meta = workdir / "ast.tree.meta.json"
    cmd = (["verilator", "--json-only",
            "--json-only-output", str(ast),
            "--json-only-meta-output", str(meta)] + common
           + [str(f) for f in files])
    rc, log = _run(cmd)
    if rc != 0 or not ast.is_file():
        raise RuntimeError("两种 AST 后端都不可用。\nxml: " + xml_log.strip()[-800:]
                           + "\njson: " + log.strip()[-1600:])
    return "json", {"ast": ast, "meta": meta, "log": log}


# ---------------------------------------------------------------------------
# Verilator JSON AST 解析
# ---------------------------------------------------------------------------
def parse_const(text):
    """解析 Verilator 常量字面量（`32'sh10`、`4'd3`、`1`）。"""
    if not isinstance(text, str):
        return None
    t = text.strip().replace("_", "")
    m = re.fullmatch(r"(\d*)'([sS]?)([bBoOdDhH])([0-9a-fA-FxXzZ]+)", t)
    if m:
        base = {"b": 2, "o": 8, "d": 10, "h": 16}[m.group(3).lower()]
        try:
            return int(m.group(4), base)
        except ValueError:
            return None
    try:
        return int(t)
    except ValueError:
        return None


def range_bounds(text):
    """解析 `[3:0]` / `3:0` 形式的范围，返回 (left, right)。"""
    if not text:
        return None
    m = re.search(r"(-?\d+)\s*:\s*(-?\d+)", text)
    if not m:
        return None
    return int(m.group(1)), int(m.group(2))


def bounds_width(left, right):
    return abs(left - right) + 1


class TypeTable(object):
    """Verilator type table：addr → dtype 节点。"""

    def __init__(self, entries):
        self.by_addr = {}
        for e in entries:
            if isinstance(e, dict) and e.get("addr"):
                self.by_addr[e.get("addr")] = e

    def resolve(self, addr, depth=0):
        """返回 {width, type_name, packed_range, unpacked_dims}。"""
        empty = {"width": 1, "type_name": None, "packed_range": None, "unpacked_dims": []}
        if not addr or depth > 12:
            return empty
        t = self.by_addr.get(addr)
        if not t:
            return empty
        kind = t.get("type", "")
        name = t.get("typedefName") or t.get("name") or t.get("keyword")

        if kind == "BASICDTYPE":
            rb = range_bounds(t.get("range"))
            w = bounds_width(rb[0], rb[1]) if rb else 1
            rng = t.get("range")
            if rng and not rng.startswith("["):
                rng = "[%s]" % rng
            return {"width": w, "type_name": t.get("keyword") or name,
                    "packed_range": rng, "unpacked_dims": []}

        if kind in ("PACKARRAYDTYPE", "UNPACKARRAYDTYPE"):
            sub_addr = t.get("refDTypep") or t.get("subDTypep") or t.get("childDTypep")
            sub = self.resolve(sub_addr, depth + 1)
            dims = []
            total = 1
            for rg in t.get("rangep") or []:
                lp = rg.get("leftp") or []
                rp = rg.get("rightp") or []
                lv = parse_const(lp[0].get("name")) if lp else None
                rv = parse_const(rp[0].get("name")) if rp else None
                if lv is not None and rv is not None:
                    total *= bounds_width(lv, rv)
                    dims.append("[%d:%d]" % (lv, rv))
            if not dims:
                rb = range_bounds(t.get("declRange"))
                if rb:
                    total = bounds_width(rb[0], rb[1])
                    dims = ["[%d:%d]" % (rb[0], rb[1])]
            if kind == "PACKARRAYDTYPE":
                # 多维 packed 数组：外层 dims 与元素自身 range 依次拼接（[1:0][8:0]）。
                own = "".join(dims) or t.get("declRange") or ""
                elem = sub["packed_range"] or ""
                if own and elem and not elem.startswith("["):
                    elem = "[%s]" % elem
                return {"width": total * sub["width"],
                        "type_name": name or sub["type_name"],
                        "packed_range": (own + elem) or None,
                        "unpacked_dims": sub["unpacked_dims"]}
            return {"width": sub["width"], "type_name": name or sub["type_name"],
                    "packed_range": sub["packed_range"],
                    "unpacked_dims": dims + sub["unpacked_dims"]}

        if kind in ("STRUCTDTYPE", "UNIONDTYPE"):
            widths = []
            for mem in t.get("membersp") or []:
                widths.append(self.resolve(mem.get("dtypep") or mem.get("refDTypep"),
                                           depth + 1)["width"])
            if kind == "STRUCTDTYPE":
                w = sum(widths) if widths else 1
            else:
                w = max(widths) if widths else 1
            return {"width": w, "type_name": name, "packed_range": None, "unpacked_dims": []}

        if kind in ("REFDTYPE", "MEMBERDTYPE", "ENUMDTYPE"):
            sub = self.resolve(t.get("refDTypep") or t.get("subDTypep") or t.get("dtypep"),
                               depth + 1)
            return {"width": sub["width"], "type_name": name or sub["type_name"],
                    "packed_range": sub["packed_range"],
                    "unpacked_dims": sub["unpacked_dims"]}

        return {"width": 1, "type_name": name, "packed_range": None, "unpacked_dims": []}


def loc_file_line(loc, files, default):
    """`e,10:8,10:13` → (文件路径, 行号)。"""
    if not loc:
        return default, None
    parts = loc.split(",")
    f = files.get(parts[0], default) if parts else default
    line = None
    if len(parts) > 1:
        m = re.match(r"(\d+):", parts[1])
        if m:
            line = int(m.group(1))
    return f, line


def iter_cells(node):
    """递归收集 CELL 节点（generate/if/for 里的实例也属于本模块层级）。"""
    if isinstance(node, dict):
        if node.get("type") == "CELL":
            yield node
            return
        for v in node.values():
            for c in iter_cells(v):
                yield c
    elif isinstance(node, list):
        for v in node:
            for c in iter_cells(v):
                yield c


def parse_json_ast(ast_path, meta_path):
    with open(str(ast_path), "r", encoding="utf-8") as fh:
        ast = json.load(fh)
    meta = {}
    if meta_path.is_file():
        with open(str(meta_path), "r", encoding="utf-8") as fh:
            meta = json.load(fh)
    file_map = {}
    for k, v in (meta.get("files") or {}).items():
        if isinstance(v, dict) and v.get("filename"):
            file_map[k] = rel(Path(v["filename"]))

    types_entries = []
    for misc in ast.get("miscsp") or []:
        if isinstance(misc, dict) and misc.get("type") == "TYPETABLE":
            types_entries.extend(misc.get("typesp") or [])
    tt = TypeTable(types_entries)

    raw = []
    for m in ast.get("modulesp") or []:
        if not isinstance(m, dict) or m.get("type") != "MODULE":
            continue
        name = m.get("name")
        if not name or name.startswith(INTERNAL_MODULE_PREFIXES):
            continue
        file, line = loc_file_line(m.get("loc"), file_map, "")
        ports, params = [], []
        for node in m.get("stmtsp") or []:
            if not isinstance(node, dict) or node.get("type") != "VAR":
                continue
            dtype = tt.resolve(node.get("dtypep"))
            direction = (node.get("direction") or "NONE").lower()
            if node.get("isPrimaryIO") or direction in ("input", "output", "inout"):
                ports.append({
                    "name": node.get("name"),
                    "direction": direction,
                    "width": dtype["packed_range"] or "1",
                    "width_bits": dtype["width"],
                    "type": dtype["type_name"],
                    "packed_range": dtype["packed_range"],
                    "unpacked_dims": dtype["unpacked_dims"],
                })
            if node.get("varType") in ("GPARAM", "LPARAM") or node.get("isGParam"):
                vp = node.get("valuep") or []
                val = vp[0].get("name") if vp and isinstance(vp[0], dict) else None
                params.append({
                    "name": node.get("name"),
                    "kind": "localparam" if node.get("varType") == "LPARAM"
                            else "parameter",
                    "value": val,
                    "width": dtype["width"],
                })
        cells = []
        for node in iter_cells(m.get("stmtsp") or []):
            cfile, cline = loc_file_line(node.get("loc"), file_map, file)
            cells.append({
                "instance": node.get("name"),
                "module": node.get("modName") or node.get("name"),
                "file": cfile,
                "line": cline,
            })
        raw.append({
            "name": name,
            "orig_name": m.get("origName") or name,
            "file": file,
            "line": line,
            "ports": ports,
            "parameters": params,
            "instances": cells,
        })

    # Verilator 对每个参数组合生成 `name__P…` 特化模块：按 orig_name 归并成源码级模块，
    # 特化名与各自的参数值记在 elaborations 里（集成/评审看源码级层级）。
    phys_to_orig = {r["name"]: r["orig_name"] for r in raw}
    groups = {}
    order = []
    for r in raw:
        key = r["orig_name"]
        if key not in groups:
            groups[key] = []
            order.append(key)
        groups[key].append(r)

    modules = []
    for key in order:
        group = groups[key]
        group.sort(key=lambda r: (r["name"] != key, r["name"]))
        base = dict(group[0])
        base["name"] = key
        base["orig_name"] = key
        if len(group) > 1:
            base["elaborations"] = [
                {"name": g["name"],
                 "parameters": dict((p["name"], p["value"]) for p in g["parameters"])}
                for g in group
            ]
        for cell in base["instances"]:
            cell["module_phys"] = cell["module"]
            cell["module"] = phys_to_orig.get(cell["module"], cell["module"])
        modules.append(base)
    return {"modules": modules}


# ---------------------------------------------------------------------------
# Verilator XML AST 解析（Verilator <= 4.x；本环境不可用时自动回退 JSON）
# ---------------------------------------------------------------------------
def parse_xml_ast(xml_path, source_files):
    import xml.etree.ElementTree as ET

    tree = ET.parse(str(xml_path))
    root = tree.getroot()

    file_ids = {}
    for el in root.iter():
        if el.tag == "file" and (el.get("id") or el.get("fileindex")):
            file_ids[el.get("id") or el.get("fileindex")] = (
                el.get("path") or el.get("name") or el.get("filename") or "")

    def resolve_file(loc):
        if not loc:
            return ""
        head = loc.split(",")[0]
        return file_ids.get(head, "")

    dtype_nodes = {}
    for el in root.iter():
        if "dtype" in el.tag and el.get("id"):
            dtype_nodes[el.get("id")] = el

    def dtype_width(el):
        if el is None:
            return 1, None
        left, right = el.get("left"), el.get("right")
        if left is not None and right is not None:
            try:
                return bounds_width(int(left), int(right)), el.get("name")
            except ValueError:
                pass
        return 1, el.get("name")

    modules = []
    for mel in root.iter("module"):
        name = mel.get("name")
        if not name or name.startswith(INTERNAL_MODULE_PREFIXES):
            continue
        file = resolve_file(mel.get("loc"))
        ports, params, cells = [], [], []
        for node in list(mel):
            tag = node.tag
            if tag == "var":
                direction = (node.get("dir") or node.get("direction") or "").lower()
                dtype_id = node.get("dtype_id") or node.get("dtype")
                w, tname = dtype_width(dtype_nodes.get(dtype_id))
                if direction in ("input", "output", "inout"):
                    ports.append({
                        "name": node.get("name"),
                        "direction": direction,
                        "width": ("[%s:%s]" % (node.get("left"), node.get("right")))
                                 if node.get("left") is not None else "1",
                        "width_bits": w,
                        "type": node.get("name_type") or tname,
                        "packed_range": None,
                        "unpacked_dims": [],
                    })
                if node.get("param") in ("true", "1") or \
                        node.get("vartype") in ("GPARAM", "LPARAM"):
                    params.append({
                        "name": node.get("name"),
                        "kind": "localparam" if node.get("vartype") == "LPARAM"
                                else "parameter",
                        "value": node.get("value") or node.get("init"),
                        "width": w,
                    })
            elif tag in ("cell", "instance"):
                cells.append({
                    "instance": node.get("name"),
                    "module": (node.get("defName") or node.get("modName")
                               or node.get("refName")),
                    "file": resolve_file(node.get("loc")) or file,
                    "line": None,
                })
        modules.append({
            "name": name,
            "orig_name": mel.get("origName") or name,
            "file": file,
            "line": None,
            "ports": ports,
            "parameters": params,
            "instances": cells,
        })
    if not modules:
        raise RuntimeError("XML 中未找到 <module> 节点")
    if source_files and all(not m["ports"] for m in modules):
        raise RuntimeError("XML 解析出 0 个端口（schema 不符）")
    return {"modules": modules}


# ---------------------------------------------------------------------------
# 组装清单
# ---------------------------------------------------------------------------
def enrich(modules, top_override):
    module_names = set(m["name"] for m in modules)
    children = set(c["module"] for m in modules for c in m["instances"] if c.get("module"))
    roots = [m["name"] for m in modules if m["name"] not in children]
    roots.sort(key=lambda n: (next(m["file"] for m in modules if m["name"] == n), n))

    top = None
    ambiguous = False
    if top_override:
        top = top_override
        ambiguous = top_override not in module_names
    elif len(roots) == 1:
        top = roots[0]
    elif roots:
        top = roots[0]
        ambiguous = True

    instances = []
    for m in modules:
        # 时钟域推断：端口名匹配 clk/clock（含 `_clk` 结尾）者视为时钟；
        # 单时钟设计（interface.md §1）的其余端口统一归到第一个时钟端口名下。
        clocks = []
        for p in m["ports"]:
            if p.get("name") and CLOCK_RE.search(p["name"]):
                clocks.append(p["name"])
        domain = clocks[0] if clocks else None
        for p in m["ports"]:
            p["is_clock"] = bool(p.get("name") and CLOCK_RE.search(p["name"]))
            p["clock_domain"] = domain
        m["clock_domain"] = domain
        m["clock_ports"] = clocks
        for c in m["instances"]:
            instances.append({
                "parent": m["name"],
                "child": c.get("module"),
                "instance": c.get("instance"),
                "file": c.get("file"),
                "line": c.get("line"),
            })

    external = sorted(set(c["module"] for c in instances
                          if c.get("module") and c["module"] not in module_names))
    return {
        "top": top,
        "tops": roots,
        "top_ambiguous": ambiguous,
        "instances": instances,
        "external_deps": external,
    }


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="生成 RTL 模块/实例/端口清单（verilator AST → JSON）",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="示例：bash utils/rtl_manifest.sh --files 'verification/tb/timing/*.sv'",
    )
    ap.add_argument("--files", nargs="+", default=None,
                    help="文件/目录/glob 列表；默认 '%s'" % DEFAULT_GLOB)
    ap.add_argument("--out", default=None,
                    help="输出路径；默认 spec/design/rtl_hierarchy.json，"
                         "显式 --files 时默认 logs/manifest/{latest|<scope>}/"
                         "rtl_hierarchy[-<id>].json（见 utils/wbs_log.py）")
    ap.add_argument("--top", default=None, help="显式指定顶层模块名（多顶层设计用）")
    ap.add_argument("--backend", choices=("auto", "xml", "json"), default="auto",
                    help="AST 后端；auto = 先 XML 后 JSON（默认）")
    ap.add_argument("--quiet", action="store_true", help="只输出一行摘要")
    args = ap.parse_args(argv)

    if shutil.which("verilator") is None:
        print("rtl_manifest: verilator 不在 PATH 中", file=sys.stderr)
        return 2

    explicit_files = args.files is not None
    patterns = args.files if explicit_files else [DEFAULT_GLOB]
    files = expand_files(patterns)
    if not files:
        print("rtl_manifest: 文件集为空（patterns=%s）" % patterns, file=sys.stderr)
        return 3

    if args.out:
        out_path = Path(args.out)
    elif explicit_files:
        out_path = Path(log_file("manifest", "rtl_hierarchy", ".json"))
        if not out_path.is_absolute():          # repo-relative 默认值，按仓根解析
            out_path = ROOT / out_path
    else:
        out_path = DEFAULT_OUT
    out_path.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="rtl_manifest.") as td:
        workdir = Path(td)
        backend = None
        try:
            backend, paths = run_verilator(files, workdir, args.backend)
            if backend == "xml":
                parsed = parse_xml_ast(paths["xml"], files)
            else:
                parsed = parse_json_ast(paths["ast"], paths["meta"])
        except (RuntimeError, OSError) as exc:
            # XML 解析与预期结构不符时回退 JSON（仅 auto 模式且尚未用过 JSON）
            if backend == "xml" and args.backend == "auto":
                try:
                    backend = "json"
                    _, paths = run_verilator(files, workdir, "json")
                    parsed = parse_json_ast(paths["ast"], paths["meta"])
                except (RuntimeError, OSError) as exc2:
                    print("rtl_manifest: %s\n回退失败: %s" % (exc, exc2), file=sys.stderr)
                    return 2
            else:
                print("rtl_manifest: %s" % exc, file=sys.stderr)
                return 2

    modules = sorted(parsed["modules"], key=lambda m: (m["file"], m["name"]))
    info = enrich(modules, args.top)
    manifest = {
        "schema_version": SCHEMA_VERSION,
        "generated_at": datetime.now(timezone.utc).replace(microsecond=0).isoformat(),
        "generator": "utils/gen_rtl_manifest.py",
        "verilator": verilator_version(),
        "backend": backend,
        "files": [rel(p) for p in files],
    }
    manifest.update(info)
    manifest["modules"] = modules

    tmp = out_path.with_suffix(out_path.suffix + ".tmp")
    with open(str(tmp), "w", encoding="utf-8") as fh:
        json.dump(manifest, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
    tmp.replace(out_path)

    print("rtl_manifest: backend=%s files=%d modules=%d instances=%d top=%s "
          "external_deps=%d out=%s"
          % (backend, len(files), len(modules), len(info["instances"]),
             info["top"], len(info["external_deps"]), rel(out_path)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
