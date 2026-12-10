#!/usr/bin/env python3
"""score.py — CoreMark-PRO 官方口径计分（QY920HP RTL 证据汇总）。

输入：<repo>/logs/rtl_core/cmpofficial/<wl>-<mode>/result.json（utils/run_core_rtl.sh 产物）
输出：
  results.tsv        逐 run 的 status/cycles/retired/ipc/tohost/计时窗口 ticks/iterations/ips/ERRORS
  cert-official.log  cert_median/cert_mark 官方脚本可吃的日志（仅 9 支官方 workload 的 perf run）
  终端               上游 cert_mark.pl 的 MARK RESULTS TABLE（9 支齐全才有数）+ 局部 geomean（标注 partial）

计分口径：ips = iterations / (timed_ticks * 0.4ns)（2.5 GHz，period_ps=400），
   timed_ticks 取自 UART `-- <wl>:time(ns)=`（MITH 计时窗口 = al_signal_start..finished）。
"""
import json
import math
import os
import re
import subprocess
import sys
import time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
HERE = os.path.dirname(os.path.abspath(__file__))
LOG_ROOT = os.environ.get("CMP_LOG_ROOT") or os.path.join(ROOT, "logs", "rtl_core", "cmpofficial")
UP = os.environ.get("CMP_UPSTREAM") or os.path.join(ROOT, "testbenchs", "coremark-pro", "upstream")
if not os.path.isdir(os.path.join(UP, "mith")):
    # upstream/ 是 gitignore 的 EEMBC 浅克隆，不进 worktree：借用同一仓库主 checkout 的源码
    try:
        gcd = subprocess.check_output(["git", "-C", ROOT, "rev-parse", "--path-format=absolute",
                                       "--git-common-dir"], universal_newlines=True).strip()
        UP = os.path.join(os.path.dirname(gcd), "testbenchs", "coremark-pro", "upstream")
    except Exception:
        pass
assert os.path.isdir(os.path.join(UP, "mith")), "upstream sources not found: %s" % UP

ELF_BEG, ELF_END = "<!-- ELF-TABLE-BEGIN -->", "<!-- ELF-TABLE-END -->"
RES_BEG, RES_END = "<!-- RESULT-TABLE-BEGIN -->", "<!-- RESULT-TABLE-END -->"
SCORE_BEG, SCORE_END = "<!-- SCORE-BEGIN -->", "<!-- SCORE-END -->"

PERIOD_NS = 0.4                      # 2.5 GHz
FREQ_HZ = 2_500_000_000
OFFICIAL = ["cjpeg-rose7-preset", "linear_alg-mid-100x100-sp", "loops-all-mid-10k-sp",
            "nnet_test", "parser-125k", "radix2-big-64k", "sha-test", "zip-test", "core"]
REF = {"cjpeg-rose7-preset": 1 / 40.3438, "linear_alg-mid-100x100-sp": 1 / 38.5624,
       "loops-all-mid-10k-sp": 1 / 0.87959, "nnet_test": 1 / 1.45853,
       "parser-125k": 1 / 4.81116, "radix2-big-64k": 1 / 99.6587,
       "sha-test": 1 / 48.5201, "zip-test": 1 / 21.3618, "core": 10000 / 2855}

PAT = {k: re.compile(r"^-- %s:%s=([0-9.]+)" % ("%s", k)) for k in ("time(ns)", "iterations", "ERRORS", "time(secs)")}


def uart_text(d):
    txt = ""
    rj = os.path.join(d, "result.json")
    if os.path.exists(rj):
        try:
            txt += (json.load(open(rj)).get("uart") or "") + "\n"
        except Exception:
            pass
    for fn in ("sim.log", "driver.log"):
        p = os.path.join(d, fn)
        if os.path.exists(p):
            txt += open(p, encoding="utf-8", errors="replace").read()
    return txt


def grab(txt, wl, key):
    pat = re.compile(r"^-- %s:%s=([0-9.]+)" % (re.escape(wl), re.escape(key)))
    hit = [m.group(1) for m in map(pat.search, txt.splitlines()) if m]
    return hit[-1] if hit else None


