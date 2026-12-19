#!/usr/bin/env python3
# =============================================================================
# m2_mtval —— mtval 的「四类来源」定向用例（6 trap，同一个 handler，全在 M 态）
#
#   ① Sv39 页错误（PTE 无效）      ld  0x4000_3008  ⇒ cause 13, mtval = 故障 VA
#   ② Sv39 页错误（页只读、无 W）  sd  0x4000_2000  ⇒ cause 15, mtval = 故障 VA
#   ③ 非法指令（未实现 CSR）       csrr a0, 0xfff   ⇒ cause  2, mtval = 指令字
#   ④ 非法指令（保留移位编码）     0x4011_1093     ⇒ cause  2, mtval = 指令字
#   ⑤ 非对齐 load（MM=0，页已映射）ld  0x4000_4004 ⇒ cause  4, mtval = 有效地址
#   ⑥ PMP 违规（M 态锁定表项）     lw  0x8000_5000 ⇒ cause  5, mtval = 故障地址
#
# 断言（不只是「有 6 次陷阱」）：
#   * 6 组 (cause, mtval) 的 **mtval 两两不同**（0x40003008 / 0x40002000 / 0xfff02573
#     / 0x40111093 / 0x40004004 / 0x80005000）⇒ 排除「mtval 恒 0」「mtval = cause」
#     「mtval 只填一种东西」这三类退化实现；
#   * ③④ 的 mtval 必须是指令字本身（数据侧地址都是 0x4000_xxxx，不会混）；
#   * ② 之前先做一次同一 VA 的 **合法 load**：读到 0x0123_4567_6A5B_4C3D 才证明
#     「页表走通了、只是 W 权限被拒」，而不是「所有翻译都报 13/15」；
#   * ①②⑤ 三个 VA 都落在同一页表（同一 root/L1/L0），只差 L0 索引与 MM 位；
#   * ③ 的目的寄存器 a0 必须仍为 0（非法指令不得写 rd）；
#   * mepc#1 = ①那条 ld 的地址（trap 精确）。
#
# 口径（实测过，见 README「踩过的口径」）：
#   * mtval 抑制位：本实现**没有**（menvcfg 掩码只建模 STCE/PBMTE/CB*/FIOM，
#     mxstatus 位表无此位，R3S1 也无此定义）⇒ 本用例不含「抑制后 mtval=0」子项，
#     README 记录为「不支持」，不假造。
#   * 非对齐 vs 翻译的先后：本用例只在**已映射页**上测非对齐（两侧都判 cause 4）。
#     若用未映射 VA，RTL 在 EX 级先判对齐（cause 4）、ISS 在 loadMem 里先翻译
#     （cause 13）——这是两侧已有分歧，不在本用例里当作断言（README 记录）。
#   * M 态 + mstatus.MPRV/MPP=S 走数据侧翻译（R3S1 §3.1.6.3）：这样 trap 仍进
#     M 态（M 态异常不可委托），只需要 mcause/mtval 一套 M 态 CSR。
#   * 页表走查是 **S 态隐式读**（R3S1 §3.7.2），必须先配一条放行 RAM 的 PMP
#     表项，否则走查本身先报 cause 5（第一版实测：mtval 仍是 VA，但 cause 是 5）。
#   * ⑥ 的 mtval 在无翻译路径上取：本核 PMP access fault 的 tval 是「触发访问的
#     地址」，M 态不翻译时 VA==PA，因此不能据此断言「PA 语义」（README 记录）。
#   * 页表项一律 A=D=1：避免硬件 A/D 回写引入额外 store 通路。
#
# 汇编器见 ../common/mini_asm.py（远端节点 无 riscv 工具链；缺的指令用 .word 直接编）。
# @spec-ref: spec/ip/exceptions.md §2.5（R3S1 表 5.2：mtval 更新规则，PDF p73）
# @spec-ref: spec/ip/exceptions.md §2.7（非对齐 vs 访问错误的判定次序）
# @spec-ref: spec/ip/exceptions.md §4.2 U-E3（表 5.2 未覆盖的 cause 的 mtval 未定义）
# @spec-ref: R3S1 §3.1.6.3（MPRV）、§5.2.1（异常响应）、§6.4（PMP）
# =============================================================================
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "common"))
from mini_asm import (  # noqa: E402
    Asm, REG, SIG_BASE, TOHOST, enc_i, enc_s, write_elf, write_hex,
)

