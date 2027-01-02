#!/usr/bin/env python3
# =============================================================================
# m2_ill_load —— 「非法指令」定向用例：非法编码不得带 LSU 形状
#
# 三条 trap（同一个 handler，靠 mcause/mtval 区分）：
#   ① 0x00057083  整数 LOAD + 非法 funct3=111，地址 0x8000_0003（非对齐）
#                 ⇒ 期望 mcause=2（非法指令）/ mtval=0x00057083
#                   —— 非法指令例外**优先于** load 对齐例外（cause 4）
#   ② 0x3815202F  AMO + 未定义的 funct5=00111 ⇒ 期望 mcause=2 / mtval=0x3815202f
#   ③ 对照组       mxstatus.MM=0 下的**合法**非对齐 `ld` ⇒ 期望 mcause=4
#                   —— 排除「一律报 2」的退化实现
#
# 另外断言：handler 只进 3 次；x1 保持 0x55（非法 load 不得写回）；
#           mepc#1 = 第一条非法指令地址。
#
# 注：opcode 0x07/0x27 在本核里是**向量**访存编码（`openpif_is_vec_insn` 把 funct3∉{1,2,3}
#     判给 VU），不走标量 LSU，故不选它们做标量非法编码的样例。
#
# 汇编器见 ../common/mini_asm.py（远端节点 无 riscv 工具链）。
# @spec-ref: plan/missue_p2_map.md §5.3.13
# =============================================================================
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "common"))
from mini_asm import Asm, BASE, SIG_BASE, TOHOST, write_elf, write_hex  # noqa: E402


def build():
    a = Asm()

    a.label("_start")
    # mtvec = trap_handler：用 PC 相对的 la（auipc+addi）——
    # 若用 lui 装 0x8000_0000，RV64 的 lui 会**符号扩展**成 0xFFFF_FFFF_8000_xxxx，
    # 取指就会跑到镜像外（ISS/仿真都表现为「跳到 mtvec 后取到 0」的死循环）。
    a.la("t0", "trap_handler")
    a.csrw("mtvec", "t0")
    a.la_abs("tp", SIG_BASE)            # 必须零扩展（`li 0x80002000` 会被 lui 符号扩展）
    a.li("ra", 0x55)                    # x1：非法 load 的目的寄存器，必须保持 0x55
    a.li("s10", 0)                      # trap handler 进入计数
    a.auipc("a0", 0)                    # a0 = pc（零扩展 0x8000_0000）
    a.addi("a0", "a0", 3)               # → 0x8000_0003：非对齐但落在 RAM 内

    # ── trap 1：整数 LOAD 的非法 funct3=111 ────────────────────────────────
    a.label("ill1")
    a.word(0x0005_7083)                 # OPCODE_LOAD, f3=111, rd=x1, rs1=a0, imm=0
    a.mv("s0", "t5")                    # mcause
    a.mv("s1", "t4")                    # mtval
    a.mv("s8", "t6")                    # mepc#1

    # ── trap 2：AMO 未定义的 funct5=00111 ──────────────────────────────────
    a.label("ill2")
    a.word(0x3815_202F)                 # OPCODE_AMO, funct5=00111, f3=010(.W)
    a.mv("s2", "t5")
    a.mv("s3", "t4")

    # ── trap 3（对照）：MM=0 的**合法**非对齐 load ⇒ cause 4 ────────────────
    a.li("t2", 0x8000)                  # mxstatus.MM = bit15
    a.csrc("mxstatus", "t2")
    a.ld("a2", 0, "a0")                 # ld a2, 0(a0)，a0 = 0x8000_0003 非对齐
    a.csrs("mxstatus", "t2")
    a.mv("a3", "t5")                    # mcause（期望 4）
    a.mv("a4", "t4")                    # mtval（期望 0x8000_0003）

    # ── signature：16 × 32 bit ──────────────────────────────────────────────
    a.sd("s0", 0, "tp")                 #  0 mcause#1 = 2（非法整数 load）
    a.sd("s1", 8, "tp")                 #  1 mtval#1  = 0x00057083
    a.sd("s2", 16, "tp")                #  2 mcause#2 = 2（非法 AMO）
    a.sd("s3", 24, "tp")                #  3 mtval#2  = 0x3815202f
    a.sd("a3", 32, "tp")                #  4 mcause#3 = 4（对照组：合法非对齐 load）
    a.sd("a4", 40, "tp")                #  5 mtval#3  = auipc 地址+3
    a.sd("s10", 48, "tp")               #  6 handler 进入次数 = 3
    a.sd("ra", 56, "tp")                #  7 x1 = 0x55（非法 load 不得写回）
    a.sd("s8", 64, "tp")                #  8 mepc#1（第一条非法指令地址）
    a.sd("zero", 72, "tp")              #  9 保留 0
    a.sd("zero", 80, "tp")              # 10 保留 0
    a.sd("zero", 88, "tp")              # 11 保留 0
    a.sd("zero", 96, "tp")              # 12 保留 0
    a.sd("zero", 104, "tp")             # 13 保留 0
    a.sd("zero", 112, "tp")             # 14 保留 0
    a.sd("zero", 120, "tp")             # 15 保留 0

    a.label("pass")
    a.la_abs("t0", TOHOST)
    a.li("t1", 1)
    a.sd("t1", 0, "t0")
    a.label("halt")
    a.jal("zero", "halt")

    # ── trap handler：记现场 → mepc+4 → mret（M1 定向用例约定，不保存 GPR）──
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
    hexp = os.path.join(HERE, "m2_ill_load.hex")
    elfp = os.path.join(HERE, "m2_ill_load.elf")
    write_hex(words, hexp)
    write_elf(words, elfp)
    for k in sorted(labels):
        print("  %-14s 0x%08x" % (k, labels[k]))
    print("words: %d (%d B)" % (len(words), 4 * len(words)))
    print("wrote %s" % hexp)
    print("wrote %s" % elfp)


if __name__ == "__main__":
    main()
