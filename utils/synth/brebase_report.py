#!/usr/bin/env python3
"""Turn dc_synth block run dirs into the authoritative block table.

Usage: brebase_report.py [--runs DIR ...] [--tsv PATH] [--md PATH]

For each `blk_*` dir: WNS(all), WNS(io class), WNS(reg2reg), TNS, viol, levels,
area; plus top-5 io and top-5 reg2reg paths.
Python 3.6 compatible. Columns match reports/experiment/block-rebaseline-20261208.md §4.
"""
import argparse
import glob
import os
import re
import sys

SLACK_RE = re.compile(r"slack \((?:VIOLATED|MET)(?::[^)]*)?\)\s+(-?[0-9.]+)")
ST_RE = re.compile(r"^\s*Startpoint:\s*(.+?)\s*$")
EN_RE = re.compile(r"^\s*Endpoint:\s*(.+?)\s*$")
TYPE_RE = re.compile(r"^\s*\((.*)\)\s*$")


def split_inline(name):
    """DC prints ports as 'i_f2_pc[5] (input port clocked by clk)' on one line."""
    m = re.match(r"^(.*?)\s*\(([^()]*)\)\s*$", name)
    if m:
        return m.group(1), m.group(2)
    return name, ""


def parse_paths(path):
    if not os.path.isfile(path):
        return []
    lines = open(path, errors="replace").read().splitlines()
    out, i = [], 0
    while i < len(lines):
        m = ST_RE.match(lines[i])
        if not m:
            i += 1
            continue
        rec = {"start": m.group(1), "stype": "", "end": "", "etype": "", "slack": None}
        rec["start"], rec["stype"] = split_inline(rec["start"])
        j = i + 1
        while j < len(lines):
            if ST_RE.match(lines[j]):
                break
            t = TYPE_RE.match(lines[j])
            if t and not rec["stype"]:
                rec["stype"] = t.group(1)
            me = EN_RE.match(lines[j])
            if me:
                rec["end"], rec["etype"] = split_inline(me.group(1))
                if not rec["etype"] and j + 1 < len(lines):
                    t2 = TYPE_RE.match(lines[j + 1])
                    if t2:
                        rec["etype"] = t2.group(1)
            ms = SLACK_RE.search(lines[j])
            if ms:
                rec["slack"] = float(ms.group(1))
                break
            j += 1
        if rec["slack"] is not None:
            out.append(rec)
        i = j + 1
    return out


def is_ff(t):
    return "flip-flop" in t or "latch" in t


def is_port(t):
    return "port" in t


def qor_fields(path):
    d = {"levels": None, "tns": None, "viol": None, "cp_slack": None, "cp_len": None}
    if not os.path.isfile(path):
        return d
    txt = open(path, errors="replace").read()
    groups = re.split(r"Timing Path Group\s+'", txt)[1:]
    groups = [g for g in groups if re.match(r"[^']+'", g)]

    def g(blk, pat):
        mm = re.search(pat, blk)
        return float(mm.group(1)) if mm else None

    lv, tns, viol, cps, cpl = [], [], [], [], []
    for blk in groups:
        for acc, pat in ((lv, r"Levels of Logic:\s+([0-9.]+)"),
                         (tns, r"Total Negative Slack:\s+(-?[0-9.]+)"),
                         (viol, r"No\. of Violating Paths:\s+([0-9.]+)"),
                         (cps, r"Critical Path Slack:\s+(-?[0-9.]+)"),
                         (cpl, r"Critical Path Length:\s+(-?[0-9.]+)")):
            v = g(blk, pat)
            if v is not None:
                acc.append(v)
    d["levels"] = max(lv) if lv else None
    d["tns"] = sum(tns) if tns else None
    d["viol"] = sum(viol) if viol else None
    d["cp_slack"] = min(cps) if cps else None
    d["cp_len"] = max(cpl) if cpl else None
    d["n_groups"] = len(groups)
    return d


def area_of(rep):
    for f in ("area.rpt", "qor.rpt"):
        p = os.path.join(rep, f)
        if not os.path.isfile(p):
            continue
        m = re.search(r"Total cell area:\s+([0-9.]+)", open(p, errors="replace").read())
        if m:
            return float(m.group(1))
    return None


def cells_of(rep):
    p = os.path.join(rep, "qor.rpt")
    if not os.path.isfile(p):
        return None
    m = re.search(r"Number of cells:\s+([0-9]+)", open(p, errors="replace").read())
    if m:
        return int(m.group(1))
    m = re.search(r"Leaf Cell Count:\s+([0-9]+)", open(p, errors="replace").read())
    return int(m.group(1)) if m else None