# ── 页表 / 数据页的物理地址（都在 1 MiB RAM 内，且不与 sig/tohost 重叠）──────
ROOT_PA = 0x8000_4000
L1_PA = 0x8000_6000
L0_PA = 0x8000_7000
DATA_PA = 0x8000_5000           # 被 VA 0x4000_2000 映射的 4 KiB 页（也是 PMP 拒绝页）
MIS_PA = 0x8000_9000            # 被 VA 0x4000_4000 映射的 4 KiB 页

# ── 被测 VA（同一 root[1] → L1[0] → L0，只差 L0 索引）────────────────────────
VA_PF_LOAD = 0x4000_3008        # L0[3] = 0（无效 PTE）
VA_PF_STORE = 0x4000_2000       # L0[2] = V|R|A|D（只读叶）
VA_MIS = 0x4000_4004            # L0[4] = V|R|W|A|D（可写叶，但地址非对齐）

GUARD = 0x0123_4567_6A5B_4C3D   # 经 VA_PF_STORE 合法读到的数据（页走的证据）

# ── 页表项常量（PA 都在 32 bit 内，li 零扩展即可）────────────────────────────
PTE_ROOT1 = ((L1_PA >> 12) << 10) | 0x1                  # 非叶，指向 L1
PTE_L1_0 = ((L0_PA >> 12) << 10) | 0x1                   # 非叶，指向 L0
PTE_L0_2 = ((DATA_PA >> 12) << 10) | 0xC3                # V|R|A|D 叶（无 W）
PTE_L0_4 = ((MIS_PA >> 12) << 10) | 0xCF                 # V|R|W|A|D 叶

MPRV_MPP_S = 0x2_0800                                    # MPRV | MPP=S
MSTATUS_CLR = 0x2_1800                                   # MPRV | MPP 掩码
MPP_M = 0x1800

ILL_CSR = 0xFFF0_2573                                    # csrrs a0, 0xfff, x0
ILL_SHIFT = 0x4011_1093                                  # funct6=010000 的 slli

# ── PMP（M 态也需要表项：页表走查是 S 态隐式读，未命中即被拒）───────────────
# entry0：4 KiB NAPOT @ DATA_PA，L=1、R=W=X=0 ⇒ 拒绝（含 M 态）
# entry1：1 MiB NAPOT @ 0x8000_0000，L=1、RWX     ⇒ 放行 RAM（含走查）
# 编号小者优先 ⇒ entry0 的 4 KiB 覆盖 entry1 的 1 MiB。
PMP_ADDR0 = DATA_PA >> 2                                 # 0x2000_1400
PMP_ADDR1 = (0x8000_0000 >> 2) | ((0x10_0000 >> 3) - 1)  # 0x2001_FFFF
PMP_CFG_INIT = 0x9F00                                    # byte0=OFF，byte1=NAPOT|RWX|L
PMP_CFG_DENY = 0x9F98                                    # byte0=NAPOT|--|L（拒绝）


def sw(rs2, off, rs1):
    return enc_s(0x23, 2, rs1, rs2, off)


def lw(rd, off, rs1):
    return enc_i(0x03, 2, rd, rs1, off)


def nop(a):
    a.addi("zero", "zero", 0)


def slli(rd, rs1, shamt):
    return enc_i(0x13, 1, rd, rs1, shamt)


def orr(rd, rs1, rs2):
    return (REG[rs2] << 20) | (REG[rs1] << 15) | (0x6 << 12) | (REG[rd] << 7) | 0x33


def set_mprv(a):
    """开 MPRV + MPP=S，并留出 CSR 排空（EX 级写、下一条才可见）。

    必须**先清 MPP 再置位**：本核复位后 mstatus.MPP=3（实测 ISS
    `mstatus=0xa00001900`），直接 `csrs 0x20800` 会把 MPP 或成 3 ⇒ 数据侧仍按
    M 态访问、翻译根本不发生（第一版就是这么错的，见 README「踩过的口径」）。
    """
    a.li("t2", MSTATUS_CLR)
    a.csrc("mstatus", "t2")
    a.li("t2", MPRV_MPP_S)
    a.csrs("mstatus", "t2")
    nop(a)
    nop(a)


