#!/usr/bin/env python3
"""conddir_probe.py — 分析 [condprobe] 原始行，判定 cond_dir 误预测的根因类型。

输入：`logs/perf/rtl/latest/conddrop.raw`（tb_openpif_core.sv 的 [condprobe] 输出）
  每行一个 unique E1 条件分支实例：
    cycle pc pred act prov alt pctr actr pu t0 foldall off mvalid cold

输出：
  --json PATH   汇总 JSON（默认与 raw 同目录 conddrop.json）
  --md          markdown 表（贴报告用）

判定口径（全部由**预测时**快照离线重建，零 RTL 改动）：
  decider    = prov==0 ? "T0" : (pu==0 && pctr in {3,4} && t0>=2 ? "T0W" : "T<prov>")
               T0W = tage.sv 的"弱 provider 单向回落 T0"
  T0-only    = t0>=2（无历史 2 位基表的对照）
  fold cell  = (pc, fold_t)；同一 cell 下实际方向既有 taken 又有 not-taken ⇒
               该历史长度下"信息不足"（理想表也不能判）
  own history= 该 pc 前 N 次实际方向（8 深）；周期/粘滞可判 ⇒ "模式存在"
"""
import argparse
import json
import os
import sys
from collections import defaultdict, deque

T0_ROWS = 0


def tage_dir(prov, pctr, pu, t0):
    """tage.sv o_f3_dir 的精确重建（含 T0W 弱项单向回落）。"""
    if prov == 0 or (pu == 0 and pctr in (3, 4) and t0 >= 2):
        return t0 >= 2
    return pctr >= 4


def decider(prov, pctr, pu, t0):
    if prov == 0:
        return "T0"
    if pu == 0 and pctr in (3, 4) and t0 >= 2:
        return "T0W"
    return f"T{prov}"


def tage_taken(ctr):
    return ctr >= 4


def t0_taken(ctr):
    return ctr >= 2


def ctr_band(ctr):
    if ctr <= 1:
        return "strong_nt"
    if ctr == 2:
        return "mid_nt"
    if ctr == 3:
        return "weak_nt"
    if ctr == 4:
        return "weak_t"
    if ctr == 5:
        return "mid_t"
    return "strong_t"


