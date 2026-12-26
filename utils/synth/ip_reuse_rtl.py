#!/usr/bin/env python3
"""RTL dependency-closure and SRAM input hashing helpers for ip_reuse.py."""
import hashlib
import os
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def repo_rel(path):
    if not path:
        return None
    p = Path(path)
    if not p.is_absolute():
        return p.as_posix()
    try:
        return p.resolve().relative_to(ROOT).as_posix()
    except Exception:
        return p.as_posix()


def read_text(path):
    try:
        return Path(path).read_text(encoding="utf-8", errors="replace")
    except Exception:
        return ""


def strip_comments_strings(s):
    """Blank out //, /* */ comments and string literals (keep newlines)."""
    out = list(s)
    i, n = 0, len(s)
    while i < n:
        if s.startswith("//", i):
            j = s.find("\n", i)
            j = n if j == -1 else j
            for k in range(i, j):
                out[k] = " "
            i = j
        elif s.startswith("/*", i):
            j = s.find("*/", i + 2)
            j = n if j == -1 else j + 2
            for k in range(i, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j
        elif s[i] == '"':
            i += 1
            while i < n and s[i] != '"':
                if s[i] == "\\":
                    i += 1
                i += 1
            i += 1
        else:
            i += 1
    return "".join(out)


def index_rtl():
    global _RTL_INDEX
    if _RTL_INDEX is not None:
        return _RTL_INDEX
    rtl = ROOT / "rtl"
    files = []
    if rtl.is_dir():
        for ext in ("*.sv", "*.svh", "*.vh"):
            for p in sorted(rtl.rglob(ext)):
                rel = p.relative_to(ROOT).as_posix()
                if rel.startswith("rtl/debug/"):
                    continue
                files.append(rel)
    files = sorted(set(files))
    scans = {}
    name_map = {}
    pats = (
        r"\bmodule\s+([A-Za-z_]\w*)",
        r"\binterface\s+([A-Za-z_]\w*)",
        r"\bpackage\s+([A-Za-z_]\w*)",
    )
    for f in files:
        t = read_text(ROOT / f)
        sc = strip_comments_strings(t)
        scans[f] = sc
        for pat in pats:
            for m in re.findall(pat, sc):
                name_map.setdefault(m, set()).add(f)
    _RTL_INDEX = (files, scans, name_map)
    return _RTL_INDEX


_RTL_INDEX = None  # (files, scan_text, name_map)


def rtl_scope_files(top_src):
    """Approximate dependency closure starting from the block top source file."""
    files, scans, name_map = index_rtl()
    start = repo_rel(top_src)
    if not start:
        return []
    queue = [start]
    seen = set()
    ident_re = re.compile(r"\b[A-Za-z_]\w*\b")
    inc_re = re.compile(r'`include\s+"([^"]+)"')
    while queue:
        f = queue.pop()
        if f in seen:
            continue
        p = ROOT / f
        if not p.is_file():
            continue
        seen.add(f)
        raw = read_text(p)
        sc = scans.get(f)
        if sc is None:
            sc = strip_comments_strings(raw)
        for inc in inc_re.findall(raw):
            cand = None
            if (ROOT / inc).is_file():
                cand = inc
            elif (p.parent / inc).is_file():
                cand = (p.parent / inc).resolve().relative_to(ROOT).as_posix()
            if cand and cand not in seen:
                queue.append(cand)
        for ident in set(ident_re.findall(sc)):
            for g in name_map.get(ident, ()):
                if g not in seen:
                    queue.append(g)
    return sorted(seen)


def hash_files(paths, with_path=True):
    h = hashlib.sha256()
    for f in sorted(set(paths)):
        p = Path(f)
        if not p.is_absolute():
            p = ROOT / p
        if not p.is_file():
            continue
        if with_path:
            h.update(str(f).encode())
            h.update(b"\0")
        h.update(hashlib.sha256(p.read_bytes()).digest())
    return h.hexdigest()


def global_rtl_fp():
    files = []
    rtl = ROOT / "rtl"
    for root, _dirs, names in os.walk(rtl):
        for n in names:
            if n.endswith((".sv", ".svh", ".vh")):
                files.append(os.path.join(root, n))
    h = hashlib.sha256()
    for p in sorted(files):
        rel = os.path.relpath(os.path.abspath(p), ROOT).replace(os.sep, "/")
        h.update(rel.encode())
        h.update(b"\0")
        h.update(hashlib.sha256(open(p, "rb").read()).digest())
    return h.hexdigest()


def sram_inputs():
    paths = []
    mem = ROOT / "rtl/mem"
    if mem.is_dir():
        for p in sorted(mem.rglob("*")):
            if p.is_file():
                paths.append(p.relative_to(ROOT).as_posix())
    for f in ("utils/synth/openpif_sram_model_stub.sv", "utils/synth/gen_sram_blackbox.py"):
        if (ROOT / f).is_file():
            paths.append(f)
    bb = ROOT / "logs/synth/sram_blackbox"
    if bb.is_dir():
        for p in sorted(bb.glob("*.sv")):
            paths.append(p.relative_to(ROOT).as_posix())
    paths = sorted(set(paths))
    return hash_files(paths), len(paths)
