#!/usr/bin/env python3
# =============================================================================
# m2_intr_multi —— PLIC 多源仲裁 / 阈值 / 抢占 / mideleg-SEI 定向用例
#
# 现有 m3_pic_core 只测「单源 source 1」；本用例把 PLIC 的**多源语义**补齐，
# 四个场景各自能红（失败码见 README）：
#   ① 两源同拍拉高、PRIO 不同（源1=1，源2=3）⇒ 第一次 claim MUST 返回 2（高优先级），
#      第二次返回 1，第三次返回 0（两源都在 claim→complete 屏蔽窗口内）。
#      附带断言 claim 只屏蔽被 claim 的源：claim 源2 后 IP 只剩 bit1。
#   ② 阈值：prio(源1)=1，th=1 时 priority<=threshold ⇒ 500 次采样内 MEIP 恒 0；
#      改 th=0 后**同一源**立刻投递 → 证明是阈值门控，不是源本身失效。
#   ③ 抢占：源1 已 claim 未 complete（在服务中）时高优先级源2 到达 ⇒ MEIP 再次置位、
#      第二次 claim 返回 2，抢占事件计数 = 1。
#   ④ mideleg[9]：关掉 M 目标（ctx0 enable=0）、只开 S 目标（ctx1）⇒ SEI 进 S 态
#      handler，scause=0x8000_0000_0009、入口 sip.SEIP=0x200、ctx1 CLAIM 返回 1，
#      M 态陷阱计数必须为 0（被降级的中断不得被 M 接管）。
#
# 激励：核的 `i_pic_src` 由 TB 邮箱（op=3）驱动，逆向的 claim/complete 也经邮箱
#   （APB 从口 → 真 `rtl/pic/openpif_plic.sv`）。邮箱协议与 m3_pic_core 逐字一致：
#   0x8000_2800 CMD[31:8]=seq|[7:0]=op(1 写/2 读/3 设源)  0x2804 ADDR
#   0x8008... 见下方常量。top = openpif_core_pic（USE_RTL_PIC=1）。
#
# signature（32 bit 字，0x80002000 起）：
#   0x00 两源挂起时的 mip（=0x800）      0x04 claim 前 IP（=0x6）
#   0x08 claim#1（=2）                    0x0C claim#2（=1）
#   0x10 claim#3（=0）                    0x14 两源 claim 后 mip（=0）
#   0x18 claim#1 后 IP（=0x2）            0x1C th=1 时 mip（=0）
#   0x20 th=0 时 mip（=0x800）            0x24 阈值测试的 claim（=1）
#   0x28 抢占前 claim（=1）               0x2C 该 claim 后 mip（=0）
#   0x30 高优先级到达后 mip（=0x800）     0x34 抢占 claim（=2）
#   0x38 抢占事件数（=1）                 0x3C S scause 低字（=9）
#   0x40 S scause 高字（=0x80000000）     0x44 S 入口 sstatus（=0x120）
#   0x48 S 入口 sip（=0x200）             0x4C S ctx1 claim（=1）
#   0x50 sret 之后的标记（=0x5A5A5A5A）   0x54 陷阱计数 (S<<8)|M（=0x100）
#   0x58 收尾 sip（=0）
#
# 汇编器见 ../common/mini_asm.py（本机无 riscv 工具链）；分支/32 位访存由本文件的
#   Prog 包装补齐（不改 common/，那是主 session 单一写者）。
#
# @spec-ref: spec/ip/interrupt_bus.md §1.3 §1.4 §1.5 §4.2（I-06…I-11）
# @spec-ref: rtl/pic/openpif_plic.sv 文件头（仲裁/claim 屏蔽/阈值语义）
# @spec-ref: spec/ip/exceptions.md §3.1（mideleg 委托与 S 态入口）
# =============================================================================
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "common"))
import mini_asm  # noqa: E402
from mini_asm import (  # noqa: E402
    Asm, REG, BASE, SIG_BASE, TOHOST, li_parts, write_elf,
    enc_i, enc_s, enc_u, enc_j,
)

