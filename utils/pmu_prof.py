#!/usr/bin/env python3
"""pmu_prof.py — 解析 pmu_prof（CoreMark i<N> + PMU）的仿真产物，出计数表 + 交叉验证表

输入（均由 utils/pmu_prof.sh 产出）:
  --sim     sim.log       仿真 stdout（TB 的 [pmu]/[wh2]/[lu]/[pmu-dedup] 行）
  --result  result.json   run_core_rtl 的判据文件（cycles/retired/status）
  --dump    mem.dump      harness +dump（`<addr> <value>` 每行一个非零 64-bit 字）
  --iters   N             CoreMark 迭代数（只用于表头）
  --outdir  DIR           产物目录
  --csv     FILE          计数表 CSV（默认 <outdir>/pmu.csv）

PMU 快照地址（与 verification/testcases/directed/pmu_prof/src/pmu_hooks.c 一致）:
  0x8000_1800 + 0x00  pre   (mcycle, minstret, hpm3..10)
  0x8000_1800 + 0x80  stop
  0x8000_1800 + 0x100 fin
  0x8000_1800 + 0x180 fin_mcycle-pre_mcycle / cm_cycles / cm_instr
dump 里零值词不落行（TB 只写非零），缺行按 0 处理 —— 零计数本身也是判据（8 个
mhpmevent 必须都在计）。

交叉验证判据（同事件同窗口）
  两个窗口：PMU 事件窗口 = [t_prog, fin]（t_prog 由 crt0 记录：复位→mhpmevent
  生效的拍数；fin 是 tohost 前的快照），TB 探针窗口 = [0, tohost 冻结]。
  每个事件每拍至多 1 个脉冲，因此漏计上界 = t_prog + 尾声（result.cycles -
  fin.mcycle）+ 4，运行时实测（不写死百分比）。
  一致      : PMU ≤ TB，且 TB-PMU 不超过该预算（并打印差值/预算）。
  不一致    : PMU 反超 TB（不可能，PMU 窗口 ⊆ TB），或缺口超过预算 → 真缺陷。
  语义不同  : 两者定义不同（事件源/分区覆盖不同），不算缺陷，必须给差异原因。
退出码: 0 = 8 个计数器非零且无「不一致」；1 = 有「不一致」或有计数器为 0；2 = 输入错误。
"""
import argparse
import json
import os
import re
import sys

# 事件号 → 名称，顺序 = crt0_pmu.S 里 mhpmevent3..10 的编程顺序
EVENTS = [
    (0x02, "l1i_miss"),
    (0x0D, "l1d_ld_miss"),
    (0x33, "iq_empty"),
    (0x35, "load_use"),
    (0x27, "fe_stall"),
    (0x28, "be_stall"),
    (0x06, "cond_mispred"),
    (0x37, "misp_redirect"),
]
SNAP_BASE = 0x80001800
SNAP_STRIDE = 0x80
FIELDS = ["mcycle", "minstret"] + [e[1] for e in EVENTS]

KV_RE = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)=(-?\d+)")
DUMP_RE = re.compile(r"^([0-9a-fA-F]{16})\s+([0-9a-fA-F]{16})\s*$")


def parse_sections(path):
    sec = {"pmu": {}, "wh2": {}, "lu": {}, "dedup": {}}
    with open(path, "r", errors="replace") as f:
        for line in f:
            for tag, key in (("[pmu] ", "pmu"), ("[pmu-dedup] ", "dedup"),
                             ("[wh2] ", "wh2"), ("[lu] ", "lu")):
                if line.startswith(tag):
                    for k, v in KV_RE.findall(line):
                        sec[key][k] = int(v)
                    break
    return sec


def load_snapshots(path):
    mem = {}
    with open(path, "r", errors="replace") as f:
        for line in f:
            m = DUMP_RE.match(line.strip())
            if m:
                mem[int(m.group(1), 16)] = int(m.group(2), 16)

    def snap(off):
        return [mem.get(SNAP_BASE + off + 8 * i, 0) for i in range(len(FIELDS))]

    pre = snap(0 * SNAP_STRIDE)
    stop = snap(1 * SNAP_STRIDE)
    fin = snap(2 * SNAP_STRIDE)
    win = [mem.get(SNAP_BASE + 3 * SNAP_STRIDE + 8 * i, 0) for i in range(3)]
    t_prog = mem.get(SNAP_BASE + 0x1A0, 0)   # crt0 记录的"复位→PMU 生效"拍数
    return pre, stop, fin, win, t_prog


