#!/usr/bin/env python3
# =============================================================================
# m2_trap_nest —— trap 嵌套 / 重入 / 三特权级 ecall / mie-mip 保持 定向用例
#
#   ① trap 嵌套：M 态非法 CSR（cause 2）进 handler，handler 先**把一级现场存内存**，
#      然后在 handler 内主动执行 ebreak（cause 3）⇒ 二级 trap 覆盖 CSR。
#      判据不是「CSR 没被覆盖」（ISA 只有一套 mepc/mcause/mtval，覆盖是**正确**行为），
#      而是：软件保存的一级/二级 (cause, mtval, mepc) 逐项正确，且两级入口的
#      mstatus.MPIE 不同（一级=1 表示进入前 MIE=1；二级=0 表示进入时 MIE 已被一级清 0）。
#   ② mret 回到**会立刻再 trap 的指令**（mepc 指回同一条）：handler 不修 mepc 直接 mret，
#      同一条指令被重放 3 次；第 3 次 handler 把 mepc 改到 retrap_done ⇒ 有界退出。
#      判据：handler 进入次数 = 3（不是死循环、不是一次就过），且每次保存的 mepc 相同。
#   ③ S 态 ecall（cause 9）/ U 态 ecall（cause 8）/ M 态 ecall（cause 11）三个 cause 互不相同。
#   ④ 整个过程中 mie / mip 不被 trap 入口/出口改动（xor diff = 0）。
#
# 为什么 ② 需要分支：本目录的汇编器（下方 A 类）自带 bne/and/xor/or/slli，
# 因为 `../common/mini_asm.py` 是主 session 单一写者（只读），缺少分支编码。
# 只用 common 的 enc_i/enc_s/enc_u/li_parts/REG/CSR 等纯函数，不改 common。
#
# 踩过的口径（详见 README）：
#   * mstatus.MPP 的写入是 WARL：必须 csrc 清 0x1800 再 csrs 目标值，不能直接 csrw 拼接。
#   * mret 一次后 MPP 被写成 U(0)、MPIE 置 1 ⇒ 「末次 mstatus」与入口 mstatus 不同，
#     必须用**进入 trap 时捕获**的值做嵌套语义的断言。
#   * 进 S/U 前必须配 pmpcfg0/pmpaddr（entry1 = TOR|RWX），否则 ISS 侧 U 态取指先撞 cause 1。
#
# @spec-ref: spec/ip/exceptions.md §3.1–§3.5（trap 入口 mstatus 搬移 / mret 语义）
# @spec-ref: R3S1 §3.1.6.1 mstatus.MPIE/MPP、§3.1.6.4 mret、A-37
# =============================================================================
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "common"))
from mini_asm import (  # noqa: E402
    REG, BASE, SIG_BASE, TOHOST, enc_i, enc_s, enc_u, li_parts, write_elf, write_hex,
)

# ── CSR 号 ───────────────────────────────────────────────────────────────────
MSTATUS = 0x300
MIE = 0x304
MTVEC = 0x305
MEPC = 0x341
MCAUSE = 0x342
MTVAL = 0x343
MIP = 0x344
PMPCFG0 = 0x3A0
PMPADDR0 = 0x3B0
PMPADDR1 = 0x3B1

# ── 数据槽（tp = 0x8000_0800，与代码/signature 都不重叠）────────────────────
D_FLAG = 0          # 0 = 一级未进过，1 = 已在一级内（用于识别二级 trap）
D_P_CAUSE = 8       # 一级 cause
D_P_TVAL = 16       # 一级 mtval
D_P_EPC = 24        # 一级 mepc
D_P_STAT = 32       # 一级 mstatus（只保留 MPIE|MPP 位）
D_S_CAUSE = 40      # 二级 cause
D_S_TVAL = 48       # 二级 mtval
D_S_EPC = 56        # 二级 mepc
D_S_STAT = 64       # 二级 mstatus（MPIE|MPP 位）
D_RT_EPC = 72       # 重入 trap 的 mepc（每次进入都相同）
D_RT_CAUSE = 80     # 重入 trap 的 cause
D_S_ECALL = 88      # S 态 ecall cause
D_U_ECALL = 96      # U 态 ecall cause
D_M_ECALL = 104     # M 态 ecall cause
D_MIE = 112         # mie 基线
D_MIP = 120         # mip 基线
D_LAST_STAT = 128   # 全部 trap 结束后的 mstatus（MPIE|MPP 位）
D_P_STAT_FULL = 136  # 一级入口完整 mstatus（只用于恢复，不写入 signature）