NAME = "m2_intr_multi"

# 代码主体放在 0x8000_3000：signature(0x1000)/tohost(0x2000)/邮箱(0x2800) 都在
# 它下面；把 4 KiB 以上的程序从 0x8000_0000 起直接铺开会**盖住 signature 区**
# （首版就是这么踩的：SIG 读出来全是自己的指令字）。
BODY_BASE = 0x8000_3000

# 负向自检钩子（默认关闭）：M2_INTR_MULTI_NEG=prio_eq 把场景①的源 2 优先级
# 拉平到 1（与源 1 相等），用来证明「claim 必须回高优先级源」这条断言真的会红
# （同优先级按 ID 升序 → 第一次 claim 返回 1，`expect(..., 2, 23)` 失败）。
NEG = os.environ.get("M2_INTR_MULTI_NEG", "")

# ---- 地址表 ---------------------------------------------------------------
MB_BASE = 0x8000_2800
MB_CMD = MB_BASE + 0x00
MB_ADDR = MB_BASE + 0x04
MB_DATA = MB_BASE + 0x08
MB_RSP = MB_BASE + 0x0C
MB_RDATA = MB_BASE + 0x10

PLIC_PRIO1 = 0xB000_0004
PLIC_PRIO2 = 0xB000_0008
PLIC_IP0 = 0xB000_1000
PLIC_EN_M = 0xB000_2000        # ctx0 = hart0 M
PLIC_EN_S = 0xB000_2080        # ctx1 = hart0 S
PLIC_TH_M = 0xB020_0000
PLIC_TH_S = 0xB020_1000
PLIC_CL_M = 0xB020_0004
PLIC_CL_S = 0xB020_1004


def enc_r(op, f3, f7, rd, rs1, rs2):
    return (((f7 & 0x7F) << 25) | (REG[rs2] << 20) | (REG[rs1] << 15)
            | (f3 << 12) | (REG[rd] << 7) | op)


def enc_b(f3, rs1, rs2, off):
    off &= 0x1FFF
    return (((off >> 12) & 1) << 31) | (((off >> 5) & 0x3F) << 25) \
        | (REG[rs2] << 20) | (REG[rs1] << 15) | (f3 << 12) \
        | (((off >> 1) & 0xF) << 8) | (((off >> 11) & 1) << 7) | 0x63


def _size(kind, payload):
    if kind == "label":
        return 0
    if kind == "li":
        hi, _ = li_parts(payload[1])
        return 8 if hi else 4
    if kind in ("la", "la_abs"):
        return 8
    return 4


