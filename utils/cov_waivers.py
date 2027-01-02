#!/usr/bin/env python3
# cov_waivers.py — 覆盖率豁免（waiver）核算：把"结构性不可达/仅仿真/参数关闭"的位置
# 从分母与分子里同时剔除，给出豁免前后的两套百分比。
#
# 口径（与 spec 的 line/branch/fsm 一致，URG 的百分比反推总数）：
#   total_t  = uncovered_t / (1 - pct_t/100)      # 由 URG 报告反推可覆盖总数
#   hit_t    = |waivers ∩ uncovered|              # 豁免且当前确实未覆盖
#   adj_pct_t = 1 - (uncovered_t - hit_t) / (total_t - hit_t)
# 只在统计意义上"把已知不可达从分母拿掉"；waiver 命中数为 0 的条目会被报成 stale
# （说明它已被覆盖或行号漂移），便于台账滚动维护。
#
# 用法:
#   python3 utils/cov_waivers.py --report logs/coverage/latest --waivers verification/coverage_waivers.tsv
#        [--out logs/coverage/latest/waiver_report.json] [--quiet]
# waiver 文件：TSV，表头 `file line type class reason evidence`。
# 退出码: 0 = 核算完成（不论 adj 值）；2 = 输入缺失；3 = waiver 文件格式错误。
import argparse
import json
import sys
from pathlib import Path

TYPES = ("line", "branch", "fsm", "cond", "toggle")


def load_uncovered(path):
    """-> {type: [rows]}（保留行数：FSM 同一行的多条转移各算一行，与 URG 口径一致）"""
    rows = {}
    if not Path(path).is_file():
        return rows
    for ln in Path(path).read_text(errors="replace").splitlines()[1:]:
        f = ln.split("\t")
        if len(f) >= 3:
            rows.setdefault(f[2], []).append((f[0], f[1]))
    return rows


def load_waivers(path):
    rows, bad = [], []
    for i, ln in enumerate(Path(path).read_text(errors="replace").splitlines(), 1):
        if not ln.strip() or ln.lstrip().startswith("#"):
            continue
        f = ln.split("\t")
        if i == 1 and f[0].strip() == "file":
            continue
        if len(f) < 3:
            bad.append((i, ln))
            continue
        rows.append({"file": f[0].strip(), "line": f[1].strip(), "type": f[2].strip(),
                     "class": (f[3].strip() if len(f) > 3 else ""),
                     "reason": (f[4].strip() if len(f) > 4 else ""),
                     "evidence": (f[5].strip() if len(f) > 5 else ""), "ln": i})
    return rows, bad


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--report", required=True)
    ap.add_argument("--waivers", required=True)
    ap.add_argument("--out", default=None)
    ap.add_argument("--quiet", action="store_true")
    a = ap.parse_args()

    rep = Path(a.report)
    sj = rep / "summary.json"
    if not sj.is_file():
        print(f"[waivers] 缺 {sj}", file=sys.stderr)
        return 2
    summary = json.loads(sj.read_text(errors="replace"))
    cov = summary.get("coverage_pct") or {}
    unc_pos = load_uncovered(rep / "uncovered.tsv")
    w, bad = load_waivers(a.waivers)
    if bad:
        print(f"[waivers] 格式错误 {len(bad)} 行（前 3: {bad[:3]}）", file=sys.stderr)
        return 3

    waived = {}
    for r in w:
        waived.setdefault(r["type"], set()).add((r["file"], r["line"]))

    res = {"before": {}, "after": {}, "waiver": {}, "stale": []}
    for t in TYPES:
        rows_t = unc_pos.get(t, [])
        unc = len(rows_t)
        pct = cov.get(t)
        wset = waived.get(t, set())
        hit = sum(1 for f, l in rows_t if (f, l) in wset)
        seen = {(f, l) for f, l in rows_t}
        stale = sorted(wset - seen)
        res["before"][t] = pct
        res["waiver"][t] = {"entries": len(wset), "hit": hit, "uncovered": unc}
        if pct in (None, 0) or unc == 0:
            res["after"][t] = pct
            continue
        total = unc / (1 - float(pct) / 100.0)
        adj = 1 - (unc - hit) / (total - hit) if total - hit > 0 else pct
        res["after"][t] = round(adj * 100, 2)
        res["waiver"][t]["total_est"] = round(total, 1)
        if stale:
            res["stale"] += [{"type": t, "file": f, "line": l} for f, l in stale]

    res["waivers_file"] = str(a.waivers)
    res["entries_total"] = len(w)
    res["hit_total"] = sum(v["hit"] for v in res["waiver"].values())
    res["stale_total"] = len(res["stale"])

    out = Path(a.out) if a.out else (rep / "waiver_report.json")
    out.write_text(json.dumps(res, ensure_ascii=False, indent=2) + "\n")

    if not a.quiet:
        b, af = res["before"], res["after"]
        print(f"[waivers] entries={res['entries_total']} hit={res['hit_total']} "
              f"stale={res['stale_total']} -> {out}")
        for t in ("line", "branch", "fsm"):
            print(f"[waivers]   {t:6s} {b.get(t)}% -> {af.get(t)}% "
                  f"(waived {res['waiver'][t]['hit']}/{res['waiver'][t]['uncovered']} uncovered)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
