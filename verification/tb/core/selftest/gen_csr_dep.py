#!/usr/bin/env python3
# gen_csr_dep.py — 定向用例：生产者→消费者的值前递/唤醒顺序（I-40）
#
# 目的
#   抓「消费者拿到 ready 早于生产者把值写进 PRF」这一类顺序反演。程序本身自检：
#   pass 写 tohost=1，fail 写 tohost=3。
#
# 用例（M 模式，无栈，纯寄存器；scratch = 0x8000_2000）
#   A. rdcycle → sd（相邻，0 gap）          存 0x00(a1)
#   B. rdcycle → 1 条无关指令 → sd          存 0x08(a1)
#   C. rdcycle → 2 条无关指令 → sd          存 0x10(a1)
#   D. ALU 链 t3→t4→t5，各带 0/1/2 gap 的 sd  存 0x18/0x20/0x28/0x30(a1)
#   校验
#     * A/B/C 存下的值必须落在 [rdcycle_before, rdcycle_after] 区间内：
#       生产者的写回值 ≥ 之前的周期数、≤ 之后的周期数。读到**旧架构值**
#       （测试前故意用 -1 污染同一寄存器）、读到 0 或读到别的 preg 的残留值
#       都会越界 → fail。
#     * D 的四个值必须精确等于 0x123/0x124/0x124/0x125。
#
# 为什么用区间而不是等值：RTL 的 mcycle 是真实周期数，ISS 把它建模成指令数，
# 二者按构造不同（见 verification/tb/core/val_diff.py 的屏蔽口径），能对齐的只有"读到的是
# 本次生产者的结果"这一语义。
#
# 用法:
#   python3 verification/tb/core/selftest/gen_csr_dep.py --out /tmp/csr_dep.elf
#   python3 verification/tb/core/selftest/gen_csr_dep.py --out ... --listing
import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_selftest as G  # 复用指令编码与 ELF64 写出（同一份格式，避免两套）

BASE = G.BASE
TOHOST = G.TOHOST
SCRATCH = G.SCRATCH

X0, RA, SP = 0, 1, 2
T0, T1, T2, T3, T4, T5, T6 = 5, 6, 7, 28, 29, 30, 31
S0, S1 = 8, 9
S2, S3 = 18, 19          # 周期区间下限/上限（fillers 不得占用）
A0, A1, A2, A3 = 10, 11, 12, 13
X18, X19 = 18, 19

OP_LUI = 0x37
OP_AUIPC = 0x17
OP_JAL = 0x6F
OP_BRANCH = 0x63
OP_LOAD = 0x03
OP_STORE = 0x23
OP_IMM = 0x13
OP_OP = 0x33
OP_SYSTEM = 0x73

CSR_CYCLE = 0xC00


def csrrs(rd, csr, rs1=X0):
    """csrrs rd, csr, rs1（rdcycle 就是 csrrs rd, cycle, x0）。"""
    return ((csr & 0xFFF) << 20) | (rs1 << 15) | (0b010 << 12) | (rd << 7) | OP_SYSTEM


class Asm:
    """两遍汇编：先按程序序收集指令，再回填分支/跳转的相对偏移。"""

    def __init__(self):
        self.items = []      # (kind, payload, text)；kind: "raw" | "br" | "jal"
        self.labels = {}

    def label(self, name):
        self.labels[name] = len(self.items)

    def raw(self, word, text):
        self.items.append(("raw", word, text))

    def br(self, f3, rs1, rs2, target, text):
        self.items.append(("br", (f3, rs1, rs2, target), text))

    def jal(self, rd, target, text):
        self.items.append(("jal", (rd, target), text))

    def resolve(self):
        words, listing = [], []
        for i, (kind, payload, text) in enumerate(self.items):
            if kind == "raw":
                w = payload
            elif kind == "br":
                f3, rs1, rs2, target = payload
                w = G.b_type(OP_BRANCH, f3, rs1, rs2, 4 * (self.labels[target] - i))
            else:
                rd, target = payload
                w = G.j_type(OP_JAL, rd, 4 * (self.labels[target] - i))
            words.append(w)
            listing.append((BASE + 4 * i, w, text))
        return words, listing