class Prog:
    """mini_asm.Asm 之上的薄封装：补分支 / 32 位访存 / 逻辑运算。"""

    def __init__(self, labels):
        self.a = Asm()
        self.L = labels
        self.n = 0

    # -- 基础 --
    def label(self, name):
        self.a.label(name)

    def here(self):
        return BODY_BASE + sum(_size(k, p) for k, p in self.a.items)

    def fresh(self, tag):
        self.n += 1
        return "%s_%d" % (tag, self.n)

    def li(self, rd, imm):
        self.a.li(rd, imm)

    def addi(self, rd, rs1, imm):
        self.a.addi(rd, rs1, imm)

    def csrr(self, rd, csr):
        self.a.csrr(rd, csr)

    def csrw(self, csr, rs):
        self.a.csrw(csr, rs)

    def csrs(self, csr, rs):
        self.a.csrs(csr, rs)

    def csrc(self, csr, rs):
        self.a.csrc(csr, rs)

    def mret(self):
        self.a.mret()

    def sret(self):
        self.a.sret()

    def sd(self, rs2, off, rs1):
        self.a.sd(rs2, off, rs1)

    def word(self, w):
        self.a.word(w)

    # -- 32 位访存（邮箱/PLIC 寄存器是 32 位字）--
    def lw(self, rd, off, rs1):
        self.a.word(enc_i(0x03, 2, rd, rs1, off))

    def sw(self, rs2, off, rs1):
        self.a.word(enc_s(0x23, 2, rs1, rs2, off))

    # -- 逻辑/移位 --
    def and_(self, rd, rs1, rs2):
        self.a.word(enc_r(0x33, 7, 0x00, rd, rs1, rs2))

    def or_(self, rd, rs1, rs2):
        self.a.word(enc_r(0x33, 6, 0x00, rd, rs1, rs2))

    def andi(self, rd, rs1, imm):
        self.a.word(enc_i(0x13, 7, rd, rs1, imm))

    def ori(self, rd, rs1, imm):
        self.a.word(enc_i(0x13, 6, rd, rs1, imm))

    def slli(self, rd, rs1, sh):
        self.a.word(enc_i(0x13, 1, rd, rs1, sh))

    def srli(self, rd, rs1, sh):
        self.a.word(enc_i(0x13, 5, rd, rs1, sh))

    # -- 分支（标签地址在第二遍已知；第一遍只占位）--
    def _br(self, f3, rs1, rs2, tgt):
        off = 0
        if tgt in self.L:
            off = self.L[tgt] - self.here()
            if abs(off) >= 4096:        # B 型只有 ±4 KiB，超界会被截断成乱跳
                raise AssertionError("branch to %s out of range: %d" % (tgt, off))
        self.a.word(enc_b(f3, rs1, rs2, off))

    def _br_far(self, f3_inv, rs1, rs2, tgt):
        """跳远标签：先用「条件取反」跳过一个 jal，再用 jal（±1 MiB）。"""
        near = self.fresh("near")
        self._br(f3_inv, rs1, rs2, near)
        self.jmp(tgt)
        self.label(near)

    def beq(self, rs1, rs2, tgt):
        self._br(0, rs1, rs2, tgt)

    def bne(self, rs1, rs2, tgt):
        self._br(1, rs1, rs2, tgt)

    def bltu(self, rs1, rs2, tgt):
        self._br(6, rs1, rs2, tgt)

    def beqz(self, rs, tgt):
        self.beq(rs, "zero", tgt)

    def bnez(self, rs, tgt):
        self.bne(rs, "zero", tgt)

    def jmp(self, tgt):
        off = (self.L[tgt] - self.here()) if tgt in self.L else 0
        self.a.word(enc_j(0x6F, "zero", off))

    def beqz_far(self, rs, tgt):
        self._br_far(1, rs, "zero", tgt)     # bne 跳过 jal

    def bnez_far(self, rs, tgt):
        self._br_far(0, rs, "zero", tgt)     # beq 跳过 jal

    def bne_far(self, rs1, rs2, tgt):
        self._br_far(0, rs1, rs2, tgt)

    def bltu_far(self, rs1, rs2, tgt):
        self._br_far(7, rs1, rs2, tgt)       # bgeu 跳过 jal

    def la_abs(self, rd, addr):
        """auipc+addi 装**绝对地址**（零扩展；`li` 的 lui 会符号扩展 RV64）。"""
        delta = addr - self.here()
        hi = ((delta + 0x800) >> 12) & 0xFFFFF
        lo = delta - (hi << 12)
        self.a.word(enc_u(0x17, rd, hi))
        self.a.word(enc_i(0x13, 0, rd, rd, lo))

    def laa(self, rd, tgt):
        """auipc+addi 取标签地址（零扩展，不会像 lui 那样符号扩展）。"""
        delta = (self.L[tgt] - self.here()) if tgt in self.L else 0
        hi = ((delta + 0x800) >> 12) & 0xFFFFF
        lo = delta - (hi << 12)
        self.a.word(enc_u(0x17, rd, hi))
        self.a.word(enc_i(0x13, 0, rd, rd, lo))

    def assemble(self):
        return self.a.assemble()