def delta_counts(a, b):
    # 快照差值（计数器单调，除非软件写；本程序不写）
    return [x - y for x, y in zip(a, b)]


def fmt_rate(num, den, scale):
    if not den:
        return "-"
    return "%.6f" % (float(num) * scale / den)


def counter_rows(pre, stop, fin):
    rows = []
    for i, name in enumerate(FIELDS):
        if name == "mcycle":
            ev = "0xc00"
        elif name == "minstret":
            ev = "0xc02"
        else:
            ev = "0x%02x" % EVENTS[i - 2][0]
        rows.append({
            "event": ev,
            "name": name,
            "win": stop[i] - pre[i],
            "full": fin[i],
        })
    return rows


def check(name, pmu_val, ref_name, ref_val, note="", kind="same", budget=0):
    """kind: same = 同一事件同窗口（PMU 窗口 ⊆ TB 窗口）；
             differ = 语义不同（不算缺陷）
    判据（same）：ref - pmu 必须 ≤ budget。budget = 前导盲区（t_prog，实测的
    "复位→mhpmevent 生效"拍数，每拍最多 1 个事件脉冲）+ 尾声（fin 快照→TB 冻结）。
    PMU > ref（反向）不可能，直接判缺陷。"""
    if ref_val is None:
        return {"check": name, "pmu": pmu_val, "ref_name": ref_name, "ref": None,
                "delta": None, "verdict": "N/A", "note": note}
    d = pmu_val - ref_val
    if kind == "differ":
        verdict = "语义不同"
    elif d > 2:
        verdict = "不一致"
        note = (note + "；" if note else "") + "PMU 反超 TB %+d（不可能，PMU 窗口 ⊆ TB）" % d
    elif -d <= budget:
        verdict = "一致"
        note = (note + "；" if note else "") + "窗口边缘差 %+d ≤ 预算 %d" % (d, budget)
    else:
        verdict = "不一致"
        note = (note + "；" if note else "") + "缺口 %+d > 预算 %d" % (-d, budget)
    return {"check": name, "pmu": pmu_val, "ref_name": ref_name, "ref": ref_val,
            "delta": d, "verdict": verdict, "note": note, "budget": budget}


