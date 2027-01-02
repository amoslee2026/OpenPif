#!/usr/bin/env python3
"""hier_collect.py — 汇总层次化 signoff 的三处产物，打印成 markdown 表格（可直接贴报告）

输入（默认都在本仓 logs/synth/hier/ 下，--root 可改）：
  blocks-w*/blk_*/report/{qor,area}.rpt            块级 DC 读数（compile_ultra @0.400）
  hier/top_link/report/{qor,area_hier,area}.rpt    hier 阶段 glue compile 的全核读数 + 分块面积
  sta-*/<corner>/summary.tsv                        PrimeTime 全核 STA（分组）

输出：stdout 三张表 + 一致性核对（块级 cells/area vs hier 里该块子树）。
口径：块级 WNS/TNS 来自块内单时钟（clk_i）报告；hier/PT 来自全核 SDC（clk + sys_clk 异步组）。
"""
import argparse
import glob
import os
import re
import sys

# W（功率）在 hier 报表里不取数：块为 GTECH/0 面积，功率数字没有可比口径（评审 P2-11）。


def _num(pat, text, flags=0):
    m = re.search(pat, text, flags)
    return float(m.group(1)) if m else None


def parse_qor(path):
    if not os.path.exists(path):
        return {}
    t = open(path, encoding="utf-8", errors="replace").read()
    d = {}
    # 顶层（第一个 Timing Path Group 之前没有 group 名，DC 对单时钟设计直接给 'clk'）
    grp = re.search(r"Timing Path Group '([^']+)'", t)
    d["group"] = grp.group(1) if grp else "-"
    d["levels"] = _num(r"Levels of Logic:\s+([\d.]+)", t)
    d["slack"] = _num(r"Critical Path Slack:\s+(-?[\d.]+)", t)
    d["tns"] = _num(r"Total Negative Slack:\s+(-?[\d.]+)", t)
    d["nvp"] = _num(r"No\. of Violating Paths:\s+([\d.]+)", t)
    d["leaf"] = _num(r"Leaf Cell Count:\s+([\d.]+)", t)
    d["seq"] = _num(r"Sequential Cell Count:\s+([\d.]+)", t)
    d["area"] = _num(r"Cell Area:\s+([\d.]+)", t)
    return d


def parse_area(path):
    if not os.path.exists(path):
        return {}
    t = open(path, encoding="utf-8", errors="replace").read()
    return {
        "comb": _num(r"Combinational area:\s+([\d.]+)", t),
        "noncomb": _num(r"Noncombinational area:\s+([\d.]+)", t),
        "total": _num(r"Total cell area:\s+([\d.]+)", t),
    }


def parse_area_hier(path):
    """report_area -hierarchy 表格行（VERIFIED 格式，V-2023.12）：

    <hier_cell>  <absolute_total>  <pct>  <combi>  <noncombi>  <blackboxes>  <design>

    例：u_l2   8231.9676   99.4   2513.9873   1898.4010   0.0000   openpif_l2_1_1_4_0_0
    """
    rows = []
    if not os.path.exists(path):
        return rows
    pat = re.compile(r"^(\S+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+(\S+)\s*$")
    for line in open(path, encoding="utf-8", errors="replace"):
        m = pat.match(line.rstrip("\n"))
        if not m:
            continue
        if m.group(1) in ("Hierarchical", "Total"):
            continue
        rows.append({
            "inst": m.group(1), "design": m.group(7),
            "abs": float(m.group(2)), "pct": float(m.group(3)),
            "combi": float(m.group(4)), "noncombi": float(m.group(5)),
            "bb": float(m.group(6)),
        })
    return rows