STAT_MASK = 0x1880  # mstatus.MPP(12:11) | MPIE(7)
ILL_CSR = 0xFFF02073  # csrrs x0, 0xfff, x0 ⇒ 非法 CSR ⇒ cause 2, mtval = 本指令字


def enc_r(f7, f3, rd, rs1, rs2):
    return ((f7 & 0x7F) << 25) | (REG[rs2] << 20) | (REG[rs1] << 15) \
        | (f3 << 12) | (REG[rd] << 7) | 0x33


def enc_b(f3, rs1, rs2, imm):
    """B 型：13 位有符号偏移。"""
    imm &= 0x1FFF
    return (((imm >> 12) & 1) << 31) | (((imm >> 5) & 0x3F) << 25) \
        | (REG[rs2] << 20) | (REG[rs1] << 15) | (f3 << 12) \
        | (((imm >> 1) & 0xF) << 8) | (((imm >> 11) & 1) << 7) | 0x63


class A:
    """两遍汇编（仅本用例需要的子集 + 分支）。

    common 的 mini_asm 没有分支，本类补上 bne/and/or/xor/slli；
    li/la 的展开宽度与 mini_asm 一致（li 1~2 条，la 2 条）。
    """

    def __init__(self):
        self.items = []
        self.labels = {}

    # ── 布局无关的原语 ────────────────────────────────────────────────────
    def label(self, name):
        self.items.append(("label", name))

    def word(self, w):
        self.items.append(("w", w & 0xFFFF_FFFF))

    def li(self, rd, imm):
        self.items.append(("li", (rd, imm)))

    def la(self, rd, label):
        self.items.append(("la", (rd, label)))

    def la_abs(self, rd, addr):
        """绝对地址（零扩展）：auipc 相对本指令取差，不能用 li/lui（lui 会符号扩展）。"""
        self.items.append(("la_abs", (rd, addr)))

    def addi(self, rd, rs1, imm):
        self.word(enc_i(0x13, 0, rd, rs1, imm))

    def ld(self, rd, off, rs1):
        self.word(enc_i(0x03, 3, rd, rs1, off))

    def sd(self, rs2, off, rs1):
        self.word(enc_s(0x23, 3, rs1, rs2, off))

    def and_(self, rd, rs1, rs2):
        self.word(enc_r(0x00, 7, rd, rs1, rs2))

    def or_(self, rd, rs1, rs2):
        self.word(enc_r(0x00, 6, rd, rs1, rs2))

    def xor_(self, rd, rs1, rs2):
        self.word(enc_r(0x00, 4, rd, rs1, rs2))

    def slli(self, rd, rs1, sh):
        self.word(enc_i(0x13, 1, rd, rs1, sh & 0x3F))

    def _csr(self, f3, rd, csr, rs1):
        self.word(enc_i(0x73, f3, rd, rs1, csr & 0xFFF))

    def csrw(self, csr, rs):
        self._csr(1, "zero", csr, rs)

    def csrr(self, rd, csr):
        self._csr(2, rd, csr, "zero")

    def csrs(self, csr, rs):
        self._csr(2, "zero", csr, rs)

    def csrc(self, csr, rs):
        self._csr(3, "zero", csr, rs)

    def bne(self, rs1, rs2, label):
        self.items.append(("b", (1, rs1, rs2, label)))

    def ecall(self):
        self.word(0x0000_0073)

    def mret(self):
        self.word(0x3020_0073)

    def jal(self, rd, label):
        self.items.append(("j", (rd, label)))

    # ── 两遍 ──────────────────────────────────────────────────────────────
    @staticmethod
    def _size(kind, payload):
        if kind == "label":
            return 0
        if kind == "li":
            hi, _ = li_parts(payload[1])
            return 8 if hi else 4
        if kind in ("la", "la_abs"):
            return 8
        return 4

    def assemble(self):
        addr = BASE
        for kind, payload in self.items:
            if kind == "label":
                self.labels[payload] = addr
            addr += self._size(kind, payload)

        out = []
        for kind, payload in self.items:
            if kind == "label":
                continue
            here = BASE + 4 * len(out)
            if kind == "w":
                out.append(payload)
            elif kind == "li":
                rd, imm = payload
                hi, lo = li_parts(imm)
                if hi:
                    out.append(enc_u(0x37, rd, hi))
                    out.append(enc_i(0x13, 0, rd, rd, lo))
                else:
                    out.append(enc_i(0x13, 0, rd, "zero", lo))
            elif kind in ("la", "la_abs"):
                rd, tgt = payload
                delta = (self.labels[tgt] if kind == "la" else tgt) - here
                hi = ((delta + 0x800) >> 12) & 0xFFFFF
                lo = delta - (hi << 12)
                out.append(enc_u(0x17, rd, hi))
                out.append(enc_i(0x13, 0, rd, rd, lo))
            elif kind == "b":
                f3, rs1, rs2, tgt = payload
                out.append(enc_b(f3, rs1, rs2, self.labels[tgt] - here))
            elif kind == "j":
                rd, tgt = payload
                delta = self.labels[tgt] - here
                delta &= 0x1F_FFFF
                out.append((((delta >> 20) & 1) << 31) | (((delta >> 1) & 0x3FF) << 21)
                           | (((delta >> 11) & 1) << 20) | (((delta >> 12) & 0xFF) << 12)
                           | (REG[rd] << 7) | 0x6F)
            else:
                raise AssertionError(kind)
        return out


