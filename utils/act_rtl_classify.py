#!/usr/bin/env python3
"""act_rtl_classify.py — 给 ACT-on-RTL 的 summary.json 补「每例失败归因」。

背景：verification/testcases/riscv/act4/run_rtl.sh 只写 status（pass/fail/unsupported），
失败原因埋在 logs/act/rtl/cases/<case>/sim.log 的首个 `%Error` 行里。判据
（SC-1-04：`.fail==0`）不允许"丢弃/静默"，所以每一条失败都必须落到一个可
解释的桶里，报告里逐条可查。

本脚本原地补写 latest/summary.json（原子替换）：
  buckets      : {<bucket>: <count>}
  failures     : [{case, suite, bucket, signature, log}]   （与 cases 同序）
  unsupported  : [{case, suite, reason}]                   （run_rtl 的 unsupported 明细）

桶的判定只认 sim.log 首个 `%Error`（没有则看 DEADLOCK / 无输出）：

  fe_chk-guard       verification/tb/core/fe_stream_check.sv 的 loop 白名单守卫
  fe_chk-stream      verification/tb/core/fe_stream_check.sv 的取指流不变量
  rtl-nc-block       rtl/lsu 的 I-202 A3（NC 访问越出 8 B 块）
  rtl-nc-owner       rtl/lsu 的 I-202 A1/A2（NC 响应归属）
  rtl-l1i-multitag   rtl/frontend fetch_pipe 多 way 同时 tag 命中
  rtl-deadlock       退休停摆（DEADLOCK）
  tohost-mismatch    断言没红但测试自判失败（tohost!=1 / RVCP 失配）= 真功能错
  tohost-mismatch    仿真正常结束但 tohost != 1 / 未命中
  timeout            超过 ACT_RTL_CASE_TIMEOUT

用法:
  python3 utils/act_rtl_classify.py                # 默认 logs/act/rtl/latest
  python3 utils/act_rtl_classify.py <out_dir>      # <out_dir>/latest/summary.json
"""
import json
import os
import re
import sys

PATS = [
    ("fe_chk-guard", "fe_stream_check.sv", "loop whitelist consumed"),
    ("fe_chk-stream", "fe_stream_check.sv", "fetch-stream invariant violated"),
    ("rtl-nc-block", "openpif_lsu.sv", "NC access outside its natural 8 B block"),
    ("rtl-nc-owner", "openpif_lsu.sv", "NC completion not owned"),
    ("rtl-nc-owner", "openpif_lsu.sv", "orphan NC response"),
    ("rtl-l1i-multitag", "openpif_fetch_pipe.sv", "multiple L1I tag matches"),
    ("rtl-deadlock", "tb_openpif_core.sv", "DEADLOCK"),
    ("tohost-mismatch", "FAIL reason=tohost", ""),
]


def classify(sim_log):
    if not os.path.exists(sim_log):
        return "no-log", ""
    first = ""
    tohost_fail = ""
    rvcp = ""
    for ln in open(sim_log, errors="replace"):
        # `%Error: <file>:... Verilog $stop` 只是 $stop 的收尾行，不是签名
        if (not first and ("%Error" in ln or "DEADLOCK" in ln)
                and "Verilog $stop" not in ln):
            first = ln.strip()
        if not tohost_fail and "[core] FAIL reason=" in ln:
            tohost_fail = ln.strip()
        if not rvcp and "RVCP-SUMMARY" in ln and "FAILED" in ln:
            rvcp = ln.strip()
    if not first:
        # 断言没打红但测试自己判失败（tohost!=1 / RVCP 失配）：这是真功能错，
        # 必须单列，不能落进 "no-error"。
        if tohost_fail:
            return "tohost-mismatch", (tohost_fail + (" | " + rvcp if rvcp else ""))[:200]
        return "no-error", ""
    sig = re.sub(r"^\[\d+\]\s*", "", first)
    sig = re.sub(r"%Error: ([^:]+):\d+: (Assertion failed in [^:]*: )?", r"\1: ", sig)
    for bucket, fname, needle in PATS:
        if fname in first and needle in first:
            return bucket, sig[:200]
    return "rtl-other", sig[:200]


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "logs/act/rtl"
    latest = os.path.join(out, "latest", "summary.json")
    if not os.path.isfile(latest):
        sys.exit("缺 %s" % latest)
    s = json.load(open(latest))
    buckets, failures, unsupported = {}, [], []
    for c in s.get("cases", []):
        if c["status"] == "pass":
            continue
        log = os.path.join(out, "cases", c["path"][:-4] if c["path"].endswith(".elf") else c["path"])
        sig = ""
        if c["status"] == "unsupported":
            bucket = "unsupported"
            rec = {"case": c["name"], "suite": c["suite"], "reason": "tohost 重定位失败（见 work/index.tsv）"}
            unsupported.append(rec)
        elif c["status"] == "timeout":
            bucket = "timeout"
            sig = "case timeout"
        else:
            bucket, sig = classify(os.path.join(log, "sim.log"))
        buckets[bucket] = buckets.get(bucket, 0) + 1
        failures.append({"case": c["name"], "suite": c["suite"], "status": c["status"],
                         "bucket": bucket, "signature": sig, "log": os.path.relpath(log, out)})
    # 重新归集三个子集桶：扁平化的 ELF 目录（重链语料）没有 suite 子目录，
    # run_rtl.sh 的 path 前缀判据会得到 0；这里按用例名兜底（与国际目录结构无关）。
    def rebucket(sel):
        b = {"total": 0, "pass": 0, "fail": 0, "unsupported": 0, "cases": []}
        for c in s.get("cases", []):
            if not sel(c):
                continue
            b["total"] += 1
            b[c["status"]] = b.get(c["status"], 0) + 1
            b["cases"].append(c["name"])
        return b

    def is_sv39(c):
        return "sv39" in c["name"].lower() or "sv39" in c["path"].lower()

    def is_pmp(c):
        return c["name"].startswith("PMP_") or c["path"].startswith("priv/PMP/")

    def is_im(c):
        n, pth = c["name"], c["path"]
        if pth.startswith("priv/") or "/priv/" in pth or n.startswith(("PMP_", "Sv_")):
            return False
        return n.startswith("I-") or n.startswith("M-")

    sv39 = rebucket(is_sv39)
    pmp = rebucket(is_pmp)
    if sv39["total"]:
        s["sv39"] = sv39
    if pmp["total"]:
        s["pmp"] = pmp
    im = rebucket(is_im)
    if im["total"]:
        s["rv64i_m"] = im
    s["buckets"] = buckets
    s["failures"] = failures
    s["unsupported_cases"] = unsupported
    tmp = latest + ".tmp"
    with open(tmp, "w") as fp:
        json.dump(s, fp, ensure_ascii=False, indent=2)
        fp.write("\n")
    os.replace(tmp, latest)
    print("classified %d failing cases: %s" % (len(failures), buckets))
    for b, n in sorted(buckets.items(), key=lambda kv: -kv[1]):
        print("  %-18s %4d" % (b, n))


if __name__ == "__main__":
    main()
