#!/usr/bin/env python3
# check_csr_dep.py — 判定 gen_csr_dep.py 定向用例的仿真结果
#
# 为什么不用 tohost 判读：RTL 目前**没有 MMIO 写通路**（LSU 的 `issue_unc_i/
# issue_mmio_i` 在 core_top 里被硬接 0，L2 也没有 NC op），tohost/UART 的写只会
# 留在 L1D，永远不上总线 —— 所以 core harness 看不到 tohost。这个脚本改用
# `+lsu_trace`（store 的实际数据）与 retire trace 做外部判据：
#
#   1) 最后一条退休指令是 pass 自旋（走到 pass 而不是 fail）；
#   2) A/B/C（rdcycle→sd，0/1/2 gap）存下的值：非 0、非 0xffff_ffff_ffff_ffff、
#      且 A ≤ B ≤ C —— rdcycle 递增，读旧值/读 0/读到别的 preg 都不可能满足；
#   3) D（ALU 链，0/1/2 gap）存下的值精确等于 0x123/0x124/0x124/0x125。
#
# 用法:
#   python3 verification/tb/core/selftest/check_csr_dep.py --lsu <dir>/lsu.log --trace <dir>/trace.log
# 退出码：0 = pass；1 = fail（打印具体条目）；2 = 输入错误。
import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_csr_dep as G

LSU_S_RE = re.compile(r"^S pc=([0-9a-f]+) va=([0-9a-f]+) .*?data=([0-9a-f]+)")
TRACE_RE = re.compile(r"^pc=([0-9a-f]+) ")

# 用例布局（与 gen_csr_dep.build_program 的 store 偏移/顺序一致）
SLOTS = {
    "A": (0x00, 0x20),   # (scratch 偏移, store pc 低 32 位里的偏移)
    "B": (0x08, 0x2c),
    "C": (0x10, 0x3c),
    "D1": (0x18, 0x48),
    "D2": (0x20, 0x50),
    "D3": (0x28, 0x58),
    "D4": (0x30, 0x68),
}
D_EXPECT = {"D1": 0x123, "D2": 0x124, "D3": 0x124, "D4": 0x125}


def main():
    ap = argparse.ArgumentParser(description="判定 csr_dep 定向用例")
    ap.add_argument("--lsu", required=True)
    ap.add_argument("--trace", required=True)
    args = ap.parse_args()

    words, _listing, labels = G.build_program()
    pass_spin = G.BASE + 4 * labels["pass_spin"]

    stores = {}
    with open(args.lsu, errors="replace") as f:
        for line in f:
            m = LSU_S_RE.match(line)
            if m:
                stores[int(m.group(2), 16)] = int(m.group(3), 16)

    last_pc = None
    with open(args.trace, errors="replace") as f:
        for line in f:
            m = TRACE_RE.match(line)
            if m:
                last_pc = int(m.group(1), 16)

    errors = 0

    def fail(msg):
        nonlocal errors
        errors += 1
        print("FAIL " + msg)

    if last_pc != pass_spin:
        fail("最后退休 pc=%s，期望 pass 自旋 %016x（走到 fail 分支）"
             % ("%016x" % last_pc if last_pc is not None else "None", pass_spin))

    vals = {}
    for name, (off, _pc) in SLOTS.items():
        pa = G.SCRATCH + off
        if pa not in stores:
            fail("%s: 没有 store 记录（scratch+0x%02x）" % (name, off))
            continue
        vals[name] = stores[pa]

    for name in ("A", "B", "C"):
        if name not in vals:
            continue
        v = vals[name]
        if v == 0:
            fail("%s = 0（CSR 值没有写进 PRF）" % name)
        elif v == 0xFFFF_FFFF_FFFF_FFFF:
            fail("%s = -1（读到消费者的旧架构值）" % name)
    if all(k in vals for k in ("A", "B", "C")) and not (vals["A"] <= vals["B"] <= vals["C"]):
        fail("rdcycle 序列不单调：A=%x B=%x C=%x（%s）"
             % (vals["A"], vals["B"], vals["C"],
                "读到旧值" if max(vals.values()) > 0xFFFF_0000_0000_0000 else "值错位"))

    for name, exp in D_EXPECT.items():
        if name not in vals:
            continue
        if vals[name] != exp:
            fail("%s = %x，期望 %x（ALU 生产者→消费者前递错）" % (name, vals[name], exp))

    if errors:
        print("csr_dep: FAIL（%d 项）" % errors)
        return 1
    print("csr_dep: PASS  A=%x B=%x C=%x D=%x/%x/%x/%x  last_pc=%016x"
          % (vals["A"], vals["B"], vals["C"], vals["D1"], vals["D2"],
             vals["D3"], vals["D4"], last_pc))
    return 0


if __name__ == "__main__":
    sys.exit(main())