# =============================================================================
# 邮箱 / PLIC 操作（与 m3_pic_core 的协议逐字一致）
# 约定：s1 = MB_BASE，s9 = seq。
# =============================================================================
def _mb_poll(p, ok_label, err_code):
    lab = p.fresh("mbw")
    p.li("t4", 20000)
    p.label(lab)
    p.lw("t2", MB_RSP - MB_BASE, "s1")
    p.srli("t3", "t2", 8)
    p.beq("t3", "s9", ok_label)
    p.addi("t4", "t4", -1)
    p.bnez("t4", lab)
    p.li("t1", err_code)
    p.jmp("fail")


def _mb_check(p, err):
    ok = p.fresh("mb_ok")
    p.andi("t2", "t2", 1)
    p.beqz("t2", ok)
    p.li("t1", err)
    p.jmp("fail")
    p.label(ok)


def pic_wr(p, addr, data, err=0xF1):
    ok = p.fresh("wr_ok")
    p.addi("s9", "s9", 1)
    p.sw("zero", MB_RSP - MB_BASE, "s1")
    p.sw(addr, MB_ADDR - MB_BASE, "s1")
    p.sw(data, MB_DATA - MB_BASE, "s1")
    p.slli("t1", "s9", 8)
    p.ori("t1", "t1", 1)
    p.sw("t1", MB_CMD - MB_BASE, "s1")
    _mb_poll(p, ok, err)
    p.label(ok)
    _mb_check(p, err)


def pic_rd(p, addr, dst, err=0xF2):
    ok = p.fresh("rd_ok")
    p.addi("s9", "s9", 1)
    p.sw("zero", MB_RSP - MB_BASE, "s1")
    p.sw(addr, MB_ADDR - MB_BASE, "s1")
    p.slli("t1", "s9", 8)
    p.ori("t1", "t1", 2)
    p.sw("t1", MB_CMD - MB_BASE, "s1")
    _mb_poll(p, ok, err)
    p.label(ok)
    _mb_check(p, err)
    p.lw(dst, MB_RDATA - MB_BASE, "s1")
    p.andi(dst, dst, 0xFF)      # 只固化低 8 位（VCS 4-state 高位可能带 X）


def pic_src(p, src, err=0xF3):
    ok = p.fresh("src_ok")
    p.addi("s9", "s9", 1)
    p.sw("zero", MB_RSP - MB_BASE, "s1")
    p.sw(src, MB_DATA - MB_BASE, "s1")
    p.slli("t1", "s9", 8)
    p.ori("t1", "t1", 3)
    p.sw("t1", MB_CMD - MB_BASE, "s1")
    _mb_poll(p, ok, err)
    p.label(ok)
    _mb_check(p, err)


def mip_t0(p):
    """读完 t0 = mip & 0x888，t1 = 0x800。"""
    p.csrr("t0", "mip")
    p.li("t1", 0x888)
    p.and_("t0", "t0", "t1")
    p.li("t1", 0x800)


def wait_meip(p, want, tgt, code):
    """有界轮询 MEIP：命中 → tgt；超界 → fail(code)。"""
    lab = p.fresh("meip")
    p.li("t4", 5000)
    p.label(lab)
    mip_t0(p)
    p.and_("t2", "t0", "t1")
    if want:
        p.bnez("t2", tgt)
    else:
        p.beqz("t2", tgt)
    p.addi("t4", "t4", -1)
    p.bnez("t4", lab)
    p.li("t1", code)
    p.jmp("fail")


def expect(p, reg, val, code):
    good = p.fresh("exp")
    p.li("t1", val)
    p.beq(reg, "t1", good)
    p.li("t1", code)
    p.jmp("fail")
    p.label(good)


def plic_setup(p, prio1, prio2, en_m, th_m, en_s, th_s):
    p.la_abs("a2", PLIC_PRIO1)
    p.li("a3", prio1)
    pic_wr(p, "a2", "a3")
    p.la_abs("a2", PLIC_PRIO2)
    p.li("a3", prio2)
    pic_wr(p, "a2", "a3")
    p.la_abs("a2", PLIC_EN_M)
    p.li("a3", en_m)
    pic_wr(p, "a2", "a3")
    p.la_abs("a2", PLIC_TH_M)
    p.li("a3", th_m)
    pic_wr(p, "a2", "a3")
    p.la_abs("a2", PLIC_EN_S)
    p.li("a3", en_s)
    pic_wr(p, "a2", "a3")
    p.la_abs("a2", PLIC_TH_S)
    p.li("a3", th_s)
    pic_wr(p, "a2", "a3")


