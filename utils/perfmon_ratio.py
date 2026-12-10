#!/usr/bin/env python3
"""perfmon_ratio.py — i10 `+perfmon` 终值归一化表（per 1000 cycles / 占用项数 / IPC）。

定位：`run_coremark.sh` 的 `coremark.json` 只留 cycles/retired/score，判"瓶颈搬到哪了"
要看 `[perfmon]` 那行原始计数（`logs/perf/rtl/<tag>/run/sim.log`）。绝对值随 iters 变，
跨变体比较必须归一化成"每千拍"或"平均占用项数"（`ckpt-width-inventory.md` §4.2 的口径）。
本脚本读 json + 其 `run_log` 里的最后一条 `[perfmon]`，出表；不做判定、不做门。

口径（与 §4.2 一致）：
  fe_stall[c1]/1000cyc   ST_IBUF_FULL（`fetch_pipe.sv:315`）= 前端被 rename 反压
  fe_stall[c2]/1000cyc   ST_ICACHE_MISS        fe_stall[c4]/1000cyc  ST_WAY_REPLAY
  fe_stall 合计           c1+c2+c4（其余码全 0，另见 frontend 码表 0/5/6/…）
  disp / struct / issue / iq_empty / robempty / ne / disp_gap[0] /1000cyc
  ibuf_occ_avg = ibuf_occ_milli_tb/1000（项数，深度 48 = `fe_types_pkg.sv:27`）
  iq_occ_avg   = iq_occ_milli/1000   （项数，深度 48 = `IQ_ALU_N`，**只含 ALU 分区**）
  IPC          = retired / cycles（取 coremark.json，不用 perfmon 的 cycles_q）

用法：
  python3 utils/perfmon_ratio.py wt/ckpt9/logs/perf/rtl/ckpt9/i10-reuse
  python3 utils/perfmon_ratio.py <run_dir_or_coremark.json> [more...] [--labels a,b]
  ... --baseline <run_dir>        # 仅两路时追加 Δ 列
  ... --json                      # 机读
  <run_dir> 可以是运行目录、`coremark.json`、或含多个 coremark.json 的父目录（取最新 mtime）。

退出码：0 全部解析成功 / 1 任一路缺 `[perfmon]`（该路标 n/a）/ 3 输入不是 coremark.json / 4 路径不存在 / 5 该轮是 `--fingerprint-only`（非权威性能数）。
"""
import argparse
import json
import os
import re
import sys

IBUF_DEPTH = 48          # rtl/frontend/openpif_fe_types_pkg.sv:27
IQ_ALU_DEPTH = 48        # rtl/issue/pkg/openpif_issue_pkg.sv:83
KV_RE = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)=([0-9]+(?:/[0-9]+)*)")


def find_coremark(path):
    # rc 语义：3 = 输入不是 coremark.json（路径存在但类型不对）；4 = 路径不存在。
    # 分开是为了不把"路径打错"误判成"工具坏"（2026-11-28 实测踩过）。
    if not os.path.exists(path):
        raise SystemExit(4)
    if os.path.isfile(path):
        if path.endswith(".json"):
            return path
        raise SystemExit(3)
    best, best_mt = None, -1.0
    for root, _dirs, files in os.walk(path):
        if "coremark.json" in files:
            p = os.path.join(root, "coremark.json")
            mt = os.path.getmtime(p)
            if mt > best_mt:
                best, best_mt = p, mt
    if best is None:
        raise SystemExit(3)
    return best


def last_perfmon(run_log):
    if not run_log or not os.path.isfile(run_log):
        return None
    last = None
    with open(run_log, "r", errors="replace") as f:
        for line in f:
            if "[perfmon]" in line:
                last = line
    if last is None:
        return None
    return dict(KV_RE.findall(last))


def per_k(v, cycles):
    return None if v is None or not cycles else v * 1000.0 / cycles


