#!/usr/bin/env python3
"""mispred_penalty.py — 从 +qy_lat 探针日志算「每次重定向的实际拍数」逐级分解。

与 analyze.py 的分工
  analyze.py  按微基准 phase 给"某一类延迟"的中位数（load-use / L1D / L2 / 一次 redirect）。
  本脚本      面向**全部重定向事件**（CoreMark 或微基准都一样）：每个 `RD`（前端重启广播
              fe_redirect_valid）向后找同一个 pc 的 F1 / IB / DSP / ISS 事件，得到
              「重定向 → 取指 / 落 ibuf / 派发 / 发射」的逐级拍数分布，并区分源：
                - 分支误预测：`RX`（exec_redirect_valid，E1 末）在 RD 的前一拍
                - trap/fence.i：RD 前没有 RX
              「有效惩罚」= RD→目标 ISS + 1（E1 末 → RD 的那一拍），按拍数分布加权。

日志格式（verification/tb/core/openpif_core_dut_rtl.sv 的 +qy_lat）：`TAG <cyc> field=value ...`
  RX <c> pc=.. rob=..   exec_redirect_valid（E1 末重定向，早于 fe_redirect 1 拍）
  RD <c> pc=..          fe_redirect_valid（前端重启广播）
  F1 <c> pc=..           f1_valid&f1_ready
  F2 <c> pc=.. hit=.. miss=..
  IB <c> pc=.. cnt=..   ibuf 写口（pc 是组首指令）
  DSP <c> p=.. pc=.. ...  dispatch（R2 → IQ）
  ISS <c> p=.. pc=.. ...  issue grant（I1）

用法:
  python3 verification/tb/core/lat/mispred_penalty.py --log LOG --json OUT.json [--limit N]
"""
import argparse
import json
import re
from collections import Counter, defaultdict

RE_LINE = re.compile(r"^([A-Z0-9]+) (\d+)(?:\s+(.*))?$")


def parse(log_path):
    ev = defaultdict(list)
    with open(log_path, "r", errors="replace") as f:
        for line in f:
            m = RE_LINE.match(line)
            if not m:
                continue
            tag, cyc, rest = m.group(1), int(m.group(2)), m.group(3) or ""
            d = {"cyc": cyc}
            for tok in rest.split():
                if "=" in tok:
                    k, v = tok.split("=", 1)
                    try:
                        d[k] = int(v, 16)
                    except ValueError:
                        d[k] = v
            ev[tag].append(d)
    return ev


def dist(xs):
    c = Counter(xs)
    n = sum(c.values())
    return {
        "n": n,
        "mean": round(sum(k * v for k, v in c.items()) / n, 3) if n else None,
        "min": min(c) if c else None,
        "max": max(c) if c else None,
        "hist": dict(sorted(c.items())),
    }


def pct(d, q):
    """分布的分位数（按拍数加权）。"""
    tot = sum(d.values())
    if not tot:
        return None
    acc = 0
    for k in sorted(d):
        acc += d[k]
        if acc >= tot * q:
            return k
    return max(d)


def pair(events, key, cyc_key="cyc"):
    """按 pc 建索引，配合 bisect 找"重定向之后第一个同 pc 事件"。"""
    idx = defaultdict(list)
    for e in events:
        if key in e:
            idx[e[key]].append(e[cyc_key])
    for k in idx:
        idx[k].sort()
    return idx


