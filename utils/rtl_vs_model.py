#!/usr/bin/env python3
"""rtl_vs_model.py — RTL 与模型（ISS cycle model）的 CoreMark cycles/iteration 偏差对比。

判据（`SC-1-14`）：同 ELF / 同 ITERS / 同测量点下
  |rtl_cpi - model_cpi| / model_cpi ≤ 5%  → within_band=true（pass）
  5%–15%                                → within_band=false, band="calibrate"
  >15%                                  → within_band=false, band="invalid"
输出 `logs/rtl_model/latest/compare.json`，字段与 `plan/goal.tsv` 的 check_cmd 对齐。

用法:
  python3 utils/rtl_vs_model.py [--rtl logs/perf/rtl/latest/coremark.json]
                                [--model logs/perf/latest/coremark.json]
                                [--out logs/rtl_model/latest/compare.json]
退出码: 0 = within_band; 1 = 超出带; 2 = 输入缺失/不一致。
"""
import argparse
import json
import os
import sys


def load(path):
    if not os.path.exists(path):
        sys.exit("missing input: %s" % path)
    with open(path) as f:
        return json.load(f)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rtl", default="logs/perf/rtl/latest/coremark.json")
    ap.add_argument("--model", default="logs/perf/latest/coremark.json")
    ap.add_argument("--out", default="logs/rtl_model/latest/compare.json")
    a = ap.parse_args()

    rtl = load(a.rtl)
    mdl = load(a.model)
    if rtl.get("iters") != mdl.get("iters"):
        sys.exit("iters mismatch: rtl=%s model=%s" % (rtl.get("iters"), mdl.get("iters")))
    if rtl.get("elf_sha256") != mdl.get("elf_sha256"):
        sys.exit("elf mismatch: rtl=%s model=%s" % (rtl.get("elf_sha256"), mdl.get("elf_sha256")))

    it = rtl["iters"]
    rtl_cpi = rtl["cycles"] / float(it)
    mdl_cpi = mdl["cycles"] / float(it)
    dev = abs(rtl_cpi - mdl_cpi) / mdl_cpi
    band = "pass" if dev <= 0.05 else ("calibrate" if dev <= 0.15 else "invalid")

    out = {
        "elf_sha256": rtl["elf_sha256"],
        "elf_sha256_rtl": rtl.get("elf_sha256"),
        "elf_sha256_model": mdl.get("elf_sha256"),
        "iters": it,
        "rtl": {"cycles": rtl["cycles"], "cycles_per_iter": round(rtl_cpi, 2),
                "score": rtl.get("score"), "dut": rtl.get("dut")},
        "model": {"cycles": mdl["cycles"], "cycles_per_iter": round(mdl_cpi, 2),
                  "score": mdl.get("score"), "dut": mdl.get("dut")},
        "ratio_rtl_over_model": round(rtl_cpi / mdl_cpi, 4),
        "deviation": round(dev, 4),
        "band": band,
        "within_band": band == "pass",
        "note": ("模型为理想化 cycle model（1 拍访存、无 BPU 预测误差）；>15% 属建模口径差异，"
                 "需模型侧加入访存延迟与预测器后才能作为判据" if band == "invalid" else ""),
    }
    os.makedirs(os.path.dirname(a.out), exist_ok=True)
    with open(a.out, "w") as f:
        json.dump(out, f, indent=2)
    print("rtl_cpi=%.2f model_cpi=%.2f ratio=%.3f dev=%.1f%% band=%s -> %s"
          % (rtl_cpi, mdl_cpi, out["ratio_rtl_over_model"], dev * 100, band, a.out))
    return 0 if out["within_band"] else 1


if __name__ == "__main__":
    sys.exit(main())