def main(argv=None):
    ap = argparse.ArgumentParser(description="pmu_prof report")
    ap.add_argument("--sim", required=True)
    ap.add_argument("--result", required=True)
    ap.add_argument("--dump", required=True)
    ap.add_argument("--iters", type=int, default=10)
    ap.add_argument("--outdir", default=".")
    ap.add_argument("--csv", default=None)
    ap.add_argument("--rtl-fp", default="")
    args = ap.parse_args(argv)

    for p in (args.sim, args.result, args.dump):
        if not os.path.isfile(p):
            print("[pmu_prof] 缺少输入: %s" % p, file=sys.stderr)
            return 2

    sec = parse_sections(args.sim)
    pre, stop, fin, winmem, t_prog = load_snapshots(args.dump)
    res = json.load(open(args.result))

    rows = counter_rows(pre, stop, fin)
    win_cyc = winmem[0]
    win_ins = stop[1] - pre[1]
    if win_cyc == 0:            # 兜底（极少见）
        win_cyc = stop[0] - pre[0]

    # 窗口预算：PMU 事件窗口 = [t_prog, fin]，TB = [0, TB_cycles]。
    # 每个事件每拍至多 1 个脉冲 ⇒ 缺口上界 = t_prog（前导）+ 尾声。
    epilogue = max(0, int(res.get("cycles") or 0) - fin[0])
    budget = t_prog + epilogue + 4

    pmu = sec["pmu"]
    wh2 = sec["wh2"]
    lu = sec["lu"]
    dd = sec["dedup"]

    # ---------------- 交叉验证 ----------------
    def ev(name):
        return fin[2 + [e[1] for e in EVENTS].index(name)]

    checks = []
    checks.append(check("hpm3 0x37 vs [pmu-dedup] e1_bcast", ev("misp_redirect"),
                        "e1_bcast", dd.get("e1_bcast"),
                        "同一信号 fc_ren_br_mispredict（E1 误预测广播）", budget=budget))
    checks.append(check("hpm3 0x37 vs [pmu] redirects (0x36)", ev("misp_redirect"),
                        "redirects", pmu.get("redirects"),
                        "0x36 计所有 flush 广播（misp + trap/CSR/sfence/xret），0x37 只计"
                        "SRC_MISP；CoreMark 无 trap/xret，本负载两者应相等（语义不同，旁证用）",
                        kind="differ"))
    checks.append(check("hpm10 0x06 vs [pmu] cond_mispred", ev("cond_mispred"),
                        "cond_mispred", pmu.get("cond_mispred"),
                        "同一事件号 0x06（TB pmu_cnt[6]）", budget=budget))
    checks.append(check("hpm4 0x27 vs [pmu] fetch_stall_cycles", ev("fe_stall"),
                        "fetch_stall_cycles", pmu.get("fetch_stall_cycles"),
                        "同一事件号 0x27（fe_stall != 0）", budget=budget))
    checks.append(check("hpm5 0x28 vs [pmu] backend_stall_cycles", ev("be_stall"),
                        "backend_stall_cycles", pmu.get("backend_stall_cycles"),
                        "同一事件号 0x28（|issue_empty）", budget=budget))
    checks.append(check("hpm6 0x33 vs [pmu] iq_empty", ev("iq_empty"),
                        "iq_empty", pmu.get("iq_empty"),
                        "同一事件号 0x33（五分区全空且无 grant）", budget=budget))
    rob = wh2.get("robempty")
    ne = wh2.get("ne")
    if rob is not None and ne is not None:
        checks.append(check("hpm6 0x33 vs [wh2] robempty+ne", ev("iq_empty"),
                            "robempty+ne", rob + ne,
                            "独立分解：无 grant 拍 = ROB 空 + ROB 非空且 IQ 空",
                            budget=budget))
    checks.append(check("hpm7 0x35 vs [pmu] lduse", ev("load_use"),
                        "lduse", pmu.get("lduse"),
                        "同一事件号 0x35（IQ 源生产者是在飞 load 且未就绪）",
                        budget=budget))
    checks.append(check("hpm8 0x0d vs [pmu] l1d_ld_miss", ev("l1d_ld_miss"),
                        "l1d_ld_miss", pmu.get("l1d_ld_miss"),
                        "同一事件号 0x0D（L1D load miss 脉冲）", budget=budget))
    checks.append(check("hpm9 0x02 vs [pmu] l1i_miss", ev("l1i_miss"),
                        "l1i_miss", pmu.get("l1i_miss"),
                        "同一事件号 0x02（L1I demand 行 miss）", budget=budget))
    if lu.get("blk_cycles") is not None:
        checks.append(check("hpm7 0x35 vs [lu] blk_cycles", ev("load_use"),
                            "blk_cycles", lu.get("blk_cycles"),
                            "PMU 覆盖 ALU/MD/BR/FP/MEM 五个分区；[lu] 只清点 ALU "
                            "分区 → PMU ≥ 探针，差额来自其余分区的 load-use 阻塞拍",
                            kind="differ"))
    if lu.get("miss") is not None:
        checks.append(check("hpm8 0x0d vs [lu] m1 miss", ev("l1d_ld_miss"),
                            "m1 miss", lu.get("miss"),
                            "0x0D 是 L1D 每次 miss 请求的脉冲（MSHR/重放口径）；"
                            "[lu] miss 是 M1 拍上 load 分类，跨行/成对/重放时计数点不同",
                            kind="differ"))
    checks.append(check("minstret(fin) vs result.retired", fin[1],
                        "retired", res.get("retired"),
                        "minstret 与 TB retired 同源（退休计数），尾部差 = fin 快照后"
                        "落盘/写 tohost 的指令", budget=epilogue * 6 + 8))
    checks.append(check("mcycle(fin) vs result.cycles", fin[0],
                        "cycles", res.get("cycles"),
                        "mcycle 与 TB cycle_q 同源（每拍 +1），尾部差 = fin 快照后到冻结",
                        budget=epilogue + 4))

    # ---------------- 输出 ----------------
    os.makedirs(args.outdir, exist_ok=True)
    csv_path = args.csv or os.path.join(args.outdir, "pmu.csv")
    with open(csv_path, "w") as f:
        f.write("# pmu_prof csv: iters=%d elf_sha256=%s rtl_fingerprint=%s status=%s\n"
                % (args.iters, res.get("elf_sha256", ""), args.rtl_fp,
                   res.get("status", "")))
        f.write("window,event,name,count,per_1000_instr,per_cycle\n")
        for wname, den_i, den_c in (("cm_window", win_ins, win_cyc),
                                    ("full", fin[1], fin[0])):
            for r in rows:
                if wname == "cm_window":
                    cnt = r["win"]
                else:
                    cnt = r["full"]
                if r["name"] in ("mcycle", "minstret"):
                    f.write("%s,%s,%s,%d,-,-\n" % (wname, r["event"], r["name"], cnt))
                else:
                    f.write("%s,%s,%s,%d,%s,%s\n"
                            % (wname, r["event"], r["name"], cnt,
                               fmt_rate(cnt, den_i, 1000.0),
                               fmt_rate(cnt, den_c, 1.0)))

    xcsv = os.path.join(args.outdir, "pmu_xcheck.csv")
    with open(xcsv, "w") as f:
        f.write("check,pmu,ref_name,ref,delta,budget,verdict,note\n")
        for c in checks:
            f.write('"%s",%s,%s,%s,%s,%s,%s,"%s"\n'
                    % (c["check"], c["pmu"], c["ref_name"],
                       "" if c["ref"] is None else c["ref"],
                       "" if c["delta"] is None else c["delta"],
                       c.get("budget", ""), c["verdict"],
                       c["note"].replace('"', "'")))

    # ---- 屏幕表格 ----
    def table_window(title, getter, den_i, den_c):
        print("\n== %s ==" % title)
        print("%-7s %-16s %14s %14s %12s" % ("event", "name", "count",
                                             "per-1k-instr", "per-cycle"))
        for r in rows:
            cnt = getter(r)
            if r["name"] in ("mcycle", "minstret"):
                print("%-7s %-16s %14d %14s %12s"
                      % (r["event"], r["name"], cnt, "-", "-"))
            else:
                print("%-7s %-16s %14d %14s %12s"
                      % (r["event"], r["name"], cnt,
                         fmt_rate(cnt, den_i, 1000.0), fmt_rate(cnt, den_c, 1.0)))

    print("[pmu_prof] iters=%d status=%s cycles=%s retired=%s crc=%s"
          % (args.iters, res.get("status"), res.get("cycles"), res.get("retired"),
             res.get("crc")))
    print("[pmu_prof] elf_sha256=%s" % res.get("elf_sha256", ""))
    print("[pmu_prof] 快照: pre/stop/fin @0x%08x；CoreMark 窗口 cm_cycles=%d cm_instr=%d"
          % (SNAP_BASE, winmem[1], winmem[2]))
    print("[pmu_prof] 窗口差预算: 前导 t_prog=%d 拍 + 尾声 %d 拍 + 4 = %d"
          % (t_prog, epilogue, budget))
    table_window("CoreMark 计时窗口（stop - pre，瓶颈分析主口径）",
                 lambda r: r["win"], win_ins, win_cyc)
    table_window("整轮（fin，与 TB 探针同窗口，交叉验证口径）",
                 lambda r: r["full"], fin[1], fin[0])

    print("\n== 交叉验证（PMU 软件读数 vs TB 探针）==")
    print("%-38s %12s %20s %12s %8s  %s"
          % ("check", "pmu", "ref", "delta", "判定", "说明"))
    for c in checks:
        print("%-38s %12d %20s %12s %8s  %s"
              % (c["check"], c["pmu"],
                 ("%s=%s" % (c["ref_name"], "" if c["ref"] is None else c["ref"])),
                 "" if c["delta"] is None else "%+d" % c["delta"],
                 c["verdict"], c["note"]))

    # ---- 判定 ----
    zero = [r["name"] for r in rows if r["name"] not in ("mcycle", "minstret")
            and r["full"] == 0]
    bad = [c for c in checks if c["verdict"] == "不一致"]
    n_ok = sum(1 for c in checks if c["verdict"] == "一致")
    print("\n[pmu_prof] 一致 %d 项 / 语义不同 %d 项 / 不一致 %d 项；8 个事件计数器为 0 的: %s"
          % (n_ok, sum(1 for c in checks if c["verdict"] == "语义不同"),
             len(bad), ",".join(zero) if zero else "无"))
    print("[pmu_prof] CSV: %s ；交叉验证: %s" % (csv_path, xcsv))

    if zero or bad:
        return 1
    if n_ok < 5:
        print("[pmu_prof] 一致项 < 5（%d）" % n_ok, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
