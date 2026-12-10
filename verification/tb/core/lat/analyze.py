#!/usr/bin/env python3
"""analyze.py — 从 +qy_lat 探针日志算流水延迟（verification/tb/core/lat/mb_latency.S 微基准）

用法（在仓库根）:
  python3 verification/tb/core/lat/analyze.py --log logs/rtl_core/latency_run1/qy_lat.log \
      --elf /tmp/mb_latency.elf --result logs/rtl_core/latency_run1/latency.json

口径（与 models/model_v2/cmd/pipe/latencyrefs.go 的 unit 对齐）:
  load_use      load 发射拍 → 依赖它的消费者发射拍（issue-to-issue cycles）
  l1i_hit       F1 请求接收拍 → F2 该组 tag+data 命中拍（cycles，事件差）
  l1d_hit       L1D 请求接收（A）拍 → ld_rsp 命中（C）拍（cycles，事件差）
  l2_latency    L1D/L1I 的 RD_FILL 被 L2 接收拍 → L2 响应拍（cycles，事件差）
  redirect_refill  分支误预测重定向拍 → 之后第一次 issue grant 拍（cycles，事件差）
另外给出各阶段"含首拍"的拍数（cycles+1）与完整链路参考值，避免口径混淆。
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
from collections import Counter, defaultdict

CY_HEAD = re.compile(r"^([A-Z0-9]+) (\d+)(?: (.*))?$")


def kv(rest):
    out = {}
    for tok in (rest or "").split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            try:
                out[k] = int(v, 0)
            except ValueError:
                try:
                    out[k] = int(v, 16)   # %016x 带前导 0，int(v,0) 会拒
                except ValueError:
                    out[k] = v
    return out


def parse_log(path):
    ev = defaultdict(list)
    with open(path, "r", errors="replace") as f:
        for line in f:
            m = CY_HEAD.match(line.rstrip("\n"))
            if not m:
                continue
            tag, cyc, rest = m.group(1), int(m.group(2)), m.group(3)
            d = kv(rest)
            d["cyc"] = cyc
            ev[tag].append(d)
    for tag in ev:
        ev[tag].sort(key=lambda e: e["cyc"])
    return ev


def nmap(elf):
    """符号表 → {name: addr}；优先用 RISC-V 工具链 nm。"""
    cands = []
    tc = os.environ.get("QY_TOOLCHAIN")
    if tc:
        cands.append(os.path.join(tc, "bin", "riscv64-unknown-elf-nm"))
    cands += ["riscv64-unknown-elf-nm", "riscv64-linux-gnu-nm", "nm"]
    for nm in cands:
        exe = shutil.which(nm) if not os.path.sep in nm else (nm if os.path.exists(nm) else None)
        if not exe:
            continue
        try:
            out = subprocess.check_output([exe, "-n", elf], universal_newlines=True)
        except Exception:
            continue
        syms = {}
        for line in out.splitlines():
            p = line.split()
            if len(p) == 3:
                try:
                    syms[p[2]] = int(p[0], 16)
                except ValueError:
                    pass
        if syms:
            return syms
    raise SystemExit("analyze: no usable nm for %s" % elf)


def med(xs):
    s = sorted(xs)
    n = len(s)
    if n == 0:
        return None
    if n % 2:
        return s[n // 2]
    return (s[n // 2 - 1] + s[n // 2]) // 2


def dist(xs):
    c = Counter(xs)
    return {str(k): v for k, v in sorted(c.items())}


def stat(xs, unit, method, min_n=8, **extra):
    xs = [x for x in xs if x is not None and x >= 0]
    if len(xs) < min_n:
        return {"value": None, "unit": unit, "method": method, "samples": len(xs),
                "missing": "only %d samples (need >= %d)" % (len(xs), min_n), **extra}
    return {"value": med(xs), "unit": unit, "method": method, "samples": len(xs),
            "min": min(xs), "max": max(xs), "mode": Counter(xs).most_common(1)[0][0],
            "distribution": dist(xs), **extra}


def in_range(pc, lo, hi):
    return lo <= pc < hi


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--log", required=True)
    ap.add_argument("--elf", required=True)
    ap.add_argument("--result", default="")
    ap.add_argument("--min-samples", type=int, default=8)
    args = ap.parse_args()

    sym = nmap(args.elf)
    need = ["_start", "phase_chain_end", "phase_indep_end", "mul_loop", "mul_phase_end",
            "hot_loop", "cont_l1d", "reload_A0", "phase_l1d_end", "br_loop", "finish",
            "taken_stub"]
    miss_sym = [n for n in need if n not in sym]
    if miss_sym:
        raise SystemExit("analyze: missing symbols: %s" % ",".join(miss_sym))
    S = sym
    chain = (S["_start"], S["phase_chain_end"])
    indep = (S["phase_chain_end"], S["phase_indep_end"])
    hot = (S["hot_loop"], S["cont_l1d"])
    l1d_phase = (S["cont_l1d"], S["phase_l1d_end"])
    br = (S["br_loop"], S["finish"])

    ev = parse_log(args.log)
    iss = ev["ISS"]
    dsp = ev["DSP"]
    miss = []

    # ---------------- load-use（issue → consumer issue） ----------------
    chain_iss = [e for e in iss if in_range(e["pc"], *chain)]
    by_cyc = defaultdict(list)
    for e in iss:
        by_cyc[e["cyc"]].append(e)
    lu = []
    ld_to_ld = []
    prev_ld = None
    for i, e in enumerate(chain_iss):
        if not e["ld"]:
            continue
        if prev_ld is not None:
            ld_to_ld.append(e["cyc"] - prev_ld["cyc"])
        prev_ld = e
        dst = e["dst"]
        if dst == 0:
            continue
        # 微基准里消费者恒为紧随其后的 add（pc+4）；用 src_preg 交叉确认
        found = None
        for f in iss:
            if f["cyc"] <= e["cyc"]:
                continue
            if f["cyc"] - e["cyc"] > 40:
                break
            if dst in (f["s0"], f["s1"], f["s2"]):
                found = f
                break
        if found is None:
            continue
        if found["pc"] != e["pc"] + 4:
            continue
        lu.append(found["cyc"] - e["cyc"])

    items = {}
    items["load_use"] = stat(lu, "issue-to-issue cycles",
                             "RTL probe: phase_chain 'ld t0,0(a0); add a0,t0,zero' "
                             "dependent chain; cycles from load grant to the grant of the "
                             "instruction whose src_preg matches the load dst (PC adjacency "
                             "checked); event-cycle delta", args.min_samples)
    items["load_use"]["load_to_next_load"] = stat(
        ld_to_ld, "issue-to-issue cycles",
        "same chain: consecutive dependent load grants (includes addi issue slot)",
        args.min_samples)

    # ---------------- 独立 load 吞吐 ----------------
    ind_iss = [e for e in iss if in_range(e["pc"], *indep) and e["ld"]]
    ind_delta = [ind_iss[i + 1]["cyc"] - ind_iss[i]["cyc"] for i in range(len(ind_iss) - 1)]
    per_cyc = Counter(e["cyc"] for e in ind_iss)
    items["back_to_back_loads"] = stat(
        ind_delta, "issue-to-issue cycles",
        "RTL probe: phase_indep 8 independent hot loads unrolled; consecutive load grant "
        "distance", args.min_samples,
        loads_per_cycle=dict(sorted(Counter(per_cyc.values()).items())))

    # ---------------- ALU / MUL 依赖链（附带证据，非票面 1..5）----------------
    def chain_delta(lo, hi, want_fu):
        xs = [e for e in iss if in_range(e["pc"], lo, hi) and e["fu"] == want_fu]
        out = []
        for a, b in zip(xs, xs[1:]):
            if b["pc"] == a["pc"] + 4 and b["cyc"] >= a["cyc"]:
                out.append(b["cyc"] - a["cyc"])
        return out

    items["alu_latency"] = stat(
        chain_delta(*hot, 0), "issue-to-issue cycles",
        "RTL probe: hot_loop 160x dependent 'addi t0,t0,1'; consecutive ALU grants "
        "(pc adjacency checked)", args.min_samples)
    items["mul_latency"] = stat(
        chain_delta(S["mul_loop"], S["mul_phase_end"], 2), "issue-to-issue cycles",
        "RTL probe: mul_loop 16x8 dependent 'mul t0,t0,t1'; consecutive MUL grants "
        "(pc adjacency checked)", args.min_samples)

    # ---------------- L1D hit（A→C）+ issue→M1 data ----------------
    lq = ev["LQ"]
    lr = ev["LR"]
    l1d_hit = []
    for lane in (0, 1):
        qs = [e for e in lq if e["l"] == lane]
        rs = [e for e in lr if e["l"] == lane]
        # 同 lane 的 A 级请求与 C 级响应严格同序：第 k 个请求 ↔ 第 k 个响应
        for q, r in zip(qs, rs):
            if r["hit"] and (in_range(q["pc"], *indep) or in_range(q["pc"], *chain)):
                l1d_hit.append(r["cyc"] - q["cyc"])
    items["l1d_hit"] = stat(
        l1d_hit, "cycles",
        "RTL probe: L1D ld_req accept (A stage) -> ld_rsp_valid&hit (C stage), per lane, "
        "hot line loads in phase_indep/phase_chain; event-cycle delta (3 pipeline stages "
        "= delta+1)", args.min_samples)

    # issue -> LSU M1 data（同一 pc+rob_tag）
    iss_index = {(e["pc"], e["rob"]): e["cyc"] for e in iss if e["ld"]}
    lw = []
    for e in ev["LW"]:
        c0 = iss_index.get((e["pc"], e["tag"]))
        if c0 is not None and in_range(e["pc"], *indep):
            lw.append(e["cyc"] - c0)
    items["load_issue_to_data"] = stat(
        lw, "cycles",
        "RTL probe: load grant -> LSU M1 writeback (m1_vld&m1_wb) matched by (pc,rob_tag), "
        "phase_indep hot loads", args.min_samples)

    # ---- load→use 分解（issue → L1D request → M1 data → consumer issue）----
    lq_req = []
    for e in iss:
        if not e["ld"] or not in_range(e["pc"], *chain):
            continue
        cand = [q for q in lq if q["pc"] == e["pc"] and 0 <= q["cyc"] - e["cyc"] <= 20]
        if cand:
            lq_req.append(cand[0]["cyc"] - e["cyc"])
    items["load_issue_to_l1d_req"] = stat(
        lq_req, "cycles",
        "RTL probe: load grant -> L1D ld_req accept (A stage), matched by PC, dependency-"
        "chain loads only (no port-conflict replay)", args.min_samples)
    lw_by_key = {(e["pc"], e["tag"]): e["cyc"] for e in ev["LW"]}
    d2c = []
    for e in chain_iss:
        if not e["ld"]:
            continue
        lwc = lw_by_key.get((e["pc"], e["rob"]))
        if lwc is None:
            continue
        cons = [f for f in iss if f["pc"] == e["pc"] + 4 and f["cyc"] > lwc]
        if cons:
            d2c.append(cons[0]["cyc"] - lwc)
    items["load_data_to_consumer_issue"] = stat(
        d2c, "cycles",
        "RTL probe: LSU M1 data valid -> dependent add grant; difference between load_use "
        "and load_issue_to_data minus the load's own tail", args.min_samples)

    # ---- 唤醒广播口径（issue_wb_valid = wb_arb 的 PRF 写使能）-------------
    # LSU M1 完成项先进 core_top A3b 的 8 深 FIFO（单 w5 int 写口），头项每拍出队
    # 后才进 wb_arb/唤醒总线，因此 WB 广播相对 M1 data 有 0..N 拍 FIFO 延迟。
    wb_by_preg = defaultdict(list)
    for b in ev["WB"]:
        wb_by_preg[b["preg"]].append(b["cyc"])
    i2w, w2c = [], []
    for e in chain_iss:
        if not e["ld"] or e["dst"] == 0:
            continue
        cand = [c for c in wb_by_preg.get(e["dst"], []) if 0 <= c - e["cyc"] <= 20]
        if not cand:
            continue
        wc = cand[0]
        i2w.append(wc - e["cyc"])
        cons = [f for f in iss if f["pc"] == e["pc"] + 4 and f["cyc"] > wc]
        if cons:
            w2c.append(cons[0]["cyc"] - wc)
    items["load_issue_to_wakeup"] = stat(
        i2w, "cycles",
        "RTL probe: load grant -> issue_wb_valid broadcast of the load's dst_preg "
        "(PRF write-enable + wakeup), dependency chain", args.min_samples)
    items["wakeup_to_consumer_issue"] = stat(
        w2c, "cycles",
        "RTL probe: wakeup broadcast cycle -> dependent add grant cycle; this is the "
        "wakeup->I1 tail the spec's distance table assumes to be 0", args.min_samples)

    # ---------------- L1I hit（F1→F2 hit）----------------
    f1 = [e for e in ev["F1"] if in_range(e["pc"], *hot)]
    f2 = ev["F2"]
    # 同一组可连续多拍有效；按 pc 变化切组，取该组首个 hit 拍
    groups = []
    cur = None
    for e in f2:
        if cur is None or e["pc"] != cur["pc"]:
            cur = {"pc": e["pc"], "cyc": e["cyc"], "hit_cyc": None, "miss": 0}
            groups.append(cur)
        if e["hit"] and cur["hit_cyc"] is None:
            cur["hit_cyc"] = e["cyc"]
        cur["miss"] |= e["miss"]
    hot_f1 = [e for e in f1]
    # 顺序配对：按 pc 向前匹配（容忍组后半/被丢弃的 F2 条目造成的位置偏差）
    f1_all = [e for e in ev["F1"]]
    pairs = []
    gi = 0
    for q in f1_all:
        while gi < len(groups) and (groups[gi]["cyc"] < q["cyc"] or groups[gi]["pc"] != q["pc"]):
            gi += 1
        if gi < len(groups):
            pairs.append((q, groups[gi]))
            gi += 1
    l1i_hit = [g["hit_cyc"] - q["cyc"] for q, g in pairs
               if g["hit_cyc"] is not None and not g["miss"]
               and in_range(q["pc"], *hot) and g["pc"] == q["pc"]]
    items["l1i_hit"] = stat(
        l1i_hit, "cycles",
        "RTL probe: fetch F1 request accepted (f1_valid&f1_ready) -> F2 tag+data hit "
        "(f2_hit) of the same fetch group, hot_loop groups; event-cycle delta "
        "(request cycle included = delta+1)", args.min_samples)

    ib_by_pc = defaultdict(list)
    for b in ev["IB"]:
        ib_by_pc[b["pc"]].append(b["cyc"])
    l1i_deliver = []
    for q in f1_all:
        if not in_range(q["pc"], *hot):
            continue
        for c in ib_by_pc.get(q["pc"], []):
            if 0 <= c - q["cyc"] <= 20:
                l1i_deliver.append(c - q["cyc"])
                break
    items["l1i_request_to_ibuf"] = stat(
        l1i_deliver, "cycles",
        "RTL probe: F1 request accepted -> ibuf write bundle for the same group (F4 "
        "delivery, backpressure included), hot_loop", args.min_samples)

    # ---------------- L2 refill（L1D miss / L2 hit）----------------
    dq, dr = ev["DQ"], ev["DR"]
    a_line = S.get("buf_a", 0x80010000) & ~0x3F
    rl_syms = sorted([(v, k) for k, v in S.items() if k.startswith("reload_A")])
    l2 = {"rounds": []}
    rsp_lat, fill_lat, req_lat, total_lat = [], [], [], []
    for _, name in rl_syms:
        rls = [e for e in lq if e["pc"] == S[name]]
        if not rls:
            continue
        q = rls[0]
        dqs = [e for e in dq if e["cyc"] >= q["cyc"]
               and (e["addr"] & ~0x3F) == a_line and e["cyc"] - q["cyc"] < 400]
        if not dqs:
            l2["rounds"].append({name: "no L2 RD_FILL request (L1D hit? A not evicted)"})
            continue
        d0 = dqs[0]
        drs = [e for e in dr if e["cyc"] >= d0["cyc"] and e["id"] == d0["id"]]
        lfs = [e for e in ev["LF"] if e["cyc"] >= d0["cyc"]]
        r = {"lq_to_l2_req": d0["cyc"] - q["cyc"]}
        req_lat.append(r["lq_to_l2_req"])
        if drs:
            r["l2_req_to_rsp"] = drs[0]["cyc"] - d0["cyc"]
            rsp_lat.append(r["l2_req_to_rsp"])
        if lfs:
            r["l2_req_to_fill_done"] = lfs[0]["cyc"] - d0["cyc"]
            r["lq_to_fill_done"] = lfs[0]["cyc"] - q["cyc"]
            fill_lat.append(r["l2_req_to_fill_done"])
            total_lat.append(r["lq_to_fill_done"])
        l2["rounds"].append({name: r})
    l2["l1d_miss_lq_to_l2_req"] = req_lat
    l2["l2_req_to_rsp"] = rsp_lat
    l2["l2_req_to_l1d_fill_done"] = fill_lat
    l2["l1d_lq_to_fill_done"] = total_lat
    # L1I 冷 miss（首次取 hot_loop）：L1I 请求 → L2 请求 → 响应 → 阵列填充。
    # 这一笔在 L2 也是 miss（走 DRAM），只作为"L1I 侧链路"参考，不当作 L2 hit 值。
    l1iq = ev["L1IQ"]
    hot_line = S["hot_loop"] & ~0x3F
    ihits = [e for e in l1iq if (e["pa"] & ~0x3F) == hot_line]
    if ihits:
        first = ihits[0]
        iqs = [e for e in ev["IQ"] if e["cyc"] >= first["cyc"]
               and (e["addr"] & ~0x3F) == hot_line]
        if iqs:
            i0 = iqs[0]
            irs = [e for e in ev["IR"] if e["cyc"] >= i0["cyc"] and e["id"] == i0["id"]]
            ifs = [e for e in ev["IF"] if e["cyc"] >= i0["cyc"]
                   and (e["pa"] & ~0x3F) == hot_line]
            l2["l1i_cold_fetch_req_to_l2_req"] = i0["cyc"] - first["cyc"]
            if irs:
                l2["l1i_cold_l2_req_to_rsp"] = irs[0]["cyc"] - i0["cyc"]
            if ifs:
                l2["l1i_cold_l2_req_to_fill"] = ifs[0]["cyc"] - i0["cyc"]
    items["l2_refill"] = stat(
        rsp_lat, "cycles",
        "RTL probe: L2 port request accept (l2_l1d_req_valid&ready, RD_FILL) -> "
        "l2_l1d_rsp_valid, for reload_A0/1/2: 8 fresh lines per round fill all 8 ways "
        "of A's L1D set (index PA[12:6], 8 KiB stride), A stays in L2 (1 MiB)",
        min_n=1)
    items["l2_refill"]["l1d_path"] = l2
    items["l2_refill"]["l1d_miss_lq_to_l2_req"] = stat(
        req_lat, "cycles", "L1D miss LQ accept -> L2 RD_FILL request accept", min_n=1)
    items["l2_refill"]["l2_req_to_l1d_fill_done"] = stat(
        fill_lat, "cycles", "L2 RD_FILL request accept -> L1D fill_done (array written)",
        min_n=1)
    items["l2_refill"]["l1d_lq_to_fill_done"] = stat(
        total_lat, "cycles", "L1D miss LQ accept -> L1D fill_done (full L1D refill path)",
        min_n=1)
    items["l2_refill"]["l1i_path_note"] = ("l1i_* are the first (cold) hot_loop fetch: "
        "L2 miss too, so they are NOT the L2-hit refill value")
    items["l2_refill"]["l1i_cold_path"] = {k: v for k, v in l2.items() if k.startswith("l1i_")}

    # ---------------- redirect → target I1 ----------------
    # 主口径按 spec §7：E1 末重定向（exec_redirect_valid = RX）→ 目标指令进 I1。
    # “进 I1”在本探针里取“目标 pc 的 issue grant”拍（I1 = 从 IQ 选择），
    # 并用 rob_tag 年龄过滤掉同 pc 的旧/错误路径项（只认比分支 tag 年轻的项）。
    # 次口径：fe_redirect_valid（RD，前端重启广播，比 RX 晚 1 拍）→ 同一目标。
    rd = ev["RD"]
    rx = ev["RX"]
    br_iss = [e for e in iss if in_range(e["pc"], *br)]
    br_dsp = [e for e in dsp if in_range(e["pc"], *br)]
    t_lo = br_iss[0]["cyc"] if br_iss else None
    t_hi = (br_iss[-1]["cyc"] + 200) if br_iss else None

    def younger(tag, base):
        d = (tag - base) & 0xFF
        return d != 0 and d < 128

    def run_redirects(events, label):
        any_g, tgt_g, tgt_d = [], [], []
        for r in events:
            B = r.get("rob", 0)
            gs = [e for e in iss if e["cyc"] > r["cyc"]]
            if gs:
                any_g.append(gs[0]["cyc"] - r["cyc"])
            tg = [e for e in iss if e["cyc"] > r["cyc"] and e["pc"] == r["pc"]
                  and (label != "RX" or younger(e["rob"], B))
                  and e["cyc"] - r["cyc"] <= 500]
            if tg:
                tgt_g.append(tg[0]["cyc"] - r["cyc"])
            td = [e for e in dsp if e["cyc"] > r["cyc"] and e["pc"] == r["pc"]
                  and (label != "RX" or younger(e["rob"], B))
                  and e["cyc"] - r["cyc"] <= 500]
            if td:
                tgt_d.append(td[0]["cyc"] - r["cyc"])
        return any_g, tgt_g, tgt_d

    sel_rx = [e for e in rx if t_lo is not None and t_lo - 200 <= e["cyc"] <= t_hi]
    sel_rd = [e for e in rd if t_lo is not None and t_lo - 200 <= e["cyc"] <= t_hi]
    rx_any, rx_g, rx_d = run_redirects(sel_rx, "RX")
    _, rd_g, rd_d = run_redirects(sel_rd, "RD")

    items["redirect_refill"] = stat(
        rx_g, "cycles",
        "RTL probe: E1-end branch-mispredict redirect (exec_redirect_valid) -> first "
        "issue grant (I1) of the redirect target pc, matched by pc AND rob_tag younger "
        "than the redirected branch (fresh-path only). LFSR far-branch phase.",
        args.min_samples, redirects=len(sel_rx))
    items["redirect_first_grant_any"] = stat(
        rx_any, "cycles",
        "same E1-end redirects -> first subsequent issue grant of any lane (older, "
        "surviving instructions included)", args.min_samples)
    items["redirect_to_target_dispatch"] = stat(
        rx_d, "cycles",
        "same E1-end redirects -> first dispatch (R2 into IQ) of the fresh target pc",
        args.min_samples)
    items["redirect_frontend_to_target_grant"] = stat(
        rd_g, "cycles",
        "fe_redirect_valid (frontend restart, one cycle after the E1-end redirect) -> "
        "first issue grant (I1) at the target pc (pc match only)", args.min_samples)
    items["redirect_frontend_to_target_dispatch"] = stat(
        rd_d, "cycles",
        "fe_redirect_valid -> first dispatch (R2 into IQ) at the target pc (pc match only)",
        args.min_samples)
    items["redirect_frontend_to_first_grant"] = stat(
        run_redirects(sel_rd, "RD")[0], "cycles",
        "fe_redirect_valid -> first subsequent issue grant of any lane", args.min_samples)

    for key, it in items.items():
        if it.get("value") is None:
            miss.append(key)

    sim_res = {}
    rp = os.path.join(os.path.dirname(os.path.abspath(args.log)), "result.json")
    if os.path.exists(rp):
        try:
            with open(rp) as f:
                r = json.load(f)
            for k in ("status", "cycles", "retired", "ipc", "tohost", "reason",
                      "trace_consistent", "elf_sha256"):
                if k in r:
                    sim_res[k] = r[k]
        except Exception as e:
            sim_res = {"parse_error": str(e)}

    out = {
        "meta": {
            "probe_log": os.path.abspath(args.log),
            "elf": os.path.abspath(args.elf),
            "sim_result": sim_res,
            "units_note": "All values are event-cycle deltas sampled at posedge; "
                          "'cycles' = later event cycle - earlier event cycle. The number "
                          "of pipeline stages from first to last event is delta+1.",
            "symbols": {k: hex(v) for k, v in S.items()},
        },
        "items": items,
        "missing": sorted(set(miss)),
    }
    txt = json.dumps(out, indent=2, sort_keys=False)
    if args.result:
        with open(args.result, "w") as f:
            f.write(txt + "\n")
    print(txt)
    return 0


if __name__ == "__main__":
    sys.exit(main())