def build_program():
    a = Asm()

    # ---- 常量 -------------------------------------------------------------
    #   注意不能用 `lui`：RV64 的 LUI 把 imm20 符号扩展到 64 位，`lui a1,0x80002`
    #   得到 0xFFFF_FFFF_8000_2000（负地址），LSU 会把它当成越界访问。用 auipc
    #   从当前 PC 出发（与 gen_selftest 同法），再减出 tohost 基址。
    a.raw(G.u_type(OP_AUIPC, A1, (SCRATCH - BASE) >> 12),
          "auipc a1, 2            # a1 = scratch 0x80002000")
    a.raw(G.u_type(OP_AUIPC, A3, 1),
          "auipc a3, 1            # a3 = 0x80001004（当前 pc + 0x1000）")
    a.raw(G.i_type(OP_IMM, A3, 0b000, A3, -4),
          "addi  a3, a3, -4       # a3 = tohost 0x80001000")
    for r, n in ((T0, "t0"), (T1, "t1"), (T2, "t2")):
        a.raw(G.i_type(OP_IMM, r, 0b000, X0, -1),
              "addi  %s, x0, -1       # 污染：消费者的旧架构值" % n)
    a.raw(csrrs(X18, CSR_CYCLE), "rdcycle s2              # 区间下限")

    # ---- A: rdcycle → sd（0 gap）------------------------------------------
    a.raw(csrrs(T0, CSR_CYCLE), "rdcycle t0              # 生产者 A")
    a.raw(G.s_type(OP_STORE, 0b011, A1, T0, 0x00),
          "sd    t0, 0(a1)         # 消费者 A（0 gap）")

    # ---- B: rdcycle → 1 gap → sd ------------------------------------------
    a.raw(csrrs(T1, CSR_CYCLE), "rdcycle t1              # 生产者 B")
    a.raw(G.i_type(OP_IMM, S0, 0b000, S0, 1), "addi  s0, s0, 1        # filler")
    a.raw(G.s_type(OP_STORE, 0b011, A1, T1, 0x08),
          "sd    t1, 8(a1)         # 消费者 B（1 gap）")

    # ---- C: rdcycle → 2 gap → sd ------------------------------------------
    a.raw(csrrs(T2, CSR_CYCLE), "rdcycle t2              # 生产者 C")
    a.raw(G.i_type(OP_IMM, S0, 0b000, S0, 1), "addi  s0, s0, 1        # filler")
    a.raw(G.i_type(OP_IMM, S1, 0b000, S1, 1), "addi  s1, s1, 1        # filler")
    a.raw(G.s_type(OP_STORE, 0b011, A1, T2, 0x10),
          "sd    t2, 16(a1)        # 消费者 C（2 gap）")
    a.raw(csrrs(X19, CSR_CYCLE), "rdcycle s3              # 区间上限")

    # ---- D: ALU 生产者链，0/1/2 gap 的消费者 -------------------------------
    a.raw(G.i_type(OP_IMM, T3, 0b000, X0, 0x123), "addi  t3, x0, 0x123")
    a.raw(G.s_type(OP_STORE, 0b011, A1, T3, 0x18),
          "sd    t3, 24(a1)        # 消费者 D1（0 gap）")
    a.raw(G.i_type(OP_IMM, T4, 0b000, T3, 1), "addi  t4, t3, 1        # t4 = 0x124")
    a.raw(G.s_type(OP_STORE, 0b011, A1, T4, 0x20),
          "sd    t4, 32(a1)        # 消费者 D2（0 gap）")
    a.raw(G.i_type(OP_IMM, S0, 0b000, S0, 1), "addi  s0, s0, 1        # filler")
    a.raw(G.s_type(OP_STORE, 0b011, A1, T4, 0x28),
          "sd    t4, 40(a1)        # 消费者 D3（1 gap）")
    a.raw(G.i_type(OP_IMM, T5, 0b000, T4, 1), "addi  t5, t4, 1        # t5 = 0x125")
    a.raw(G.i_type(OP_IMM, S0, 0b000, S0, 1), "addi  s0, s0, 1        # filler")
    a.raw(G.i_type(OP_IMM, S0, 0b000, S0, 1), "addi  s0, s0, 1        # filler")
    a.raw(G.s_type(OP_STORE, 0b011, A1, T5, 0x30),
          "sd    t5, 48(a1)        # 消费者 D4（2 gap）")

    # ---- 校验 A/B/C：值必须落在 [s2, s3] ----------------------------------
    for off, name in ((0x00, "A"), (0x08, "B"), (0x10, "C")):
        a.raw(G.i_type(OP_LOAD, A0, 0b011, A1, off), "ld    a0, %d(a1)        # 校验 %s" % (off, name))
        a.raw(G.i_type(OP_IMM, A2, 0b000, X0, -1),
              "addi  a2, x0, -1       # 旧值哨兵")
        a.br(0b000, A0, A2, "fail", "beq   a0, a2, fail      # 读到旧架构值")
        a.br(0b000, A0, X0, "fail", "beq   a0, x0, fail      # 读到 0（CSR 值没写进 PRF）")
        a.br(0b110, A0, X18, "fail", "bltu  a0, s2, fail      # 早于下限")
        a.br(0b110, X19, A0, "fail", "bltu  s3, a0, fail      # 晚于上限")

    # ---- 校验 D：精确值 ---------------------------------------------------
    for off, val in ((0x18, 0x123), (0x20, 0x124), (0x28, 0x124), (0x30, 0x125)):
        a.raw(G.i_type(OP_LOAD, A0, 0b011, A1, off), "ld    a0, %d(a1)        # 校验 D@0x%02x" % (off, off))
        a.raw(G.i_type(OP_IMM, A2, 0b000, X0, val), "addi  a2, x0, 0x%03x" % val)
        a.br(0b001, A0, A2, "fail", "bne   a0, a2, fail")

    a.jal(X0, "pass", "jal   x0, pass")
    a.label("fail")
    a.raw(G.i_type(OP_IMM, A0, 0b000, X0, 3), "addi  a0, x0, 3        # fail: tohost = 3")
    a.raw(G.s_type(OP_STORE, 0b011, A3, A0, 0), "sd    a0, 0(a3)")
    a.label("fail_spin")
    a.jal(X0, "fail_spin", "jal   x0, .              # 自旋")
    a.label("pass")
    a.raw(G.i_type(OP_IMM, A0, 0b000, X0, 1), "addi  a0, x0, 1        # pass: tohost = 1")
    a.raw(G.s_type(OP_STORE, 0b011, A3, A0, 0), "sd    a0, 0(a3)")
    a.label("pass_spin")
    a.jal(X0, "pass_spin", "jal   x0, .              # 自旋")

    words, listing = a.resolve()
    return words, listing, a.labels


def main():
    ap = argparse.ArgumentParser(description="生成生产者→消费者顺序定向 ELF（I-40）")
    ap.add_argument("--out", required=True)
    ap.add_argument("--listing", action="store_true")
    args = ap.parse_args()

    words, listing, labels = build_program()
    if args.listing:
        for pc, w, txt in listing:
            print("  %08x: %08x    %s" % (pc, w, txt))
    blob = G.build_elf(words, pass_idx=labels["pass"], fail_idx=labels["fail"])
    with open(args.out, "wb") as f:
        f.write(blob)
    print("csr_dep ELF: %s (%d bytes, %d instructions, entry=0x%08x, tohost=0x%08x)"
          % (args.out, len(blob), len(words), BASE, TOHOST))
    return 0


if __name__ == "__main__":
    sys.exit(main())