# =============================================================================
# 程序主体
# =============================================================================
def build(labels):
    p = Prog(labels)

    p.label("_start")
    p.la_abs("tp", SIG_BASE)
    p.la_abs("s1", MB_BASE)
    p.li("s9", 0)
    p.li("s5", 0)               # M 陷阱计数（期望 0）
    p.li("s6", 0)               # S 陷阱计数（期望 1）

    p.laa("t0", "m_handler")
    p.csrw("mtvec", "t0")
    p.laa("t0", "s_handler")
    p.csrw("stvec", "t0")
    p.csrw("mie", "zero")
    p.csrw("mideleg", "zero")
    p.li("t0", 0x8)
    p.csrc("mstatus", "t0")     # 场景 ①–③ 不靠 M 中断：MEIP 用 CSR 轮询观察

    # PMP：entry1 = TOR [0, 4 GiB)，S/U 也能取指/访存（无匹配表项时 S/U 全拒）
    p.csrw("pmpaddr0", "zero")
    p.li("t0", 0x3FFF_FFFF)
    p.csrw("pmpaddr1", "t0")
    p.li("t0", 0xF00)
    p.csrw("pmpcfg0", "t0")

    # =========================================================================
    # ① 两源同拍、PRIO 不同 → claim 顺序 2（prio3）→ 1（prio1）→ 0
    # =========================================================================
    prio2_1 = 1 if NEG == "prio_eq" else 3
    plic_setup(p, prio1=1, prio2=prio2_1, en_m=6, th_m=0, en_s=0, th_s=0)

    p.li("a2", 6)               # 两源同拍拉高（bit1 + bit2）
    pic_src(p, "a2")

    wait_meip(p, True, "s1_hit", 21)
    p.label("s1_hit")
    mip_t0(p)
    p.sw("t0", 0x00, "tp")
    p.and_("t2", "t0", "t1")
    p.beqz_far("t2", "fail_s1a")    # MEIP 必须置位
    p.li("t1", 0x800)
    p.beq("t0", "t1", "s1_ip")  # 且只有 MEIP（没有 MSIP/MTIP 混入）
    p.jmp("fail_s1a")
    p.label("s1_ip")

    p.la_abs("a2", PLIC_IP0)        # 两源都在挂起
    pic_rd(p, "a2", "a0")
    p.sw("a0", 0x04, "tp")
    expect(p, "a0", 6, 22)

    p.la_abs("a2", PLIC_CL_M)       # 第一次 claim = 高优先级源 2
    pic_rd(p, "a2", "a0")
    p.sw("a0", 0x08, "tp")
    expect(p, "a0", 2, 23)

    p.la_abs("a2", PLIC_IP0)        # claim 只屏蔽被 claim 的源 → IP 只剩源 1
    pic_rd(p, "a2", "a0")
    p.sw("a0", 0x18, "tp")
    expect(p, "a0", 2, 24)

    p.la_abs("a2", PLIC_CL_M)       # 第二次 claim = 源 1
    pic_rd(p, "a2", "a0")
    p.sw("a0", 0x0C, "tp")
    expect(p, "a0", 1, 25)

    p.la_abs("a2", PLIC_CL_M)       # 第三次 claim = 0（两源都被屏蔽）
    pic_rd(p, "a2", "a0")
    p.sw("a0", 0x10, "tp")
    p.bnez_far("a0", "fail_s1b")

    mip_t0(p)                   # 全部 claim 后 MEIP 回落
    p.sw("t0", 0x14, "tp")
    p.and_("t2", "t0", "t1")
    p.bnez_far("t2", "fail_s1c")

    p.li("a2", 0)               # 电平源：先撤源，再 complete
    pic_src(p, "a2")
    p.la_abs("a2", PLIC_CL_M)
    p.li("a3", 2)
    pic_wr(p, "a2", "a3")
    p.la_abs("a2", PLIC_CL_M)
    p.li("a3", 1)
    pic_wr(p, "a2", "a3")
    wait_meip(p, False, "s1_done", 26)
    p.label("s1_done")

    # =========================================================================
    # ② 阈值：prio(源1)=1，th=1 不投递；th=0 后同一源投递
    # =========================================================================
    plic_setup(p, prio1=1, prio2=3, en_m=2, th_m=1, en_s=0, th_s=0)
    p.li("a2", 2)
    pic_src(p, "a2")

    p.li("t4", 500)             # 500 次采样窗口内 MEIP 必须保持 0
    p.label("s2_blk")
    mip_t0(p)
    p.and_("t2", "t0", "t1")
    p.bnez_far("t2", "fail_s2a")
    p.addi("t4", "t4", -1)
    p.bnez("t4", "s2_blk")
    mip_t0(p)
    p.sw("t0", 0x1C, "tp")      # = 0

    p.la_abs("a2", PLIC_TH_M)
    p.li("a3", 0)               # th=0 → 同一源立即可投递
    pic_wr(p, "a2", "a3")
    wait_meip(p, True, "s2_hit", 27)
    p.label("s2_hit")
    mip_t0(p)
    p.sw("t0", 0x20, "tp")      # = 0x800

    p.la_abs("a2", PLIC_CL_M)
    pic_rd(p, "a2", "a0")
    p.sw("a0", 0x24, "tp")
    expect(p, "a0", 1, 28)

    p.li("a2", 0)
    pic_src(p, "a2")
    p.la_abs("a2", PLIC_CL_M)
    p.li("a3", 1)
    pic_wr(p, "a2", "a3")
    wait_meip(p, False, "s2_done", 29)
    p.label("s2_done")

    # =========================================================================
    # ③ 抢占：源1 已 claim 未 complete 时源2（prio 3）到达 → MEIP 再置位
    # =========================================================================
    plic_setup(p, prio1=1, prio2=3, en_m=6, th_m=0, en_s=0, th_s=0)

    p.li("s10", 0)              # 抢占事件计数
    p.li("s11", 0)              # 是否有源处于「已 claim 未 complete」
    p.li("a2", 2)               # 先只拉低优先级源 1
    pic_src(p, "a2")
    wait_meip(p, True, "s3_hit", 30)
    p.label("s3_hit")
    p.la_abs("a2", PLIC_CL_M)
    pic_rd(p, "a2", "a0")
    p.sw("a0", 0x28, "tp")
    expect(p, "a0", 1, 31)
    p.li("s11", 1)              # 源 1 进入服务（尚未 complete）

    wait_meip(p, False, "s3_masked", 32)
    p.label("s3_masked")
    mip_t0(p)
    p.sw("t0", 0x2C, "tp")      # 没有新源 → MEIP = 0

    p.li("a2", 6)               # 高优先级源 2 在服务期间到达
    pic_src(p, "a2")
    wait_meip(p, True, "s3_pre", 33)
    p.label("s3_pre")
    mip_t0(p)
    p.sw("t0", 0x30, "tp")      # = 0x800（抢占确实重新拉起 MEIP）

    p.bnez("s11", "s3_count")   # 在服务中 → 记一次抢占
    p.jmp("fail_s3a")
    p.label("s3_count")
    p.addi("s10", "s10", 1)

    p.la_abs("a2", PLIC_CL_M)
    pic_rd(p, "a2", "a0")
    p.sw("a0", 0x34, "tp")
    expect(p, "a0", 2, 34)      # 第二次 claim 必须给高优先级源
    p.sw("s10", 0x38, "tp")
    expect(p, "s10", 1, 35)

    p.li("a2", 0)               # 撤源后 complete 两源
    pic_src(p, "a2")
    p.la_abs("a2", PLIC_CL_M)
    p.li("a3", 2)
    pic_wr(p, "a2", "a3")
    p.la_abs("a2", PLIC_CL_M)
    p.li("a3", 1)
    pic_wr(p, "a2", "a3")
    wait_meip(p, False, "s3_done", 36)
    p.label("s3_done")

    # =========================================================================
    # ④ mideleg[9]：SEI 委托到 S，由 S 态 handler 用 ctx1 CLAIM/COMPLETE 应答
    #    关掉 M 目标 ⇒ 只有 S 目标能看到源 1
    # =========================================================================
    plic_setup(p, prio1=1, prio2=3, en_m=0, th_m=0, en_s=2, th_s=0)

    p.li("t0", 0x200)
    p.csrw("mie", "t0")         # mie.SEIE
    p.csrw("mideleg", "t0")     # mideleg[9]
    p.li("t0", 2)
    p.csrs("mstatus", "t0")     # sstatus.SIE = 1
    p.li("t0", 0x1800)
    p.csrc("mstatus", "t0")     # MPP = U
    p.li("t0", 0x800)
    p.csrs("mstatus", "t0")     # MPP = S
    p.laa("t0", "s_phase")
    p.csrw("mepc", "t0")
    p.mret()

    p.label("s_phase")
    p.li("s4", 0)               # S handler 完成后置 1
    p.li("t0", 2)
    p.csrc("sstatus", "t0")     # 先关 SIE：邮箱事务中间不可被打断
    p.li("a2", 2)
    pic_src(p, "a2")            # 拉高源 1 → SEIP 在 2FF 后挂起
    p.li("t0", 2)
    p.csrs("sstatus", "t0")     # 开 SIE → 下一次指令边界进 S handler
    p.li("t4", 20000)
    p.label("s_wait")
    p.bnez("s4", "s_done")
    p.addi("t4", "t4", -1)
    p.bnez("t4", "s_wait")
    p.li("t1", 41)
    p.jmp("fail")
    p.label("s_done")
    p.li("t0", 0x5A5A5A5A)
    p.sw("t0", 0x50, "tp")      # sret 之后确实回到 S 态继续执行

    p.csrr("t0", "sip")         # SEIP 已随 claim+complete 撤除
    p.sw("t0", 0x58, "tp")
    p.li("t1", 0x200)
    p.and_("t2", "t0", "t1")
    p.bnez_far("t2", "fail_s4b")

    p.slli("t0", "s6", 8)       # 陷阱计数 (S<<8)|M
    p.or_("t0", "t0", "s5")
    p.sw("t0", 0x54, "tp")
    expect(p, "s5", 0, 42)      # M 态不得接管被委托的 SEI
    expect(p, "s6", 1, 43)      # S handler 恰好一次

    p.label("pass")
    p.la_abs("t0", TOHOST)
    p.li("t1", 1)
    p.sd("t1", 0, "t0")
    p.label("spin")
    p.jmp("spin")

    # =========================================================================
    # S 态中断入口（stvec 直连）
    #   只记录 + 用 ctx1 CLAIM/COMPLETE 应答；断言失败直接 fail。
    # =========================================================================
    p.label("s_handler")
    p.csrr("s2", "scause")
    p.csrr("s3", "sepc")
    p.csrr("s8", "sstatus")
    p.csrr("s7", "sip")
    p.addi("s6", "s6", 1)
    p.li("t4", 8)
    p.bltu_far("t4", "s6", "fail_nest")

    p.slli("t0", "s2", 32)      # scause 低 32 位
    p.srli("t0", "t0", 32)
    p.sw("t0", 0x3C, "tp")
    p.li("t1", 9)
    p.bne_far("t0", "t1", "fail_s4a")
    p.srli("t0", "s2", 32)      # scause 高 32 位 = 0x8000_0000
    p.sw("t0", 0x40, "tp")
    p.li("t1", 1)
    p.slli("t1", "t1", 31)
    p.bne_far("t0", "t1", "fail_s4a")

    p.slli("t0", "s8", 32)      # sstatus 低 32 位：SPP=1 SPIE=1 SIE=0
    p.srli("t0", "t0", 32)
    p.sw("t0", 0x44, "tp")
    expect(p, "t0", 0x120, 44)

    p.li("t1", 0x200)           # 入口 sip.SEIP 必须仍挂着
    p.and_("t0", "s7", "t1")
    p.sw("t0", 0x48, "tp")
    p.li("t1", 0x200)
    p.bne_far("t0", "t1", "fail_s4a")

    p.la_abs("a2", PLIC_CL_S)       # S 目标 claim
    pic_rd(p, "a2", "a0")
    p.sw("a0", 0x4C, "tp")
    expect(p, "a0", 1, 45)

    p.li("a2", 0)               # 撤源后再 complete（电平源）
    pic_src(p, "a2")
    p.la_abs("a2", PLIC_CL_S)
    p.li("a3", 1)
    pic_wr(p, "a2", "a3")

    p.li("s4", 1)
    p.sret()

    # =========================================================================
    # M 态陷阱入口（异常/未委托中断）：一律按失败处理（本用例 M 态不该有 trap）
    # =========================================================================
    p.label("m_handler")
    p.csrr("s7", "mcause")
    p.addi("s5", "s5", 1)
    p.slli("t0", "s7", 32)
    p.srli("t0", "t0", 32)
    p.sw("t0", 0x60, "tp")
    p.li("t1", 59)

    # ---- 失败出口：tohost = (code<<16)|1 ----
    p.label("fail")
    p.la_abs("t0", TOHOST)
    p.slli("t1", "t1", 16)
    p.ori("t1", "t1", 1)
    p.sd("t1", 0, "t0")
    p.label("fail_spin")
    p.jmp("fail_spin")

    p.label("fail_s1a")
    p.li("t1", 51)
    p.jmp("fail")
    p.label("fail_s1b")
    p.li("t1", 52)
    p.jmp("fail")
    p.label("fail_s1c")
    p.li("t1", 53)
    p.jmp("fail")
    p.label("fail_s2a")
    p.li("t1", 54)
    p.jmp("fail")
    p.label("fail_s3a")
    p.li("t1", 55)
    p.jmp("fail")
    p.label("fail_s4a")
    p.li("t1", 56)
    p.jmp("fail")
    p.label("fail_s4b")
    p.li("t1", 57)
    p.jmp("fail")
    p.label("fail_nest")
    p.li("t1", 58)
    p.jmp("fail")

    return p