def build():
    a = Asm()

    a.label("_start")
    a.la("t0", "trap_handler")
    a.csrw("mtvec", "t0")
    a.la_abs("tp", SIG_BASE)                 # signature 基址
    a.li("s10", 0)                           # trap 计数
    a.li("a0", 0)                            # ③ 的目的寄存器，必须保持 0
    a.li("t2", 0x8000)
    a.csrc("mxstatus", "t2")                 # MM=0（⑤ 要报非对齐例外）
    nop(a)
    nop(a)

    # ── PMP：先把 entry1 放行 RAM，否则页表走查（S 态隐式读）会被拒 ────────
    a.li("t3", PMP_ADDR0)
    a.csrw("pmpaddr0", "t3")
    a.li("t3", PMP_ADDR1)
    a.csrw("pmpaddr1", "t3")
    a.li("t3", PMP_CFG_INIT)
    a.csrw("pmpcfg0", "t3")                  # entry0 = OFF（稍后再置成拒绝）

    # ── 页表与数据页（M 态、无翻译）────────────────────────────────────────
    a.la_abs("t0", ROOT_PA)
    a.li("t3", PTE_ROOT1)
    a.sd("t3", 8, "t0")                      # root[1] → L1
    a.la_abs("t0", L1_PA)
    a.li("t3", PTE_L1_0)
    a.sd("t3", 0, "t0")                      # L1[0] → L0
    a.la_abs("t0", L0_PA)
    a.li("t3", PTE_L0_2)
    a.sd("t3", 16, "t0")                     # L0[2] 只读叶 → DATA_PA
    a.sd("zero", 24, "t0")                   # L0[3] 显式写 0（无效 PTE）
    a.li("t3", PTE_L0_4)
    a.sd("t3", 32, "t0")                     # L0[4] 可写叶 → MIS_PA

    a.la_abs("t0", DATA_PA)
    a.li("t3", GUARD & 0xFFFF_FFFF)          # 低 32 bit（<0x8000_0000，零扩展）
    a.sd("t3", 0, "t0")
    a.li("t3", GUARD >> 32)
    a.word(sw("t3", 4, "t0"))                # 高 32 bit → 64 bit 小端常量

    # ── 打开 Sv39：satp.MODE=8 在位 63（li 只装 32 bit ⇒ slli 造高位再 or）──
    a.li("t2", 0x8)
    a.word(slli("t2", "t2", 60))             # MODE=Sv39 → bit63
    a.li("t3", ROOT_PA >> 12)
    a.word(orr("t2", "t2", "t3"))
    a.csrw("satp", "t2")
    a.sfence_vma()
    nop(a)
    nop(a)

    # ── ① load 页错误：L0[3] 无效 PTE ⇒ cause 13，mtval = VA ───────────────
    a.li("a1", VA_PF_LOAD)
    set_mprv(a)
    a.label("pf_load")
    a.ld("a6", 0, "a1")                      # trap#1
    a.mv("a2", "t5")
    a.mv("a3", "t4")
    a.mv("s8", "t6")                         # mepc#1

    # ── ② store 页错误：只读叶 ⇒ cause 15，mtval = VA ─────────────────────
    a.li("a1", VA_PF_STORE)
    set_mprv(a)
    a.ld("s9", 0, "a1")                      # 护栏：同页合法 load（必须成功）
    a.sd("s9", 0, "a1")                      # trap#2（W 权限被拒）
    a.mv("a4", "t5")
    a.mv("a5", "t4")

    # ── ③ 非法指令（未实现 CSR）⇒ cause 2，mtval = 指令字 ─────────────────
    a.csrr("a0", 0xFFF)                      # trap#3
    a.mv("s0", "t5")
    a.mv("s1", "t4")

    # ── ④ 非法指令（保留移位编码）⇒ cause 2，mtval = 指令字 ────────────────
    a.word(ILL_SHIFT)                        # trap#4
    a.mv("s2", "t5")
    a.mv("s3", "t4")

    # ── ⑤ 非对齐 load（页已映射，MM=0）⇒ cause 4，mtval = 有效地址 ────────
    a.li("a1", VA_MIS)
    set_mprv(a)
    a.ld("a6", 0, "a1")                      # trap#5
    a.mv("s4", "t5")
    a.mv("s5", "t4")

    # ── ⑥ PMP 违规：entry0 覆盖 DATA_PA 这 4 KiB（L=1、无 R/W/X）⇒ cause 5 ─
    #    同一物理页在 ② 已被合法读过（slot12 = GUARD），所以「这次读被拒」只
    #    可能来自 PMP；entry1 的 1 MiB 放行表项编号更大 ⇒ 优先级更低。
    a.la_abs("t0", DATA_PA)
    a.li("t3", PMP_CFG_DENY)
    a.csrw("pmpcfg0", "t3")
    nop(a)
    nop(a)
    a.label("pmp_deny")
    a.word(lw("a6", 0, "t0"))                # trap#6
    a.mv("s6", "t5")
    a.mv("s7", "t4")

    # ── signature：16 × 64 bit ─────────────────────────────────────────────
    a.sd("a2", 0, "tp")                      #  0 cause#1 = 13（load 页错误）
    a.sd("a3", 8, "tp")                      #  1 tval#1  = VA_PF_LOAD
    a.sd("a4", 16, "tp")                     #  2 cause#2 = 15（store 页错误）
    a.sd("a5", 24, "tp")                     #  3 tval#2  = VA_PF_STORE
    a.sd("s0", 32, "tp")                     #  4 cause#3 = 2（非法 CSR）
    a.sd("s1", 40, "tp")                     #  5 tval#3  = ILL_CSR
    a.sd("s2", 48, "tp")                     #  6 cause#4 = 2（保留移位编码）
    a.sd("s3", 56, "tp")                     #  7 tval#4  = ILL_SHIFT
    a.sd("s4", 64, "tp")                     #  8 cause#5 = 4（非对齐 load）
    a.sd("s5", 72, "tp")                     #  9 tval#5  = VA_MIS
    a.sd("s6", 80, "tp")                     # 10 cause#6 = 5（PMP load 拒绝）
    a.sd("s7", 88, "tp")                     # 11 tval#6  = PMP_PA
    a.sd("s9", 96, "tp")                     # 12 护栏：经只读页读到的数据
    a.sd("s10", 104, "tp")                   # 13 trap 次数 = 6
    a.sd("s8", 112, "tp")                    # 14 mepc#1 = pf_load 地址
    a.sd("a0", 120, "tp")                    # 15 a0 = 0（非法 CSR 未写回）

    a.label("pass")
    a.la_abs("t0", TOHOST)
    a.li("t1", 1)
    a.sd("t1", 0, "t0")
    a.label("halt")
    a.jal("zero", "halt")

    # ── trap handler ───────────────────────────────────────────────────────
    #   记现场 → 清 MPRV、MPP 置回 M（否则 mret 会落到 S 态）→ mepc+4 → mret。
    #   clobber：t3/t4/t5/t6/s11；t4/t5/t6 保留给调用点取 (mtval/mcause/mepc)。
    a.label("trap_handler")
    a.csrr("t5", "mcause")
    a.csrr("t6", "mepc")
    a.csrr("t4", "mtval")
    a.addi("s10", "s10", 1)
    a.li("t3", MSTATUS_CLR)
    a.csrc("mstatus", "t3")
    a.li("t3", MPP_M)
    a.csrs("mstatus", "t3")
    a.addi("s11", "t6", 4)
    a.csrw("mepc", "s11")
    a.mret()

    return a.assemble(), a.labels


def main():
    words, labels = build()
    hexp = os.path.join(HERE, "m2_mtval.hex")
    elfp = os.path.join(HERE, "m2_mtval.elf")
    write_hex(words, hexp)
    write_elf(words, elfp)
    for k in sorted(labels):
        print("  %-14s 0x%08x" % (k, labels[k]))
    print("words: %d (%d B)" % (len(words), 4 * len(words)))
    print("wrote %s" % hexp)
    print("wrote %s" % elfp)


if __name__ == "__main__":
    main()