def first_after(idx, pc, cyc):
    import bisect
    xs = idx.get(pc)
    if not xs:
        return None
    i = bisect.bisect_right(xs, cyc)
    return xs[i] if i < len(xs) else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--log", required=True)
    ap.add_argument("--json", default="")
    ap.add_argument("--label", default="")
    args = ap.parse_args()

    ev = parse(args.log)
    iss = ev["ISS"]
    dsp = ev["DSP"]
    ib = ev["IB"]
    f1 = ev["F1"]
    rd = ev["RD"]
    rx = ev["RX"]

    iss_idx = pair(iss, "pc")
    dsp_idx = pair(dsp, "pc")
    ib_idx = pair(ib, "pc")
    # F1 的 pc 是 pcgen 的**原始取指地址**（重定向拍就是重定向 pc，不组对齐）
    f1_idx = pair(f1, "pc")
    rx_cyc = sorted(e["cyc"] for e in rx)
    import bisect
    rx_set = set(rx_cyc)

    # 所有发射拍（任意 pc）：重定向后"后端重新开始干活"的第一拍
    any_iss = sorted(e["cyc"] for e in iss)
    any_dsp = sorted(e["cyc"] for e in dsp)

    # 目标组在 L1I 缺失（F2 miss=1）：重定向尾部的主要成因
    f2_miss = defaultdict(list)
    for e in ev["F2"]:
        if e.get("miss"):
            f2_miss[e.get("pc")].append(e["cyc"])
    for k in f2_miss:
        f2_miss[k].sort()

    def miss_near(pc, c, win=10):
        xs = f2_miss.get(pc)
        if not xs:
            return False
        j = bisect.bisect_left(xs, c - 1)
        return j < len(xs) and xs[j] <= c + win

    groups = {"mispred": [], "trap": []}
    layers = {"mispred": defaultdict(list), "trap": defaultdict(list)}

    for r in rd:
        c, pc = r["cyc"], r.get("pc")
        if pc is None:
            continue
        kind = "mispred" if (c - 1) in rx_set else "trap"
        i = bisect.bisect_right(any_iss, c)
        a = bisect.bisect_right(any_dsp, c)
        d = {"pc": pc, "cyc": c,
             "any_iss": (any_iss[i] - c) if i < len(any_iss) else None,
             "any_dsp": (any_dsp[a] - c) if a < len(any_dsp) else None,
             "l1i_miss": miss_near(pc, c)}
        for name, idx in (("f1", f1_idx), ("ib", ib_idx), ("dsp", dsp_idx), ("iss", iss_idx)):
            # F1 可以**在 RD 同拍**接收（pcgen 组合 mux），其余事件必在之后
            lb = 1 if name == "f1" else 0
            t = first_after(idx, pc, c - lb)
            d[name] = (t - c) if t is not None else None
        groups[kind].append(d)
        for k, v in d.items():
            if k in ("pc", "cyc") or v is None:
                continue
            layers[kind][k].append(v)

    out = {"label": args.label, "log": args.log, "records": groups,
           "counts": {"RD": len(rd), "RX": len(rx),
                      "mispred": len(groups["mispred"]), "trap": len(groups["trap"])}}
    for kind in ("mispred", "trap"):
        out[kind] = {}
        for k, xs in layers[kind].items():
            dd = Counter(xs)
            out[kind][k] = {"dist": dist(xs), "p50": pct(dd, 0.5), "p90": pct(dd, 0.9),
                            "p99": pct(dd, 0.99),
                            "share_gt": {str(t): round(
                                sum(v for kk, v in dd.items() if kk > t) / max(1, sum(dd.values())), 4)
                                for t in (0, 1, 2, 3, 5, 8, 12)}}
        # 有效惩罚（RD→目标 ISS + 1：加回 E1 末 → RD 的那一拍）
        eff = [x + 1 for x in layers[kind].get("iss", [])]
        dd = Counter(eff)
        out[kind]["penalty_cycles"] = {"dist": dist(eff), "p50": pct(dd, 0.5),
                                       "p90": pct(dd, 0.9), "p99": pct(dd, 0.99)}
        # 「重定向后第一拍就能发任何指令」= 后端真正重启的时刻
        out[kind]["frontend_refill_to_first_any_iss"] = dist(layers[kind].get("any_iss", []))
        # 目标 L1I 命中/缺失两种情形的惩罚与占比（尾部归因）
        for tag, want in (("l1i_hit_target", False), ("l1i_miss_target", True)):
            allv = [gg["iss"] + 1 for gg in groups[kind] if gg.get("iss") is not None]
            ss = [gg["iss"] + 1 for gg in groups[kind]
                  if gg.get("iss") is not None and gg.get("l1i_miss") is want]
            dd2 = Counter(ss)
            out[kind][tag] = {"n": len(ss),
                              "share": round(len(ss) / max(1, len(allv)), 4),
                              "p50": pct(dd2, 0.5), "p90": pct(dd2, 0.9),
                              "mean": round(sum(ss) / len(ss), 3) if ss else None,
                              "total": sum(ss)}

    total_lost = 0
    for kind in ("mispred", "trap"):
        eff = layers[kind].get("iss", [])
        total_lost += sum(x + 1 for x in eff)
    out["total_lost_cycles_if_sum_of_penalties"] = total_lost

    if args.json:
        with open(args.json, "w") as f:
            json.dump(out, f, indent=1, sort_keys=True)
    brief = {k: v for k, v in out.items() if k != "records"}
    print(json.dumps(brief, indent=1, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