def _write_hex_sections(path, sections):
    lines = []
    for addr, ws in sections:
        lines.append("@%08x" % addr)
        lines += ["%08x" % (w & 0xFFFF_FFFF) for w in ws]
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")


def main():
    # Asm.assemble() 用 mini_asm.BASE 作为起址：主体搬走后必须同步改起址，
    # 否则标签地址与 Prog.here() 差一个 BODY_BASE-BASE。
    mini_asm.BASE = BODY_BASE
    probe = build({})
    probe.assemble()            # 第一遍：确定所有标签地址
    p = build(probe.a.labels)   # 第二遍：分支偏移按真实地址编码
    words = p.assemble()
    mini_asm.BASE = BASE        # 写 ELF 时恢复：段从 0x8000_0000 起

    # 0x8000_0000 只放一条 `j BODY_BASE`；主体整段搬走，避免盖住 signature 区。
    tramp = enc_j(0x6F, "zero", BODY_BASE - BASE)
    hexp = os.path.join(HERE, NAME + ".hex")
    elfp = os.path.join(HERE, NAME + ".elf")
    _write_hex_sections(hexp, [(BASE, [tramp]), (BODY_BASE, words)])
    pad = [0] * ((BODY_BASE - BASE - 4) // 4)
    write_elf([tramp] + pad + words, elfp)
    print("wrote %s (tramp + %d words @0x%08x)" % (hexp, len(words), BODY_BASE))
    print("wrote %s" % elfp)


if __name__ == "__main__":
    main()
