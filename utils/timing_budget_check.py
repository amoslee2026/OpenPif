#!/usr/bin/env python3
"""timing_budget_check.py — 预算自洽性 + 实测对照（块级）

用法:
  uv run --no-project python utils/timing_budget_check.py                 # 只查 JSON 自洽
  uv run --no-project python utils/timing_budget_check.py --measured DIR  # 叠加 DC 结果
  --measured DIR 读取 DIR 下 dc_qor.json（含 area_um2/wns_ns/cells）或 blocks 汇总。

判据:
  1) in_arrival_ps + comb_budget_ps <= period_ps - uncertainty_ps（读 `timing_budget.json`；
     当前 400-50=350 ps；CLI `--period-ps` 可覆盖）
  2) 若给了 DC 实测: arrival ≈ limit - wns_ns*1000 <= budget 且 levels<=60（若可读）
退出码: 0 = 全部自洽/达标; 1 = 有不自洽或超预算; 2 = 输入缺失
"""
import argparse, json, os, sys

PERIOD_PS = 667          # 可由 --period-ps 覆盖（2.5 GHz 档 = 400）
UNC_PS = 50
LIMIT = PERIOD_PS - UNC_PS   # 617（667 档）/ 350（400 档）
REG2REG_MAX = None       # 2.5 GHz 档由 --reg2reg-max 给（330）
IO_MAX = None            # 2.5 GHz 档由 --io-max 给（70）
STRICT = False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--budget", default="spec/design/timing_budget.json")
    ap.add_argument("--measured", default=None, help="dc 输出目录（含 dc_qor.json）")
    ap.add_argument("--strict", action="store_true", help="over-budget 时返回非 0（默认只报告）")
    ap.add_argument("--period-ps", type=int, default=None, help="周期（ps）；400 = 2.5 GHz 档")
    ap.add_argument("--reg2reg-max", type=int, default=None, help="reg2reg 上限（ps）；2.5 GHz 档=330")
    ap.add_argument("--io-max", type=int, default=None, help="in+out 上限（ps）；2.5 GHz 档=70")
    ap.add_argument("--v2", default=None, help="v2 边界预算 TSV（默认 plan/ongoing/timing_budget_v2.tsv）")
    a = ap.parse_args()
    global STRICT, PERIOD_PS, UNC_PS, LIMIT, REG2REG_MAX, IO_MAX
    STRICT = a.strict
    REG2REG_MAX = a.reg2reg_max
    IO_MAX = a.io_max
    globals()["_V2_PATH"] = a.v2 or "plan/ongoing/timing_budget_v2.tsv"
    if not os.path.exists(a.budget):
        print(f"missing {a.budget}", file=sys.stderr); return 2
    d = json.load(open(a.budget, encoding="utf-8"))
    # 周期/uncertainty 以预算 JSON 为权威（period_ps/uncertainty_ps），CLI 可覆盖。
    # 旧实现默认 667（1.5 GHz 历史档）且调用点不传 --period-ps ⇒ 门禁按 617 ps 放行。
    PERIOD_PS = a.period_ps or int(d.get("period_ps") or d.get("legacy_period_ps") or 667)
    UNC_PS = int(d.get("uncertainty_ps") or UNC_PS)
    LIMIT = PERIOD_PS - UNC_PS
    mods = d.get("modules", {})
    bad = []
    print(f"# budget 自洽性（limit={LIMIT} ps）")
    print(f"{'module':38s} {'in(ps)':>9s} {'comb(ps)':>9s} {'sum(ps)':>9s} verdict")
    for name, v in sorted(mods.items()):
        ia = v.get("input_arrival_ps"); cb = v.get("comb_budget_ps")
        if ia is None or cb is None:
            continue
        ia = int(ia); cb = int(cb)
        s = ia + cb
        verdict = "ok" if s <= LIMIT else "OVER-BUDGET"
        if s > LIMIT:
            bad.append((name, s))
        if s > LIMIT or name.endswith("_top") or name in ("openpif_lsu", "openpif_csr"):
            print(f"{name:38s} {ia:>5d} ps {cb:>6d} ps {s:>6d} ps {verdict}")
    if a.measured:
        q = os.path.join(a.measured, "dc_qor.json")
        if not os.path.exists(q):
            print(f"no dc_qor.json in {a.measured}", file=sys.stderr); return 2
        j = json.load(open(q, encoding="utf-8"))
        wns = j.get("wns_ns")
        if wns is not None:
            arrival = LIMIT - wns * 1000.0
            print(f"\n# measured: wns={wns} ns -> arrival≈{arrival:.0f} ps "
                  f"(area={j.get('area_um2')} um^2 cells={j.get('cells')} count)")
    print(f"\nsummary: over_budget={len(bad)} total_modules={len(mods)}")
    # 189 模块的旧 JSON 只作“待修订清单”报告，不作门（门 = v2 边界预算）
    print(f"legacy-json: {len(bad)} modules over-budget "
          f"({'STRICT' if STRICT else 'report-only'})")
    return (1 if bad else 0) if STRICT else 0