def fmt(v, nd=3, dash="-"):
    if v is None:
        return dash
    if isinstance(v, float):
        return f"{v:.{nd}f}"
    return str(v)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default="logs/synth/hier")
    ap.add_argument("--corner", default="tt")
    args = ap.parse_args()
    R = args.root

    # ---- 块级 ---------------------------------------------------------------
    blk = {}
    qs = sorted(glob.glob(os.path.join(R, "blocks-w*", "blk_*", "report", "qor.rpt")))
    qs += sorted(glob.glob(os.path.join(R, "blk_*", "report", "qor.rpt")))
    for q in qs:
        wd = os.path.basename(os.path.dirname(os.path.dirname(q)))
        # top 名以 netlist/<top>.ddc 为准（wd 名是 blk_<dir>_<short>，不能可靠反推）
        found = glob.glob(os.path.join(os.path.dirname(q), "..", "netlist", "*.ddc"))
        top = os.path.basename(found[0])[:-4] if found else ("openpif_" + wd.split("_", 2)[-1])
        d = parse_qor(q)
        d.update(parse_area(os.path.join(os.path.dirname(q), "area.rpt")))
        blk[top] = d

    print("### 块级 DC（compile_ultra @0.400 ns，I/O 0.10 ns，SVT+LVT+ULVT）\n")
    print("| top | cells | area µm² | WNS ns | TNS ns | viol | levels |")
    print("| --- | --- | --- | --- | --- | --- | --- |")
    tot_c = tot_a = 0.0
    for top in sorted(blk):
        d = blk[top]
        c = d.get("leaf")
        a = d.get("total") or d.get("area")
        if c:
            tot_c += c
        if a:
            tot_a += a
        print(f"| {top} | {fmt(c,0)} | {fmt(a,1)} | {fmt(d.get('slack'),4)} | "
              f"{fmt(d.get('tns'),4)} | {fmt(d.get('nvp'),0)} | {fmt(d.get('levels'),0)} |")
    print(f"| **合计** | **{fmt(tot_c,0)}** | **{fmt(tot_a,1)}** | | | | |\n")

    # ---- hier 全核 ----------------------------------------------------------
    q = os.path.join(R, "glue", "top_link", "report", "qor.rpt")
    d = parse_qor(q)
    a = parse_area(os.path.join(R, "glue", "top_link", "report", "area.rpt"))
    print("### glue 阶段（DC，只编顶层 glue；块为 GTECH ⇒ 面积/时序只代表 glue）\n")
    print("| 指标 | 值 |")
    print("| --- | --- |")
    print(f"| leaf cells | {fmt(d.get('leaf'),0)} |")
    print(f"| sequential cells | {fmt(d.get('seq'),0)} |")
    print(f"| cell area µm² | {fmt(a.get('total') or d.get('area'),1)} |")
    print(f"| WNS ns | {fmt(d.get('slack'),4)} |")
    print(f"| TNS ns | {fmt(d.get('tns'),4)} |")
    print(f"| violating paths | {fmt(d.get('nvp'),0)} |")
    print(f"| levels | {fmt(d.get('levels'),0)} |\n")

    # ---- hier 分块面积 vs 块级 cells（一致性核对）---------------------------
    rows = parse_area_hier(os.path.join(R, "glue", "top_link", "report", "area_hier.rpt"))
    if rows:
        print("### glue 阶段层次面积（report_area -hierarchy；块显示 0 属正常）\n")
        print("| hierarchical cell | design | 绝对面积 µm² | 占比 % |")
        print("| --- | --- | --- | --- |")
        for r in rows:
            print(f"| {r['inst']} | {r['design']} | {fmt(r['abs'],1)} | {fmt(r['pct'],1)} |")
        print()

    # ---- PT qor（PT 的 report_qor 存在：按时钟/路径组给 Levels/Slack/TNS/NVP）---
    for q in sorted(glob.glob(os.path.join(R, "sta-*", args.corner, "qor.rpt")))[-1:]:
        print(f"### PrimeTime 路径组（{args.corner}，qor.rpt）\n")
        print("| path group | check | levels | crit length ns | slack ns | TNS ns | viol |")
        print("| --- | --- | --- | --- | --- | --- | --- |")
        cur = chk = None
        lv = cl = sl = tns = nvp = None
        def flush():
            if cur:
                print(f"| {cur} | {chk} | {fmt(lv,0)} | {fmt(cl,4)} | {fmt(sl,4)} | {fmt(tns,4)} | {fmt(nvp,0)} |")
        for line in open(q, encoding="utf-8", errors="replace"):
            m = re.match(r"\s*Timing Path Group '([^']+)' \((.*)\)\s*$", line)
            if m:
                flush()
                cur, chk = m.group(1), m.group(2)
                lv = cl = sl = tns = nvp = None
                continue
            if cur is None:
                continue
            lv  = _num(r"Levels of Logic:\s+([\d.]+)", line) or lv
            cl  = _num(r"Critical Path Length:\s+(-?[\d.]+)", line) or cl
            sl  = _num(r"Critical Path Slack:\s+(-?[\d.]+)", line) or sl
            tns = _num(r"Total Negative Slack:\s+(-?[\d.]+)", line) or tns
            nvp = _num(r"No\. of Violating Paths:\s+([\d.]+)", line) or nvp
        flush()
        print()

    # ---- PT ----------------------------------------------------------------
    for s in sorted(glob.glob(os.path.join(R, "sta-*", args.corner, "summary.tsv")))[-1:]:
        print(f"### PrimeTime 全核 STA（{args.corner}）— {s}\n")
        print("| group | WNS ns | TNS ns | viol endpoints | worst levels |")
        print("| --- | --- | --- | --- | --- |")
        for line in open(s, encoding="utf-8"):
            line = line.rstrip("\n")
            if not line or line.startswith("group"):
                continue
            f = line.split("\t")
            if len(f) >= 5:
                print("| " + " | ".join(f[:5]) + " |")
        print()
    return 0


if __name__ == "__main__":
    sys.exit(main())
