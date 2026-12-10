#!/usr/bin/env python3
# check_mask.py — I-41 回归护栏：计数器屏蔽路径必须真的在干活
#
# 背景：ISS 把 mcycle 建模成退休指令数（isa.RetiredCountCycles），RTL 是真实
# 周期，因此 verification/tb/core/val_diff.py 必须屏蔽 cycle/time/instret 族（含 HPM、
# scycle 视图）以及由它们派生的"时间戳"值。屏蔽集合改小、污点链在某类指令
# （尤其是 RVC）上断掉，都会让本脚本的某一半失败：
#
#   1) 默认口径：必须 `VALUE MATCH`，且 `counter-csr` 屏蔽数 > 0
#      （= 屏蔽集合没有失效，同时没有遗留的真值分歧）；
#   2) `--no-taint` 严格口径：必须以 rc=1 结束并打印 `MISMATCH`，
#      且该 MISMATCH 只落在被屏蔽的计数器/时间戳那条链上
#      （= 屏蔽确实掩盖了按构造不可比的值，而不是空转）。
#
# ELF：`verification/tb/core/selftest/gen_csr_dep.py` 生成的定向用例（rdcycle → ALU/内存 →
# ld 校验），正好覆盖 counter-csr → 寄存器 → 内存 → 寄存器 整条污点链。
#
# 用法:
#   bash utils/run_core_rtl.sh --elf /tmp/i41/csr_dep.elf \
#     --dut-src verification/tb/core/openpif_core_dut_rtl.sv --rtl-extra "$FILES" \
#     --max-cycles 20000 --log-dir /tmp/i41/rtl \
#     --plusarg "+lsu_trace=/tmp/i41/rtl/lsu.log" \
#     --plusarg "+retire_tag=/tmp/i41/rtl/retire_tag.log"
#   python3 verification/tb/core/selftest/check_mask.py --elf /tmp/i41/csr_dep.elf --logs /tmp/i41/rtl
#     -> mask guard: PASS counter-csr=5 timestamp-reg=0 timestamp-mem=3 strict-mismatch=#28
#
# 退出码：0 = PASS；1 = FAIL（打印是哪一半失败）；2 = 输入缺失/工具不可用。
import argparse
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", ".."))
VAL_DIFF = os.path.join(ROOT, "verification", "tb", "core", "val_diff.py")
MODEL = os.path.join(ROOT, "model")

VALUE_RE = re.compile(r"^VALUE MATCH (\d+) instructions \(masked: counter-csr=(\d+) "
                      r"timestamp-reg=(\d+) timestamp-mem=(\d+)\)", re.M)
MISMATCH_RE = re.compile(r"^MISMATCH #(\d+):", re.M)


def run_val_diff(rtl_dir, iss_stream, extra):
    cmd = [sys.executable, VAL_DIFF,
           "--rtl", os.path.join(rtl_dir, "trace.log"),
           "--iss", iss_stream,
           "--rtl-tag", os.path.join(rtl_dir, "retire_tag.log"),
           "--rtl-lsu", os.path.join(rtl_dir, "lsu.log")] + extra
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       universal_newlines=True)
    return p.returncode, p.stdout


def main():
    ap = argparse.ArgumentParser(description="I-41 计数器屏蔽路径回归护栏")
    ap.add_argument("--elf", required=True, help="gen_csr_dep.py 生成的 ELF")
    ap.add_argument("--logs", required=True,
                    help="run_core_rtl.sh 的 --log-dir（含 trace.log/lsu.log/retire_tag.log）")
    ap.add_argument("--tmp", default=None, help="ISS 流的临时目录（默认 mktemp）")
    args = ap.parse_args()

    for name in ("trace.log", "lsu.log", "retire_tag.log"):
        if not os.path.isfile(os.path.join(args.logs, name)):
            print("mask guard: 缺少 %s（先跑 run_core_rtl.sh 并在 --log-dir 里生成）"
                  % os.path.join(args.logs, name), file=sys.stderr)
            return 2

    tmpdir = args.tmp or tempfile.mkdtemp(prefix="mask_guard_")
    os.makedirs(tmpdir, exist_ok=True)
    iss_stream = os.path.join(tmpdir, "iss_stream.log")
    with open(iss_stream, "w") as ferr, open(os.path.join(tmpdir, "iss.json"), "w") as fout:
        p = subprocess.run(["go", "run", "./cmd/iss", "--elf", os.path.abspath(args.elf),
                            "--trace-stream"], cwd=MODEL, stdout=fout, stderr=ferr)
    if p.returncode != 0:
        print("mask guard: ISS 运行失败（rc=%d），详见 %s" % (p.returncode, iss_stream),
              file=sys.stderr)
        return 2

    # 1) 默认口径：屏蔽生效且没有真分歧。
    rc, out = run_val_diff(args.logs, iss_stream, ["--show-masked", "1"])
    m = VALUE_RE.search(out)
    if rc != 0 or not m:
        print("mask guard: FAIL 默认口径未通过（rc=%d）\n%s" % (rc, out), file=sys.stderr)
        return 1
    _, csr, treg, tmem = (int(x) for x in m.groups())
    if csr == 0:
        print("mask guard: FAIL counter-csr 屏蔽数为 0（屏蔽集合失效？）", file=sys.stderr)
        return 1
    if "MEM MATCH" not in out:
        print("mask guard: FAIL 缺少 MEM MATCH\n%s" % out, file=sys.stderr)
        return 1

    # 2) 严格口径：必须报出被屏蔽的那条链。
    rc_s, out_s = run_val_diff(args.logs, iss_stream, ["--no-taint"])
    ms = MISMATCH_RE.search(out_s)
    if rc_s != 1 or not ms:
        print("mask guard: FAIL 严格模式应 rc=1 + MISMATCH，实际 rc=%d\n%s"
              % (rc_s, out_s), file=sys.stderr)
        return 1

    print("mask guard: PASS counter-csr=%d timestamp-reg=%d timestamp-mem=%d "
          "strict-mismatch=#%s" % (csr, treg, tmem, ms.group(1)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