def main():
    rows = []
    for name in sorted(os.listdir(LOG_ROOT)):
        d = os.path.join(LOG_ROOT, name)
        rj = os.path.join(d, "result.json")
        if not os.path.exists(rj):
            # 没有 result.json：若是断言中止，记一行 abort（有证据、无 ips）
            txt0 = uart_text(d)
            if "Assertion failed" not in txt0:
                continue
            m0 = re.match(r"(.+)-(perf|ver|cap([0-9]+)m|diag-noe1chk2)$", name)
            wl0, mode0 = (m0.group(1), m0.group(2)) if m0 else (name, "?")
            msg = [l for l in txt0.splitlines() if "Assertion failed" in l]
            import re as _re
            ts = _re.findall(r"^\[([0-9]+)\] %Error", txt0, _re.M)
            cyc = int(int(ts[0]) / 10000) if ts else 0   # TB 时钟 10 ns/拍
            rows.append(dict(workload=wl0, mode=mode0, status="abort", cycles=cyc, retired=0, ipc=0,
                             tohost=0, ticks=0, iters=0, ips=0.0, errs=0, elf="", dir=name,
                             rc=(msg[0].split("%Error:")[-1].strip()[:70] if msg else "assertion")))
            continue
        try:
            j = json.load(open(rj))
        except Exception:
            continue
        m = re.match(r"(.+)-(perf|ver|cap([0-9]+)m|diag-noe1chk2)$", name)
        wl, mode = (m.group(1), m.group(2)) if m else (name, "?")
        txt = uart_text(d)
        ticks = grab(txt, wl, "time(ns)")
        iters = grab(txt, wl, "iterations")
        errs = grab(txt, wl, "ERRORS")
        ticks = float(ticks or 0)
        iters = float(iters or 0)
        secs = ticks * PERIOD_NS * 1e-9
        ips = (iters / secs) if secs > 0 and iters > 0 else 0.0
        rows.append(dict(workload=wl, mode=mode, status=j.get("status"), cycles=j.get("cycles") or 0,
                         retired=j.get("retired") or 0, ipc=j.get("ipc") or 0, tohost=j.get("tohost"),
                         ticks=int(ticks), iters=int(iters), ips=ips,
                         errs=int(float(errs)) if errs else 0,
                         elf=j.get("elf_sha256") or "", dir=name,
                         rc=(j.get("reason") or "")))
    rows.sort(key=lambda r: (r["mode"] != "perf", r["workload"]))

    cols = ["workload", "mode", "status", "cycles", "retired", "ipc", "tohost", "ticks", "iters", "ips", "errs", "rc", "dir"]
    with open(os.path.join(HERE, "results.tsv"), "w") as f:
        f.write("\t".join(cols) + "\n")
        for r in rows:
            f.write("\t".join(str(r[c]) for c in cols) + "\n")

    # ---- 官方脚本可吃的日志（只取 perf 档、只取 9 支官方 workload、只取有 ips 的）----
    perf = {r["workload"]: r for r in rows
            if r["mode"] == "perf" and r["status"] == "pass" and r["tohost"] == 1 and r["ips"] > 0}
    log = os.path.join(HERE, "cert-official.log")
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S")
    with open(log, "w") as f:
        f.write("# CoreMark-PRO official-protocol log (QY920HP RTL, Verilator, scoring freq %d Hz)\n" % FREQ_HZ)
        f.write("# generated %s ; source %s\n" % (stamp, LOG_ROOT))
        f.write("# NOTE: -i1 单次采样；中位数取该单次样本（官方要求 3 次），见报告 §9 偏差清单\n")
        uid = 1000000000
        for wl in OFFICIAL:
            r = perf.get(wl)
            if not r:
                continue
            secs = r["ticks"] * PERIOD_NS * 1e-9
            row = "%d MLT %-40s %3d %3d %5d %10.6f %10d %12.4f" % (
                uid, wl, 1, 1, r["errs"], secs, r["iters"], r["ips"])
            # cert_mark.pl 的 --most_recent_error 在每个 median 行后被清空，因此按 workload
            # 交错输出：verification 段 → median 段（顺序与 wcertify 的按 workload 组织一致）
            f.write("#Results for verification run started at %s\n" % stamp)
            f.write(row + "\n")
            f.write("#Median for final result\n")
            f.write(row + "  0   0 median single\n")
            uid += 1

    # 机读摘要（给并表/其它 agent 消费）：官方分不可能时显式 null + 原因
    import math as _m
    perf_ok = {w: r for w, r in ((w, perf.get(w)) for w in OFFICIAL)
               if r and r["errs"] == 0 and r["tohost"] == 1 and r["ips"] > 0}
    summary = {
        "suite": "CoreMark-PRO", "protocol": "official-formula / single-iteration RTL",
        "rtl_commit": os.environ.get("CMP_COMMIT", "af21848fc"),
        "rtl_fingerprint": os.environ.get("CMP_FP", "7dced0a82a050ca04988fd36e98f43f3bc59ee4bed7b9370cd448cb6884ba640"),
        "scoring_freq_hz": FREQ_HZ,
        "official_score": None,
        "official_score_reason": ("only %d/9 workloads produced ips; cert_mark.pl refuses a partial mark" % len(perf_ok)) if len(perf_ok) < 9 else None,
        "partial_mark": (round(1000 * _m.exp(sum(_m.log(r["ips"] * REF[w]) for w, r in perf_ok.items()) / len(perf_ok)), 2) if perf_ok else None),
        "partial_mark_coverage": "%d/9" % len(perf_ok),
        "partial_mark_is_official": False,
        "workloads": [{"workload": r["workload"], "mode": r["mode"], "status": r["status"],
                       "cycles": r["cycles"], "retired": r["retired"], "ipc": r["ipc"],
                       "tohost": r["tohost"], "timed_ticks": r["ticks"], "iterations": r["iters"],
                       "ips_2p5ghz": round(r["ips"], 4), "errors": r["errs"],
                       "elf_sha256": r["elf"], "evidence": r["dir"]} for r in rows],
    }
    json.dump(summary, open(os.path.join(HERE, "cmp-official-summary.json"), "w"), indent=2)

    print("== upstream cert_mark.pl (official protocol; needs all 9) ==")
    p = subprocess.run(["perl", os.path.join(UP, "util/perl/cert_mark.pl"), "-i", log, "-s", "coremarkpro"],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
    tail = p.stdout.split("MARK RESULTS TABLE")
    print(("MARK RESULTS TABLE" + tail[1]) if len(tail) > 1 else p.stdout.strip())
    print(p.stderr.strip()[:800])

    # ---- 局部 mark（覆盖不足 9 支，标 partial）----
    usable = [(wl, r) for wl, r in ((w, perf.get(w)) for w in OFFICIAL) if r and r["errs"] == 0 and r["tohost"] == 1 and r["ips"] > 0]
    if usable:
        import math
        g = math.exp(sum(math.log(r["ips"] * REF[wl]) for wl, r in usable) / len(usable))
        print("\n== PARTIAL mark (non-official; official formula over %d/%d workloads) ==" % (len(usable), len(OFFICIAL)))
        for wl, r in usable:
            print("  %-28s ips=%12.4f  ref=%10.4f  ratio=%8.4f" % (wl, r["ips"], 1 / REF[wl], r["ips"] * REF[wl]))
        print("  PARTIAL score = 1000 * geomean(ratio) = %.2f   [coverage %d/9 -> NOT an EEMBC mark]" % (1000 * g, len(usable)))
    missing = [w for w in OFFICIAL if w not in perf]
    if missing:
        print("\n  missing/unfinished: %s" % ", ".join(missing))
    return 0


def render():
    """把 results.tsv / MANIFEST.txt 注入报告的占位符。"""
    import glob
    man = os.path.join(HERE, "build", "MANIFEST.txt")
    rows = []
    if os.path.exists(man):
        for ln in open(man):
            if ln.startswith("#") or not ln.strip():
                continue
            wl, mode, sha = ln.split()
            rows.append((wl, mode, sha))
    elf_md = ["| workload | mode | ELF sha256 |", "|---|---|---|"]
    for wl, mode, sha in sorted(rows):
        elf_md.append("| `%s` | %s | `%s` |" % (wl, mode, sha))
    elf_md.append("")
    elf_md.append("共 %d 支（9 workload × 2 模式）。`build/MANIFEST.txt` 为机读版。" % len(rows))

    res = []
    tsv = os.path.join(HERE, "results.tsv")
    if os.path.exists(tsv):
        hdr = open(tsv).read().splitlines()
        for ln in hdr[1:]:
            res.append(dict(zip(hdr[0].split("\t"), ln.split("\t"))))
    res_md = ["| workload | 模式 | 判定 | cycles | retired | IPC | tohost | 计时窗口 ticks | iters | **ips@2.5GHz** | ERRORS |",
              "|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|"]
    for r in res:
        note = {"pass": "PASS", "fail": "FAIL"}.get(r["status"], r["status"])
        if str(r["status"]) == "pass" and str(r.get("errs", "0")) not in ("0", ""):
            note = "PASS(CRC-fail, 不计分)"
        if r.get("rc") == "max_cycles":
            note += "(cap)"
        mode_lbl = {"diag-noe1chk2": "diag(noE1chk)"}.get(r["mode"], r["mode"])
        res_md.append("| `%s` | %s | %s | %s | %s | %s | %s | %s | %s | **%s** | %s |"
                      % (r["workload"], mode_lbl, note, r["cycles"], r["retired"], r["ipc"], r["tohost"],
                         r["ticks"], r["iters"], ("%.4f" % float(r["ips"])), r["errs"]))
    res_md.append("")
    res_md.append("ips 由 `iterations / (计时窗口 ticks × 0.4 ns)` 计算（2.5 GHz）；"
                  "cycles/retired/IPC 为整支 ELF（含 init/fini）口径，两者不同属正常。")

    rp = os.environ.get("CMP_REPORT") or os.path.join(ROOT, "reports", "experiment", "cmp-official-20261204.md")
    txt = open(rp).read()
    def put(txt, beg, end, body):
        b, e = beg, end
        if b in txt and e in txt:
            i, j = txt.index(b), txt.index(e)
            return txt[:i] + b + "\n" + body + "\n" + txt[j:]
        return txt

    txt = put(txt, ELF_BEG, ELF_END, "\n".join(elf_md))
    txt = put(txt, RES_BEG, RES_END, "\n".join(res_md))

    # 计分块：上游 cert_mark.pl（9/9 齐全才有数）+ 局部 geomean（partial）
    perf = {r["workload"]: r for r in res if r.get("mode") == "perf" and r.get("status") == "pass"
            and str(r.get("tohost")) == "1" and float(r.get("ips") or 0) > 0}
    up = subprocess.run(["perl", os.path.join(UP, "util/perl/cert_mark.pl"),
                         "-i", os.path.join(HERE, "cert-official.log"), "-s", "coremarkpro"],
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True).stdout
    sc = []
    sc.append("上游 `cert_mark.pl` 对本日志的判定（9/9 齐全才出数）：")
    sc.append("")
    sc.append("```text")
    sc.append(up.strip()[:1400])
    sc.append("```")
    sc.append("")
    usable = [(w, perf[w]) for w in OFFICIAL if w in perf]
    if usable:
        g = math.exp(sum(math.log(float(r["ips"]) * REF[w]) for w, r in usable) / len(usable))
        sc.append("**局部 mark（`partial, non-official`，覆盖 %d/9）**：" % len(usable))
        sc.append("")
        sc.append("| workload | ips@2.5GHz | ref (ips) | ratio = ips/ref |")
        sc.append("|---|---:|---:|---:|")
        for w, r in usable:
            sc.append("| `%s` | %.4f | %.4f | %.4f |" % (w, float(r["ips"]), 1 / REF[w], float(r["ips"]) * REF[w]))
        sc.append("")
        sc.append("`PARTIAL score = 1000 × geomean(ratio) = %.2f`（**不得**当 EEMBC 分引用）" % (1000 * g))
    miss = [w for w in OFFICIAL if w not in perf]
    if miss:
        sc.append("")
        sc.append("未出数（缺结果或未通过）：`%s`" % "`, `".join(miss))
    txt = put(txt, SCORE_BEG, SCORE_END, "\n".join(sc))
    open(rp, "w").write(txt)
    print("[render] wrote %s" % rp)
    return 0


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--render":
        sys.exit(render())
    sys.exit(main())