def collect(runs):
    rows = []
    for out in runs:
        for bd in sorted(glob.glob(os.path.join(out, "blk_*"))):
            rep = os.path.join(bd, "report")
            if not os.path.isfile(os.path.join(rep, "timing.rpt")):
                continue   # 未收集/失败轮（如被 LIM 打断）不留空行
            top = None
            runlog = os.path.join(bd, "run.log")
            if os.path.isfile(runlog):
                txt = open(runlog, errors="replace").read()
                m = re.search(r"PROVENANCE:.*?\btop=(\S+)", txt)
                top = m.group(1) if m else None
            paths = parse_paths(os.path.join(rep, "timing.rpt"))
            r2r = [p for p in paths if is_ff(p["stype"]) and is_ff(p["etype"])]
            io = [p for p in paths if is_port(p["stype"]) or is_port(p["etype"])]
            bnd = parse_paths(os.path.join(rep, "timing_boundary.rpt"))
            q = qor_fields(os.path.join(rep, "qor.rpt"))
            mn = lambda lst: (min(p["slack"] for p in lst) if lst else None)
            rows.append({
                "out": os.path.basename(out), "dir": os.path.basename(bd), "top": top,
                "wns_all": mn(paths), "wns_io": mn(io), "wns_r2r": mn(bnd) if bnd else mn(r2r),
                "wns_r2r_top20": mn(r2r),
                "tns": q["tns"], "viol": q["viol"], "levels": q["levels"],
                "cpl": q["cp_len"], "area": area_of(rep), "cells": cells_of(rep),
                "n_all": len(paths), "n_io": len(io), "n_r2r": len(r2r), "n_bnd": len(bnd),
                "groups": q.get("n_groups"),
                "io_paths": sorted(io, key=lambda p: p["slack"])[:5],
                "r2r_paths": sorted(r2r, key=lambda p: p["slack"])[:5],
                "bnd_paths": sorted(bnd, key=lambda p: p["slack"])[:5],
            })
    return rows


def fmt(v, nd=4, dash="—"):
    return dash if v is None else ("%.*f" % (nd, v))


COLS = ["out", "dir", "top", "wns_all", "wns_io", "wns_r2r", "wns_r2r_top20",
        "tns", "viol", "levels", "cpl", "area", "cells",
        "n_all", "n_io", "n_r2r", "n_bnd", "groups"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", nargs="+", required=True)
    ap.add_argument("--tsv")
    ap.add_argument("--md")
    a = ap.parse_args()
    rows = collect(a.runs)
    tsv = "\t".join(COLS) + "\n"
    for r in rows:
        tsv += "\t".join("" if r[c] is None else str(r[c]) for c in COLS) + "\n"
    if a.tsv:
        open(a.tsv, "w").write(tsv)
    else:
        print(tsv, end="")

    md = []
    md.append("| 块 | top | WNS all (ns) | WNS io (ns) | WNS reg2reg (ns) | TNS (ns) | viol (count) | lv (levels) | CPL (ns) | area (µm²) | cells (count) |")
    md.append("|---|---|---|---|---|---|---|---|---|---|---|")
    for r in rows:
        md.append("| %s | `%s` | %s | %s | %s | %s | %s | %s | %s | %s | %s |" % (
            r["dir"].replace("blk_", "", 1), r["top"] or "?",
            fmt(r["wns_all"]) + (" ns" if r["wns_all"] is not None else ""),
            fmt(r["wns_io"]) + (" ns" if r["wns_io"] is not None else "") if r["wns_io"] is not None
            else ("n/b (≥ %s ns)" % fmt(r["wns_all"])),
            fmt(r["wns_r2r"]) + (" ns" if r["wns_r2r"] is not None else ""),
            fmt(r["tns"], 1) + (" ns" if r["tns"] is not None else ""),
            fmt(r["viol"], 0), fmt(r["levels"], 0),
            fmt(r["cpl"], 4) + (" ns" if r["cpl"] is not None else ""),
            fmt(r["area"], 2) + (" µm²" if r["area"] is not None else ""),
            r["cells"] if r["cells"] else "—"))
    md.append("")
    for r in rows:
        md.append("### %s (%s)" % (r["dir"], r["out"]))
        for label, lst in (("io", r["io_paths"]), ("reg2reg", r["r2r_paths"])):
            for p in lst:
                md.append("- [%s] `%+.4f ns` %s → %s" % (label, p["slack"], p["start"], p["end"]))
        md.append("")
    if a.md:
        open(a.md, "w").write("\n".join(md))
    else:
        print("\n".join(md))


if __name__ == "__main__":
    main()