def load(path):
    jp = find_coremark(path)
    with open(jp, "r") as f:
        j = json.load(f)
    pm = last_perfmon(j.get("run_log")) or {}
    cycles = j.get("cycles") or int(pm.get("tb_cycles", 0) or 0)
    retired = j.get("retired") or int(pm.get("tb_retired", 0) or 0)
    fe = [int(x) for x in pm["fe_stall"].split("/")] if "fe_stall" in pm else []
    gap = [int(x) for x in pm["disp_gap"].split("/")] if "disp_gap" in pm else []
    ibuf_milli = pm.get("ibuf_occ_milli_tb")
    iq_milli = pm.get("iq_occ_milli")

    def pk(key, idx=None):
        if key not in pm:
            return None
        return per_k(int(pm[key].split("/")[idx] if idx is not None else pm[key]), cycles)

    rows = [
        ("fe_stall[c1 ibuf]", pk("fe_stall", 0), "per1000", "ST_IBUF_FULL：前端被 rename 反压"),
        ("fe_stall[c2 icache]", pk("fe_stall", 1), "per1000", "ST_ICACHE_MISS"),
        ("fe_stall[c4 way-rp]", pk("fe_stall", 3), "per1000", "ST_WAY_REPLAY"),
        ("fe_stall total", per_k(sum(fe) if fe else None, cycles),
         "per1000", "全部码求和（c1..c8；本设计只有 c1/c2/c4 非 0）"),
        ("disp", pk("disp"), "per1000", "有 dispatch 的拍"),
        ("disp_gap[1]", per_k(gap[1] if len(gap) > 1 else None, cycles),
         "per1000", "间隔 1 拍 = 连续两拍都有 dispatch"),
        ("struct", pk("struct"), "per1000", "有项未发"),
        ("issue", pk("issue"), "per1000", "有发射的拍"),
        ("iq_empty", pk("iq_empty"), "per1000", ""),
        ("robempty", pk("robempty"), "per1000", "重定向后重填窗"),
        ("ne", pk("ne"), "per1000", "IQ 全空、ROB 非空"),
        ("ibuf_occ_avg", (float(ibuf_milli) / 1000.0) if ibuf_milli else None,
         f"/{IBUF_DEPTH}", "平均占用项数（TB 侧）"),
        ("iq_occ_avg", (float(iq_milli) / 1000.0) if iq_milli else None,
         f"/{IQ_ALU_DEPTH}", "平均占用项数（只含 IQ_ALU）"),
        ("IPC", (retired / cycles) if cycles else None, "ratio", "retired/cycles"),
    ]
    return {
        "src": jp,
        "label": os.path.basename(os.path.dirname(os.path.dirname(os.path.dirname(jp))))
        if jp.count(os.sep) > 3 else os.path.basename(os.path.dirname(jp)),
        "rtl_fingerprint": (j.get("rtl_fingerprint") or "")[:12],
        "dut": j.get("dut"), "iters": j.get("iters"),
        "cycles": cycles, "retired": retired, "score": j.get("score"),
        "crc_ok": j.get("crc_ok") is True or j.get("crc_ok") == "ok",
        # @spec-why --fingerprint-only 的 json 里 authoritative_cycles=false（迭代数与 ELF 不匹配）：
        # 那种轮次的 cycles 不能进比值表，否则会被当成 i10 性能数引用。
        "authoritative": j.get("authoritative_cycles", True) is not False,
        "profile": j.get("profile", "full"),
        "has_perfmon": bool(pm),
        "rows": rows,
    }


def fmt(v, kind):
    if v is None:
        return "n/a"
    if kind == "per1000":
        return f"{v:.2f}"
    if kind == "ratio":
        return f"{v:.4f}"
    return f"{v:.2f}/{kind.lstrip('/')}"


def main(argv=None):
    ap = argparse.ArgumentParser(description="i10 [perfmon] 归一化表")
    ap.add_argument("paths", nargs="+", help="运行目录 / coremark.json / 父目录")
    ap.add_argument("--labels", help="逗号分隔，覆盖列名（默认取 tag 目录名）")
    ap.add_argument("--baseline", help="基线路（仅两路时追加 Δ 列）")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)

    paths = list(a.paths)
    if a.baseline:
        paths.insert(0, a.baseline)
    runs = [load(p) for p in paths]
    if a.labels:
        labels = a.labels.split(",")
        for r, l in zip(runs, labels):
            r["label"] = l

    bad = [r for r in runs if not r.get("authoritative", True)]
    if bad:
        print("REFUSE: %d 轮是 --fingerprint-only 产物（authoritative_cycles=false），不能当性能数"
              % len(bad), file=sys.stderr)
        return 5
    rc = 0 if all(r["has_perfmon"] for r in runs) else 1
    if a.json:
        print(json.dumps({"runs": runs, "complete": rc == 0}, ensure_ascii=False, indent=1))
        return rc

    head = ["量", "口径"] + [f"{r['label']} {r['rtl_fingerprint']}" for r in runs]
    if len(runs) == 2:
        head.append("Δ")
    widths = [max(len(str(head[0])), 18), 10] + [16] * len(runs) + ([14] if len(runs) == 2 else [])
    print("  ".join(str(h).ljust(w) for h, w in zip(head, widths)))
    print("  ".join("-" * w for w in widths))
    for i, (name, _v, kind, note) in enumerate(runs[0]["rows"]):
        cells = [name.ljust(widths[0]), kind.ljust(widths[1])]
        vals = [r["rows"][i][1] for r in runs]
        cells += [fmt(v, kind).ljust(16) for v in vals]
        if len(runs) == 2:
            d = "n/a"
            if vals[0] is not None and vals[1] is not None and vals[0] != 0:
                d = f"{(vals[1] - vals[0]) * 100.0 / vals[0]:+.1f}%"
            cells.append(d.ljust(14))
        print("  ".join(cells) + ("" if not note else f"   # {note}"))
    print()
    for r in runs:
        print(f"{r['label']}: cycles={r['cycles']} retired={r['retired']} score={r['score']} "
              f"crc_ok={r['crc_ok']} perfmon={'ok' if r['has_perfmon'] else 'MISSING（需 --plusarg +perfmon）'}")
        print(f"  src={r['src']}")
    return rc


if __name__ == "__main__":
    sys.exit(main())