def build():
    a = A()

    # ── 初始化 ────────────────────────────────────────────────────────────
    a.label("_start")
    a.la_abs("tp", 0x8000_0800)          # 数据区（li/lui 会符号扩展成 0xFFFF_FFFF_…）
    a.la_abs("s9", SIG_BASE)             # signature 基址
    a.li("s10", 0)                       # trap 总进入次数
    a.li("s11", 0)                       # 重入 trap 次数
    a.sd("zero", D_FLAG, "tp")           # 标志位显式清零（RTL 上电 RAM 内容不确定）
    a.la("t0", "h_nest")
    a.csrw(MTVEC, "t0")                  # mtvec.MODE=0（直接模式）

    # PMP：entry1 = TOR 区间 [0, pmpaddr1<<2) RWX。进 S/U 前必须有匹配表项，
    # 否则 U 态取指会先撞 cause 1（m2_exc_prio 实测口径）。
    a.li("t0", 0)
    a.csrw(PMPADDR0, "t0")
    a.li("t0", 0x3FFF_FFFF)
    a.csrw(PMPADDR1, "t0")
    a.li("t0", 0xF00)                    # entry0=OFF，entry1=TOR|RWX
    a.csrw(PMPCFG0, "t0")

    # mie/mip 基线（只使能 MSIE，mip 应恒 0；两处读取都发生在 MIE=1 之前/之后同一状态）
    a.li("t0", 8)
    a.csrw(MIE, "t0")
    a.csrr("t1", MIE)
    a.sd("t1", D_MIE, "tp")
    a.csrr("t1", MIP)
    a.sd("t1", D_MIP, "tp")
    a.li("t0", 8)                        # mstatus.MIE = 1（一级 trap 的 MPIE 必须是 1）
    a.csrs(MSTATUS, "t0")

    # ── ① 嵌套：一级 trap ─────────────────────────────────────────────────
    a.label("nest1")
    a.word(ILL_CSR)                      # cause 2, mtval = ILL_CSR
    # 一级 mret 回到这里继续

    # ── ② 重入：mret 回到会立刻再 trap 的同一条指令 ───────────────────────
    a.la("t0", "h_retrap")
    a.csrw(MTVEC, "t0")
    a.label("retrap_insn")
    a.word(ILL_CSR)                      # 前 2 次 handler 不动 mepc ⇒ 同一条指令重放
    a.label("retrap_done")

    # ── ③a M 态 ecall（cause 11）──────────────────────────────────────────
    a.la("t0", "h_ecall_m")
    a.csrw(MTVEC, "t0")
    a.ecall()

    # ── ③b 进 S 态（mret，MPP=S）后 ecall（cause 9）────────────────────────
    a.la("t0", "h_ecall_s")
    a.csrw(MTVEC, "t0")
    a.li("t0", 0x1800)                   # MPP 是 WARL：先清 0x1800
    a.csrc(MSTATUS, "t0")
    a.li("t0", 0x0800)                   # 再置 MPP=S(1)
    a.csrs(MSTATUS, "t0")
    a.la("t0", "s_site")
    a.csrw(MEPC, "t0")
    a.mret()
    a.label("s_site")
    a.ecall()                            # S 态 ecall ⇒ cause 9（medeleg=0，进 M）
    a.label("s_after")                   # 不返回这里（handler 直接切到 U 态入口）

    # ── ③c 进 U 态后 ecall（cause 8）──────────────────────────────────────
    a.label("u_site")
    a.ecall()                            # U 态 ecall ⇒ cause 8
    a.label("u_after")                   # U ecall handler mret 回 M 态后从这里继续

    # ── ④ mie/mip 保持检查 + signature ───────────────────────────────────
    a.csrr("t1", MIE)
    a.ld("t2", D_MIE, "tp")
    a.xor_("t2", "t2", "t1")             # mie diff（期望 0）
    a.csrr("t1", MIP)
    a.ld("t3", D_MIP, "tp")
    a.xor_("t3", "t3", "t1")             # mip diff（期望 0）
    a.slli("t3", "t3", 32)
    a.or_("t2", "t2", "t3")              # (mip_diff<<32) | mie_diff
    a.sd("t2", 15 * 8, "s9")             # w15

    a.csrr("t1", MSTATUS)
    a.li("t3", STAT_MASK)
    a.and_("t1", "t1", "t3")
    a.sd("t1", D_LAST_STAT, "tp")

    # signature 布局（16 × 64 bit，逐字与 ISS golden 比对）：
    #   w0 总进入次数 | w1..w3 一级 cause/mtval/mepc | w4..w6 二级 cause/mtval/mepc
    #   w7/w8 一级/二级入口 mstatus(MPP|MPIE) | w9 末次 mstatus
    #   w10 重入次数 | w11 重入 cause | w12/w13/w14 = S/U/M ecall cause | w15 mie/mip diff
    a.sd("s10", 0, "s9")
    for i, off in enumerate((D_P_CAUSE, D_P_TVAL, D_P_EPC, D_S_CAUSE,
                             D_S_TVAL, D_S_EPC, D_P_STAT, D_S_STAT,
                             D_LAST_STAT)):
        a.ld("t0", off, "tp")
        a.sd("t0", (i + 1) * 8, "s9")    # w1..w9
    a.sd("s11", 10 * 8, "s9")            # w10
    for off, wi in ((D_RT_CAUSE, 11), (D_S_ECALL, 12),
                    (D_U_ECALL, 13), (D_M_ECALL, 14)):
        a.ld("t0", off, "tp")
        a.sd("t0", wi * 8, "s9")

    a.label("pass")
    a.la_abs("t0", TOHOST)
    a.li("t1", 1)
    a.sd("t1", 0, "t0")
    a.label("halt")
    a.jal("zero", "halt")

    # ── 一级/二级嵌套 handler ─────────────────────────────────────────────
    #   进入即捕获现场。一级：存内存后**主动**执行非法 CSR 触发二级；
    #   二级：存内存、mepc+4 返回一级内 nest2 之后；一级随后用**保存的**现场恢复
    #   mepc/mstatus 再 mret（ISA 单套 CSR ⇒ 覆盖是正常行为，恢复是软件职责）。
    a.label("h_nest")
    a.addi("s10", "s10", 1)
    a.csrr("t5", MCAUSE)
    a.csrr("t6", MEPC)
    a.csrr("t4", MTVAL)
    a.csrr("t3", MSTATUS)
    a.sd("t3", D_P_STAT_FULL, "tp")      # 完整值：仅用于恢复（不写 signature）
    a.li("t1", STAT_MASK)
    a.and_("t3", "t3", "t1")             # 只保留 MPP|MPIE 便于断言
    a.ld("t2", D_FLAG, "tp")
    a.bne("t2", "zero", "h_nest_2nd")    # 标志已置 ⇒ 这是二级 trap

    a.sd("t5", D_P_CAUSE, "tp")          # 一级现场（先存，之后 CSR 会被二次覆盖）
    a.sd("t4", D_P_TVAL, "tp")
    a.sd("t6", D_P_EPC, "tp")
    a.sd("t3", D_P_STAT, "tp")
    a.li("t2", 1)
    a.sd("t2", D_FLAG, "tp")
    a.label("nest2")
    a.word(0x0010_0073)                  # ebreak：二级用**不同** cause(3)/mtval(0) 便于逐项区分
    a.label("nest2_ret")
    a.ld("t6", D_P_EPC, "tp")            # 恢复一级 mepc（+4 跳过一级的故障指令）
    a.addi("t6", "t6", 4)
    a.csrw(MEPC, "t6")
    a.ld("t3", D_P_STAT_FULL, "tp")      # 恢复一级 mstatus（MPP=M、MPIE=1、MIE=0）
    a.csrw(MSTATUS, "t3")
    a.mret()

    a.label("h_nest_2nd")
    a.sd("t5", D_S_CAUSE, "tp")
    a.sd("t4", D_S_TVAL, "tp")
    a.sd("t6", D_S_EPC, "tp")
    a.sd("t3", D_S_STAT, "tp")
    a.sd("zero", D_FLAG, "tp")
    a.addi("t6", "t6", 4)                # 返回一级 handler 的 nest2_ret
    a.csrw(MEPC, "t6")
    a.mret()

    # ── 重入 handler：mepe 不改 ⇒ 同一条指令重放，第 3 次才改 mepc 退出 ────
    a.label("h_retrap")
    a.addi("s11", "s11", 1)
    a.addi("s10", "s10", 1)
    a.csrr("t6", MEPC)
    a.csrr("t5", MCAUSE)
    a.sd("t6", D_RT_EPC, "tp")           # 三次进入都必须相同
    a.sd("t5", D_RT_CAUSE, "tp")
    a.li("t2", 3)
    a.bne("s11", "t2", "rt_again")
    a.la("t6", "retrap_done")
    a.csrw(MEPC, "t6")
    a.label("rt_again")
    a.mret()

    # ── 三个 ecall handler ────────────────────────────────────────────────
    a.label("h_ecall_m")
    a.addi("s10", "s10", 1)
    a.csrr("t5", MCAUSE)
    a.sd("t5", D_M_ECALL, "tp")
    a.csrr("t6", MEPC)
    a.addi("t6", "t6", 4)
    a.csrw(MEPC, "t6")
    a.mret()

    a.label("h_ecall_s")                 # S 态 ecall：存 cause 后直接切入 U 态
    a.addi("s10", "s10", 1)
    a.csrr("t5", MCAUSE)
    a.sd("t5", D_S_ECALL, "tp")
    a.la("t0", "h_ecall_u")
    a.csrw(MTVEC, "t0")
    a.li("t0", 0x1800)                   # MPP ← U(0)
    a.csrc(MSTATUS, "t0")
    a.la("t0", "u_site")
    a.csrw(MEPC, "t0")
    a.mret()

    a.label("h_ecall_u")                 # U 态 ecall：存 cause，回 M 态继续
    a.addi("s10", "s10", 1)
    a.csrr("t5", MCAUSE)
    a.sd("t5", D_U_ECALL, "tp")
    a.li("t0", 0x1800)                   # MPP ← M(3)
    a.csrs(MSTATUS, "t0")
    a.csrr("t6", MEPC)
    a.addi("t6", "t6", 4)
    a.csrw(MEPC, "t6")
    a.mret()

    return a.assemble(), a.labels


def main():
    words, labels = build()
    hexp = os.path.join(HERE, "m2_trap_nest.hex")
    elfp = os.path.join(HERE, "m2_trap_nest.elf")
    write_hex(words, hexp)
    write_elf(words, elfp)
    for k in sorted(labels, key=lambda n: labels[n]):
        print("  %-14s 0x%08x" % (k, labels[k]))
    print("words: %d (%d B)" % (len(words), 4 * len(words)))
    print("wrote %s" % hexp)
    print("wrote %s" % elfp)


if __name__ == "__main__":
    main()