def own_pred(hist, act):
    """只用该 pc 的更早实际方向预测当前方向。

    类别（-ok = 该规则本次判对，-viol = 规则成立但本次违背）：
      period1..4 : 历史在回看窗口内按 p 周期重复（1 = 粘滞）
      none       : 回看窗口内找不到 <=4 的周期
    """
    n = len(hist)
    if n == 0:
        return "cold"
    for p in range(1, min(4, n) + 1):
        ok = True
        checked = 0
        k = 1
        while k + p <= n and checked < 4:
            if hist[-k] != hist[-k - p]:
                ok = False
                break
            k += 1
            checked += 1
        if ok and checked >= 1:
            return f"period{p}_ok" if hist[-p] == act else f"period{p}_viol"
    return "none"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("raw", nargs="?", default="logs/perf/rtl/latest/conddrop.raw")
    ap.add_argument("--json", default="")
    ap.add_argument("--md", action="store_true")
    ap.add_argument("--base-conddir", type=int, default=77341,
                    help="归因页基线 cond_dir（口径对账）")
    a = ap.parse_args()

    if not os.path.exists(a.raw):
        print(f"raw not found: {a.raw}", file=sys.stderr)
        return 2

    rows = []
    with open(a.raw) as f:
        for ln in f:
            p = ln.split()
            if len(p) != 14:
                continue
            rows.append(tuple(int(x) for x in p))
    n = len(rows)
    if n == 0:
        print("no rows", file=sys.stderr)
        return 2
    rows.sort(key=lambda r: r[0])  # 按 cycle（tie 时保持原序）

    # ---------------- 逐实例派生 ----------------
    # 索引: 0 cyc 1 pc 2 pred 3 act 4 prov 5 alt 6 pctr 7 actr 8 pu 9 t0
    #       10 foldall 11 off 12 mvalid 13 hot
    NT = 4
    dec_cnt = defaultdict(int)
    dec_bad = defaultdict(int)
    n_bad = 0
    n_mvalid = 0
    by_band = defaultdict(lambda: [0, 0])           # (decider, pctr band) -> [n, bad]
    t0_only_err = 0
    nofallback_err = 0                               # 去掉 T0W 回落
    alt_override_err = 0                             # 弱 provider + 强 alt 反对 → 取 alt
    alt_override_n = 0
    t0_right_bad = 0
    t0_right_bad_tagged = 0
    alt_right_bad = 0
    alt_right_weak_bad = 0
    dec_all = defaultdict(int)
    run_cnt = defaultdict(int)
    run_bad = defaultdict(int)
    run_bad_dec = defaultdict(int)
    pc_bad = defaultdict(int)
    t0right_dec = defaultdict(int)
    tdir_cf = {"pred_ne_tage": 0, "err_tage_right_pred_wrong": 0,
               "err_tage_wrong_pred_wrong": 0, "ok_tage_wrong_pred_right": 0,
               "err_tage_right_pred_wrong_spurious_taken": 0,
               "err_tage_right_pred_wrong_missed_taken": 0,
               "all_spurious_taken": 0, "all_missed_taken": 0,
               "tage_wrong_spurious_taken": 0, "tage_wrong_missed_taken": 0}
    blk_cf = {}
    for k in ("single", "multi"):
        blk_cf[k] = {"inst": 0, "pred_ne_tage": 0, "err_pred_wrong": 0,
                     "err_tage_right": 0, "err_tage_right_spurious": 0,
                     "err_tage_right_missed": 0}
    t0_cf_all = defaultdict(int)   # 用 T0 判时，该 decider 人群的总错误
    prov_all = defaultdict(int)
    prov_bad = defaultdict(int)
    alt_hit_bad = defaultdict(int)
    pure_pc_bad = 0
    pure_pc_bad_shared = 0
    pure_pc_bad_by_dec = defaultdict(int)
    shared_blk_bad = 0
    tag_prov_cnt = defaultdict(int)
    bad_first_seen = 0                               # cell 首次出现即错（冷分配）
    fold_cells = [defaultdict(lambda: [0, 0]) for _ in range(NT)]  # (pc,fold)->[t,nt]
    hist = defaultdict(lambda: deque(maxlen=8))
    own_bad = defaultdict(int)
    own_all = defaultdict(int)
    own_bad_band = defaultdict(int)                  # (decider, own class)
    seq_prev = defaultdict(int)                      # pc -> 出现次数

    # 第一遍：fold cell 统计 + 全样本 own-history 分类
    own_class_all = [None] * n
    run_cls_all = [None] * n
    pc_all = defaultdict(int)
    pc_longhit = defaultdict(int)
    pc_dirs = defaultdict(set)
    blk_pcs = defaultdict(set)
    for i, r in enumerate(rows):
        cyc, pc, pred, act, prov, alt, pctr, actr, pu, t0, fo, off, mv, hot = r
        h = hist[pc]
        cls = own_pred(h, act)
        own_class_all[i] = cls
        # run-length 分类（"循环退出" vs "噪声"）
        runlen = 0
        if len(h):
            runlen = 1
            j = len(h) - 1
            while j - 1 >= 0 and h[j - 1] == h[j]:
                runlen += 1
                j -= 1
        if len(h) == 0:
            run_cls_all[i] = "cold"
        elif act != h[-1]:
            run_cls_all[i] = "runbreak>=4" if runlen >= 4 else "runbreak<4"
        else:
            run_cls_all[i] = "same_as_last"
        pc_all[pc] += 1
        pc_dirs[pc].add(act)
        blk_pcs[pc >> 4].add(pc)
        if mv and prov >= 2:
            pc_longhit[pc] += 1
        own_all[cls] += 1
        if pred != act:
            own_bad[cls] += 1
        h.append(act)
        for t in range(NT):
            f = (fo >> (10 * t)) & 0x3FF
            cell = fold_cells[t][(pc, f)]
            cell[0 if act else 1] += 1
        if mv:
            n_mvalid += 1

    # 第二遍：误预测归因
    n_dirbad = 0
    for i, r in enumerate(rows):
        cyc, pc, pred, act, prov, alt, pctr, actr, pu, t0, fo, off, mv, hot = r
        if pred == act:
            continue
        n_dirbad += 1
        d = decider(prov, pctr, pu, t0) if mv else "NOMETA"
        dec_cnt[d] += 1
        dec_bad[d] += 1
        prov_bad[prov] += 1
        alt_hit_bad[alt] += 1
        pc_bad[pc] += 1
        pure = (len(pc_dirs[pc]) == 1)
        shared = len(blk_pcs[pc >> 4]) > 1
        if pure:
            pure_pc_bad += 1
            pure_pc_bad_by_dec[d] += 1
            if shared:
                pure_pc_bad_shared += 1
        if shared:
            shared_blk_bad += 1
        run_bad[run_cls_all[i]] += 1
        run_bad_dec[(d, run_cls_all[i])] += 1
        band = ctr_band(pctr) if d not in ("T0", "T0W") else f"t0:{t0}"
        by_band[(d, band)][0] += 1
        by_band[(d, band)][1] += 1
        # 反事实
        if d != "T0W":
            pred_nf = t0_taken(t0) if prov == 0 else tage_taken(pctr)
            if pred_nf != bool(act):
                nofallback_err += 1
        # alt 接管反事实（标准 TAGE 的"provider 弱、alt 强且反对"）
        if prov != 0 and pctr in (3, 4) and alt != 0 and abs(actr - 4) >= 2:
            alt_override_n += 1
            if tage_taken(actr) != bool(act):
                alt_override_err += 1
        # alt 本来就是对的方向 ⇒ 选择器/竞争问题
        if prov != 0 and alt != 0 and tage_taken(actr) == bool(act):
            alt_right_bad += 1
            if pctr in (3, 4):
                alt_right_weak_bad += 1
        if t0_taken(t0) == bool(act):
            t0_right_bad += 1
            if d not in ("T0", "T0W"):
                t0_right_bad_tagged += 1
            t0right_dec[d] += 1
        # fold cell 纯度（用决定方向的那张表）
        if d == "NOMETA":
            continue
        t_used = 0 if d in ("T0", "T0W") else int(d[1:]) - 1
        f = (fo >> (10 * t_used)) & 0x3FF
        cell = fold_cells[t_used][(pc, f)]
        if cell[0] + cell[1] <= 1:
            bad_first_seen += 1
        own_bad_band[(d, own_class_all[i])] += 1

    # ---- 同键 oracle：用"决定方向那张表"的键 (pc, fold) 的多数票作预测 ----
    #   in-sample 多数票 = 任何只依赖该键的预测器的**误差下界**。
    #   实际误差远高于 oracle ⇒ 键有信息但训练/选择没取到（表/竞争故障）；
    #   实际误差≈oracle ⇒ 该历史长度下信息不足。
    oracle = defaultdict(lambda: [0, 0])   # decider -> [n, oracle_err_x2]
    for i, r in enumerate(rows):
        cyc, pc, pred, act, prov, alt, pctr, actr, pu, t0, fo, off, mv, hot = r
        if not mv:
            continue
        d = decider(prov, pctr, pu, t0)
        if d in ("T0",):
            key = (0, pc >> 4)
        elif d == "T0W":
            key = (0, pc >> 4)
        else:
            t_used = int(d[1:]) - 1
            key = (t_used + 1, pc, (fo >> (10 * t_used)) & 0x3FF)
        # 独立统计（T0/T0W 用 16 B 块键）
        oc = oracle.setdefault((d, key), [0, 0])
        oc[0 if act else 1] += 1
    # 第二遍汇总
    oracle_err = defaultdict(lambda: [0, 0])
    for i, r in enumerate(rows):
        cyc, pc, pred, act, prov, alt, pctr, actr, pu, t0, fo, off, mv, hot = r
        if not mv:
            continue
        d = decider(prov, pctr, pu, t0)
        if d == "T0" or d == "T0W":
            key = (0, pc >> 4)
        else:
            t_used = int(d[1:]) - 1
            key = (t_used + 1, pc, (fo >> (10 * t_used)) & 0x3FF)
        oc = oracle[(d, key)]
        maj = 1 if oc[0] > oc[1] else 0
        av = 1 if act else 0
        oracle_err[d][0] += 1
        if maj != av:
            oracle_err[d][1] += 1

    # ---- 投递层可修量子集：TAGE 说 taken、pred=NT、实际 taken ----
    pred_any = defaultdict(bool)
    pred_hist = defaultdict(lambda: deque(maxlen=8))
    mt = {"n": 0, "pc_ever_taken": 0, "pc_taken_in_last8": 0}
    for r in rows:
        cyc, pc, pred, act, prov, alt, pctr, actr, pu, t0, fo, off, mv, hot = r
        if not mv:
            continue
        td = tage_dir(prov, pctr, pu, t0)
        if td and not pred and act:
            mt["n"] += 1
            if pred_any[pc]:
                mt["pc_ever_taken"] += 1
            if any(x == 1 for x in pred_hist[pc]):
                mt["pc_taken_in_last8"] += 1
        if pred:
            pred_any[pc] = True
        pred_hist[pc].append(pred)

    # 全样本 T0-only / nofallback 误差
    t0_only_err = sum(1 for r in rows if (t0_taken(r[9]) != bool(r[3])))
    nofallback_err_all = 0
    for r in rows:
        cyc, pc, pred, act, prov, alt, pctr, actr, pu, t0, fo, off, mv, hot = r
        if not mv:
            continue
        pred_nf = t0_taken(t0) if prov == 0 else tage_taken(pctr)
        if pred_nf != bool(act):
            nofallback_err_all += 1

    for r in rows:
        mv, prov, pctr, pu, t0 = r[12], r[4], r[6], r[8], r[9]
        bk = "multi" if len(blk_pcs[r[1] >> 4]) > 1 else "single"
        blk_cf[bk]["inst"] += 1
        prov_all[prov] += 1
        if mv:
            td = tage_dir(prov, pctr, pu, t0)
            if bool(r[2]) != bool(r[3]):
                blk_cf[bk]["err_pred_wrong"] += 1
                if td == bool(r[3]):
                    blk_cf[bk]["err_tage_right"] += 1
                    if r[2] == 1:
                        blk_cf[bk]["err_tage_right_spurious"] += 1
                    else:
                        blk_cf[bk]["err_tage_right_missed"] += 1
            if td != bool(r[2]):
                blk_cf[bk]["pred_ne_tage"] += 1
                tdir_cf["pred_ne_tage"] += 1
                if td == bool(r[3]):
                    tdir_cf["err_tage_right_pred_wrong"] += 1
                    if r[2] == 1:
                        tdir_cf["err_tage_right_pred_wrong_spurious_taken"] += 1
                    else:
                        tdir_cf["err_tage_right_pred_wrong_missed_taken"] += 1
                else:
                    tdir_cf["ok_tage_wrong_pred_right"] += 1
            elif td != bool(r[3]):
                tdir_cf["err_tage_wrong_pred_wrong"] += 1
                if r[2] == 1:
                    tdir_cf["tage_wrong_spurious_taken"] += 1
                else:
                    tdir_cf["tage_wrong_missed_taken"] += 1
            if bool(r[2]) != bool(r[3]):
                if r[2] == 1:
                    tdir_cf["all_spurious_taken"] += 1
                else:
                    tdir_cf["all_missed_taken"] += 1
        if mv:
            dk = decider(prov, pctr, pu, t0)
            if t0_taken(t0) != bool(r[3]):
                t0_cf_all[dk] += 1
        if not mv:
            dec_all["NOMETA"] += 1
            continue
        dec_all[decider(prov, pctr, pu, t0)] += 1
    for i in range(n):
        run_cnt[run_cls_all[i]] += 1

    # fold cell 纯度统计（全表）
    purity = []
    for t in range(NT):
        tot = len(fold_cells[t])
        pure = sum(1 for v in fold_cells[t].values() if v[0] == 0 or v[1] == 0)
        mixed = tot - pure
        multi = sum(1 for v in fold_cells[t].values() if v[0] + v[1] >= 2)
        purity.append({"table": f"T{t+1}", "cells": tot, "mixed": mixed,
                       "pure": pure, "multi_visit_cells": multi,
                       "mixed_frac_permille": (mixed * 1000 // tot) if tot else 0})

    # 决定表 vs 更短表：误预测时短表键是否更纯
    shorter_pure_bad = 0
    longer_mixed_bad = 0
    for r in rows:
        cyc, pc, pred, act, prov, alt, pctr, actr, pu, t0, fo, off, mv, hot = r
        if pred == act or not mv:
            continue
        d = decider(prov, pctr, pu, t0)
        if d in ("T0", "T0W"):
            continue
        t_used = int(d[1:]) - 1
        f = (fo >> (10 * t_used)) & 0x3FF
        c = fold_cells[t_used][(pc, f)]
        if c[0] and c[1]:
            longer_mixed_bad += 1
        # 任一更短表（T1..t_used）纯？
        for t2 in range(t_used):
            f2 = (fo >> (10 * t2)) & 0x3FF
            c2 = fold_cells[t2][(pc, f2)]
            if c2[0] + c2[1] >= 2 and (c2[0] == 0 or c2[1] == 0):
                shorter_pure_bad += 1
                break

    out = {
        "raw": a.raw,
        "instances": n,
        "dir_mispredict": n_dirbad,
        "dir_rate_permille": n_dirbad * 1000 // n,
        "baseline_conddir": a.base_conddir,
        "baseline_match": abs(n_dirbad - a.base_conddir) <= 2,
        "meta_valid": n_mvalid,
        "decider_instances": dict(dec_cnt),
        "decider_mispredict": dict(dec_bad),
        "pctr_band": {f"{k[0]}/{k[1]}": v for k, v in sorted(by_band.items())},
        "counterfactual": {
            "t0_only_errors": t0_only_err,
            "t0_only_permille": t0_only_err * 1000 // n,
            "tage_no_t0w_fallback_errors": nofallback_err_all,
            "tage_no_t0w_permille": nofallback_err_all * 1000 // n,
            "actual_errors": n_dirbad,
            "alt_override_instances_bad": alt_override_n,
            "alt_override_errors": alt_override_err,
            "t0_correct_but_overridden": t0_right_bad,
            "t0_correct_but_overridden_tagged": t0_right_bad_tagged,
            "alt_would_have_been_right": alt_right_bad,
            "alt_would_have_been_right_prov_weak": alt_right_weak_bad,
        },
        "fold_cell_purity": purity,
        "mis_bad_on_first_visit_cell": bad_first_seen,
        "mis_bad_decider_cell_mixed": longer_mixed_bad,
        "mis_bad_shorter_table_pure": shorter_pure_bad,
        "own_history_all": dict(own_all),
        "own_history_mispredict": dict(own_bad),
        "own_history_bad_by_decider": {f"{k[0]}/{k[1]}": v for k, v in
                                        sorted(own_bad_band.items())},
        "decider_all_instances": dict(dec_all),
        "t0_counterfactual_on_decider_population": dict(t0_cf_all),
        "tage_vs_final_pred": tdir_cf,
        "delivery_fixable_proxy": mt,
        "same_key_oracle": {k: {"inst": v[0], "err": v[1],
                                "permille": v[1] * 1000 // max(1, v[0])}
                            for k, v in oracle_err.items()},
        "block_multi_cf": blk_cf,
        "provider_hit": {
            f"prov{p}": {"inst": prov_all[p], "bad": prov_bad.get(p, 0),
                         "permille": prov_bad.get(p, 0) * 1000 // max(1, prov_all[p])}
            for p in sorted(prov_all)},
        "alt_hit_bad": dict(alt_hit_bad),
        "alias": {
            "blocks": len(blk_pcs),
            "multi_cond_pc_16b_blocks": sum(1 for v in blk_pcs.values() if len(v) > 1),
            "bad_on_pure_pc": pure_pc_bad,
            "bad_on_pure_pc_shared_block": pure_pc_bad_shared,
            "bad_on_shared_block": shared_blk_bad,
            "bad_on_pure_pc_by_decider": dict(pure_pc_bad_by_dec),
        },
        "run_class_all": dict(run_cnt),
        "run_class_bad": dict(run_bad),
        "run_class_bad_by_decider": {f"{k[0]}/{k[1]}": v for k, v in
                                      sorted(run_bad_dec.items())},
        "t0_right_bad_by_decider": dict(t0right_dec),
        "top_pc_bad": sorted(pc_bad.items(), key=lambda kv: -kv[1])[:20],
        "t1_provider_error_pc_longhit": {
            hex(pc): {"all": pc_all[pc], "longhit": pc_longhit[pc], "bad": b}
            for pc, b in sorted(pc_bad.items(), key=lambda kv: -kv[1])[:20]},
    }
    jp = a.json or os.path.join(os.path.dirname(a.raw), "conddrop.json")
    with open(jp, "w") as f:
        json.dump(out, f, indent=2, ensure_ascii=False)

    if a.md:
        print(f"rows={n} dir_bad={n_dirbad} ({n_dirbad*1000//n}‰) meta_valid={n_mvalid}")
        print("\n| decider | instances(bad) | bad/inst ‰ |")
        print("|---|---|---|")
        for k in sorted(dec_cnt, key=lambda x: (-dec_cnt[x])):
            print(f"| {k} | {dec_cnt[k]} | {dec_bad.get(k,0)*1000//max(1,dec_cnt[k])} |")
        print("\n| decider/ctr | bad |")
        print("|---|---|")
        for k, v in sorted(by_band.items()):
            print(f"| {k[0]}/{k[1]} | {v[1]} |")
        print("\n| counterfactual | errors | ‰ |")
        print("|---|---|---|")
        cf = out["counterfactual"]
        print(f"| 实测 TAGE | {n_dirbad} | {n_dirbad*1000//n} |")
        print(f"| T0-only | {cf['t0_only_errors']} | {cf['t0_only_permille']} |")
        print(f"| TAGE 去掉 T0W | {cf['tage_no_t0w_fallback_errors']} | {cf['tage_no_t0w_permille']} |")
        print(f"| T0 对但被长表覆盖 | {cf['t0_correct_but_overridden_tagged']} | - |")
        print(f"| alt 本来对（竞争/选择器） | {cf['alt_would_have_been_right']} | - |")
        print(f"| alt 本来对且 provider 弱 | {cf['alt_would_have_been_right_prov_weak']} | - |")
        print("\n| table | cells | mixed | mixed‰ |")
        print("|---|---|---|---|")
        for p in purity:
            print(f"| {p['table']} | {p['cells']} | {p['mixed']} | {p['mixed_frac_permille']} |")
        print("\n| own-history class | all | bad | 说明 |")
        print("|---|---|---|---|")
        for k in sorted(own_all):
            print(f"| {k} | {own_all[k]} | {own_bad.get(k,0)} | |")
        print("\n| decider | instances | bad | ‰ |")
        print("|---|---|---|---|")
        for k in sorted(dec_all, key=lambda x: -dec_all[x]):
            print(f"| {k} | {dec_all[k]} | {dec_bad.get(k, 0)} | "
                  f"{dec_bad.get(k,0)*1000//max(1,dec_all[k])} |")
        print("\n| run class | all | bad | bad‰ |")
        print("|---|---|---|---|")
        for k in sorted(run_cnt, key=lambda x: -run_cnt[x]):
            print(f"| {k} | {run_cnt[k]} | {run_bad.get(k,0)} | "
                  f"{run_bad.get(k,0)*1000//max(1,run_cnt[k])} |")
        print("\n| run class × decider (bad) | n |")
        print("|---|---|")
        for k, v in sorted(run_bad_dec.items(), key=lambda kv: -kv[1]):
            print(f"| {k[0]} / {k[1]} | {v} |")
        print("\n| T0-right-but-overridden by decider | n |")
        print("|---|---|")
        for k, v in sorted(t0right_dec.items(), key=lambda kv: -kv[1]):
            print(f"| {k} | {v} |")
        print(f"\nalias: blocks={len(blk_pcs)} "
              f"multi_pc={sum(1 for v in blk_pcs.values() if len(v) > 1)} "
              f"bad_on_pure_pc={pure_pc_bad} (shared_blk={pure_pc_bad_shared}) "
              f"bad_on_shared_blk={shared_blk_bad}")
        print("\n| decider population | inst | actual bad | if-all-T0 bad | delta |")
        print("|---|---|---|---|---|")
        for k in sorted(dec_all, key=lambda x: -dec_all[x]):
            if k == "NOMETA":
                continue
            print(f"| {k} | {dec_all[k]} | {dec_bad.get(k,0)} | {t0_cf_all.get(k,0)} | "
                  f"{dec_bad.get(k,0)-t0_cf_all.get(k,0):+d} |")
        print("\n| prov (longest hit) | inst | bad | ‰ |")
        print("|---|---|---|---|")
        for p in sorted(prov_all):
            print(f"| {p} | {prov_all[p]} | {prov_bad.get(p,0)} | "
                  f"{prov_bad.get(p,0)*1000//max(1,prov_all[p])} |")
        print("\n| top PC | bad | all inst | long-hit inst |")
        print("|---|---|---|---|")
        for pc, b in sorted(pc_bad.items(), key=lambda kv: -kv[1])[:15]:
            print(f"| 0x{pc:x} | {b} | {pc_all[pc]} | {pc_longhit[pc]} |")
        print(f"\nfp/first-visit cell bad={bad_first_seen}  decider-cell mixed bad={longer_mixed_bad}"
              f"  shorter-table-pure bad={shorter_pure_bad}")
    print(f"json -> {jp}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