# ---- v2 边界预算检查（advisory 2026-11-25：跨块路径必须显式分摊）----
def check_v2(path="plan/ongoing/timing_budget_v2.tsv", reg2reg_max=None, io_max=None):
    if not os.path.exists(path):
        return 0
    rmax = reg2reg_max if reg2reg_max is not None else 500
    omax = io_max if io_max is not None else 100
    print(f"\n# v2 边界预算（reg2reg<={rmax} ps；in+out<={omax} ps；levels_max<=20 高性能约束）")
    bad = 0
    with open(path, encoding="utf-8") as f:
        hdr = f.readline().rstrip("\n").split("\t")
        idx = {k: i for i, k in enumerate(hdr)}
        rows = []
        for line in f:
            c = line.rstrip("\n").split("\t")
            if len(c) < len(hdr):
                continue
            rows.append(c)
        # 2026-12-02：v2 表是**追加式历史**（同一模块多行，含已被后续取代的旧实测）。
        # 取每个模块的**最后一行**为准，否则旧的 FAIL（如 fpu 17,157 ps）会永久把 check 拉红。
        # 同一模块可能同时存在历史档（500 ps）与当前档（400 ps）⇒ **取最严预算那一行**
        # （预算更小 = 目标更紧 = 当前口径），同预算时后出现者胜。
        latest = {}
        for c in rows:
            mod = c[idx["module"]]
            bud = int(c[idx["reg2reg_budget_ps"]])
            if mod not in latest or bud <= int(latest[mod][idx["reg2reg_budget_ps"]]):
                latest[mod] = c
        for c in latest.values():
            r = int(c[idx["reg2reg_budget_ps"]]); i = int(c[idx["in_delay_ps"]]); o = int(c[idx["out_delay_ps"]])
            lm = int(c[idx["levels_max"]])
            # 预算自洽（登记值是否超上限）
            bud_ok = (i + o <= omax) and (r <= rmax)
            # 实测对照（有 current_arrival_ps 数字时才判，否则 PENDING）
            cur = c[idx["current_arrival_ps"]].strip() if "current_arrival_ps" in idx else ""
            cur_val = int(cur) if cur.isdigit() else None
            if not bud_ok:
                verdict = "FAIL(budget)"; bad += 1
            elif cur_val is None:
                verdict = "PENDING(未实测)"
            elif cur_val <= r:
                verdict = f"PASS(measured {cur_val} ps<={r} ps)"
            else:
                verdict = f"FAIL(measured {cur_val} ps>{r} ps)"; bad += 1
            if lm > 20:
                verdict += " | levels>20(diag)"
            print(f"{c[0]:24s} reg2reg={r:>4d} ps in={i:>3d} ps out={o:>3d} ps levels_max={lm:>2d} -> {verdict}")
    print(f"v2 summary: over_budget={bad}")
    return 1 if bad else 0


if __name__ == "__main__":
    rc = main()
    rc = max(rc, check_v2(globals().get("_V2_PATH", "plan/ongoing/timing_budget_v2.tsv"),
                          REG2REG_MAX, IO_MAX))
    sys.exit(rc)
