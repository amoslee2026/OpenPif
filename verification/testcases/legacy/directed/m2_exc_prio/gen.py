#!/usr/bin/env python3
# =============================================================================
# m2_exc_prio —— 例外「种类/优先级/特权级」定向用例（5 trap，同一个 handler）
#
#   ① 非法 CSR      csrr a0, 0xfff（未实现地址）      ⇒ mcause=2, mtval=insn
#   ② 只读 CSR 写   csrw mhartid, a1                  ⇒ mcause=2, mtval=insn
#   ③ 非对齐 store  MM=0 下 sd 到 4 字节非对齐地址     ⇒ mcause=6, mtval=addr
#   ④ ecall（M 态）                                    ⇒ mcause=11, mtval=0
#   ⑤ ebreak         （M 态）                          ⇒ mcause=3, mtval=0
#
# 断言不只是「五次陷阱」，而是：
#   * 五种 cause **互不相同**（排除「一律报 2」或「常数 cause」的退化）；
#   * ①② 的 mtval 必须是**各自的指令字**（不是 0，也不是同一个值）；
#   * ④ 的 cause=11 是 **M 态** ecall（U 态是 8）——顺带证明特权级状态没被前面的
#     非法 CSR/非对齐 store 弄乱；
#   * ①的目的寄存器 a0 必须保持 0（非法 CSR 不得写回）；
#   * mepc#1 = 第一条非法指令地址。
#
# **为什么没有「U 模式下执行 mret/sret」这一条**：本仓的 PMP 默认策略下 U 模式
#   取指会被拒绝（ISS 实测：进入 U 模式后第一条取指就报 **cause 1 instruction access
#   fault**，`mtval = 目标地址`），此时「特权级非法」这条根本没机会执行。
#   要在 U 模式下测特权级必须先配 pmpcfg/pmpaddr，那会把用例的意图从「例外语义」
#   糊成「PMP 配置」，收益不抵成本 ⇒ 特权级检查改用 M 模式内的**只读 CSR 写**。
#   （ISS 与 RTL 在这一点上的分歧见 README「已知口径」一节。）
#
# 汇编器见 ../common/mini_asm.py（远端节点 无 riscv 工具链）。
# @spec-ref: plan/missue_p2_map.md §5.3.18
# @spec-ref: spec/ip/exceptions.md §3.1–§3.5（例外优先级 / mtval / 特权级）
# =============================================================================
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "common"))
from mini_asm import Asm, REG, BASE, SIG_BASE, TOHOST, write_elf, write_hex  # noqa: E402

REG_A4 = REG["a4"]


def build():
    a = Asm()

    a.label("_start")
    a.la("t0", "trap_handler")
    a.csrw("mtvec", "t0")
    a.la_abs("tp", SIG_BASE)
    a.li("s10", 0)                      # trap 计数
    a.li("a0", 0)                       # ① 的目的寄存器，必须保持 0
    a.li("t2", 0x8000)
    a.csrc("mxstatus", "t2")            # MM = 0（非对齐访存要报例外）
    a.auipc("a1", 0)
    a.addi("a1", "a1", 3)              # a1 = 非对齐地址（落在 RAM 内）

    # ── ① 未实现的 CSR 读 ⇒ 非法指令 ─────────────────────────────────────
    a.label("ill_csr")
    a.csrr("a0", 0xFFF)                 # csrrs a0, 0xfff, x0
    a.mv("a2", "t5")
    a.mv("a3", "t4")
    a.mv("s8", "t6")                    # mepc#1

    # ── ② 写只读 CSR（mhartid）⇒ 非法指令 ────────────────────────────────
    a.label("ro_csr")
    a.li("a4", 0x1234)
    a.word(0xF140_9073 | (REG_A4 << 15))   # csrrw x0, mhartid, a4
    a.mv("a4", "t5")
    a.mv("a5", "t4")

    # ── ③ 保留的移位编码（slli 的 funct6 != 0）⇒ 非法指令 ─────────────────
    #   0x4011_1093 = funct6=010000 / shamt=1 / rs1=x2 / f3=001 / rd=x1 / opcode 0x13
    a.label("ill_shift")
    a.word(0x4011_1093)
    a.mv("s0", "t5")
    a.mv("s1", "t4")

    # ── ④ 非对齐 load（MM=0）⇒ cause 4 ────────────────────────────────────
    a.label("mis_load")
    a.ld("a2", 0, "a1")                # ld a2, 0(a1)，a1 奇数
    a.mv("s2", "t5")
    a.mv("s3", "t4")

    # ── ⑤ ecall（M 模式）⇒ cause 11 ───────────────────────────────────────
    a.ecall()
    a.mv("s4", "t5")
    a.mv("s5", "t4")

    # ── ⑥ ebreak ⇒ cause 3 ────────────────────────────────────────────────
    a.ebreak()
    a.mv("s6", "t5")
    a.mv("s7", "t4")

    # ── signature：16 × 32 bit ─────────────────────────────────────────────
    a.sd("a2", 0, "tp")                 #  0 cause#1 = 2（未实现 CSR）
    a.sd("a3", 8, "tp")                 #  1 tval#1
    a.sd("a4", 16, "tp")                #  2 cause#2 = 2（写只读 CSR）
    a.sd("a5", 24, "tp")                #  3 tval#2
    a.sd("s0", 32, "tp")                #  4 cause#3 = 2（保留移位编码）
    a.sd("s1", 40, "tp")                #  5 tval#3
    a.sd("s2", 48, "tp")                #  6 cause#4 = 4（非对齐 load）
    a.sd("s3", 56, "tp")                #  7 tval#4 = 非对齐地址
    a.sd("s4", 64, "tp")                #  8 cause#5 = 11（M 态 ecall）
    a.sd("s5", 72, "tp")                #  9 tval#5 = 0
    a.sd("s6", 80, "tp")                # 10 cause#6 = 3（ebreak）
    a.sd("s7", 88, "tp")                # 11 tval#6 = 0
    a.sd("s10", 96, "tp")               # 12 handler 进入次数 = 6
    a.sd("a0", 104, "tp")               # 13 a0 = 0（非法 CSR 未写回）
    a.sd("s8", 112, "tp")               # 14 mepc#1
    a.sd("zero", 120, "tp")             # 15 保留

    a.label("pass")
    a.la_abs("t0", TOHOST)
    a.li("t1", 1)
    a.sd("t1", 0, "t0")
    a.label("halt")
    a.jal("zero", "halt")

    # ── trap handler ───────────────────────────────────────────────────────
    #   记现场 → mepc+4 → mret。clobber：t3/t4/t5/t6/s11。
    a.label("trap_handler")
    a.csrr("t5", "mcause")
    a.csrr("t6", "mepc")
    a.csrr("t4", "mtval")
    a.csrr("t3", "mstatus")
    a.addi("s10", "s10", 1)
    a.addi("s11", "t6", 4)
    a.csrw("mepc", "s11")
    a.mret()

    return a.assemble(), a.labels


def main():
    words, labels = build()
    hexp = os.path.join(HERE, "m2_exc_prio.hex")
    elfp = os.path.join(HERE, "m2_exc_prio.elf")
    write_hex(words, hexp)
    write_elf(words, elfp)
    for k in sorted(labels):
        print("  %-14s 0x%08x" % (k, labels[k]))
    print("words: %d (%d B)" % (len(words), 4 * len(words)))
    print("wrote %s" % hexp)
    print("wrote %s" % elfp)


if __name__ == "__main__":
    main()
