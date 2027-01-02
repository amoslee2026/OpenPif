#!/usr/bin/env python3
# =============================================================================
# m3_mprv —— mstatus.MPRV 正向数据侧翻译 / MXR 语义 / mret 清 MPRV（M3）
#
#   T1  MPRV=1、MPP=S、satp=Sv39、MXR=0：ld VA_A → DATA_PA 的 magic
#       （m2_mtval 只证了「MPRV 下能报页错」，本用例证明「能真正翻译到 PA」）
#   T2  同配置 sd 新值到 VA_A → ld VA_A 读回；MPRV=0 下按物理地址读 DATA_PA
#       ⇒ 三者一致 ⇒ 写落在 PA，不是写进 VA 的恒等地址
#   T3  MXR=0 时 ld VA_B（X-only 页）⇒ cause 13、mtval = VA_B
#   T4  MXR=1 重试同一 ld ⇒ 读到 XONLY_PA 的 magic（MXR 只放宽 load）
#   T5  mret 到 S（MPP=S）⇒ S 态 csrr mstatus 被拒（mstatus 是 M-only CSR，
#       cause 2 进 M 态 handler）⇒ handler 读到的 mstatus.MPRV 必须为 0
#       （A-37）；回到 S 态 ld VA_A 仍读到 T2 的新值（S 态翻译照常工作）
#
# 断言（16 × 64 bit signature，全部可失败）：
#   sig[0] = 0x0000_0000_1122_3344   T1 经 VA 翻译读到的 DATA_PA magic
#   sig[1] = 0x0000_0000_5566_7788   T2 经 VA 读回的新值
#   sig[2] = 0x0000_0000_5566_7788   T2 MPRV=0 时按 PA 读到的新值
#   sig[3] = 13                      T3 load page fault（X-only 页、MXR=0）
#   sig[4] = 0x0000_0000_4000_1000   T3 mtval = 故障 VA_B
#   sig[5] = 0x0000_0000_5A5A_1234   T4 MXR=1 后读到的 XONLY_PA magic
#   sig[6] = 0                       T5 mret 后 mstatus.MPRV 位（A-37 清零）
#   sig[7] = 0x0000_0000_5566_7788   T5 S 态经 VA_A 读到的值
#   sig[8] = 2                       trap 总数：1 次页错 + 1 次 S 态 mstatus
#   sig[9..15] = 0
#
# 为什么要用 sstatus 之外的办法看 MPRV：mstatus(0x300) 的地址位 [9:8]=2'b11，
#   只有 M 态可访问；S 态 `csrr mstatus` 是非法指令（cause 2）。sstatus 的投影
#   又不含 MPRV。因此 T5 让 S 态 `csrr mstatus` 触发非法指令 trap 进 M 态，
#   由 handler 在 M 态读 mstatus 取 MPRV 位 —— 位置仍是「mret 之后的 S 态」，
#   断言仍然成立（README「踩过的口径」记录）。
#
# 口径（实测/规范依据见 README）：
#   * 页表项一律 A=D=1：避免硬件 A/D 回写引入额外 store 通路（与 m2_mtval 同）。
#   * PMP 必须先放行 RAM：页表走查是 S 态隐式读，且 T5 的 sig/tohost 写发生在
#     S 态；entry0 = 1 MiB NAPOT RWX（L=0）覆盖 0x8000_0000..0x800F_FFFF。
#   * 复位后 mstatus.MPP=3（M），set_mprv 必须先清 MPRV/MPP 再置位（m2_mtval
#     踩过：直接 csrs 会把 MPP 或成 3，翻译根本不发生）。
#   * sig/tohost 的写在 S 态、关掉 satp 之后按物理地址做：MPRV=1 时 M 态的
#     每个数据访问都会被翻译，直接用绝对 PA 写 sig 会变成「拿 PA 当 VA」。
#
# 汇编器见 ../common/mini_asm.py（远端节点 无 riscv 工具链；缺的 slli/srli/or 用
# .word 直接编）。
# @spec-ref: R3S1 §3.1.6.3（MPRV：M 态数据访问按 MPP 翻译，取指不受影响）
# @spec-ref: R3S1 §4.3.1（mstatus.MXR：执行权限可满足 load）
# @spec-ref: rtl/core/openpif_csr.sv:1264（A-37：mret 在新特权级低于 M 时清 MPRV）
# @spec-ref: R3S1 §3.7.2（页表走查是 S 态隐式读，要过 PMP）
# =============================================================================
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "common"))
from mini_asm import (  # noqa: E402
    Asm, REG, SIG_BASE, TOHOST, enc_i, write_elf, write_hex,
)

# ── 物理地址（1 MiB RAM @0x8000_0000；避开 sig 0x1000 / tohost 0x2000 与
#    m2_mtval 用过的 0x4000/0x5000/0x6000/0x7000/0x9000 页）────────────────────
ROOT_PA = 0x8000_C000
L1_PA = 0x8000_D000              # root[1] → L1（被测 VA 0x4000_xxxx 链）
L0_PA = 0x8000_E000
L1_CODE_PA = 0x8000_8000         # root[2] → L1（S 态代码/sig/tohost 的恒等映射）
L0_CODE_PA = 0x8000_A000
DATA_PA = 0x8000_3000            # VA_A 映射的 4 KiB 页（V|R|W 叶）
XONLY_PA = 0x8000_B000           # VA_B 映射的 4 KiB 页（V|X 叶，R=W=0）

# ── 被测 VA：同一 root[1] → L1[0] → L0，只差 L0 索引 ────────────────────────
VA_A = 0x4000_0000               # L0[0] → DATA_PA（可读写）
VA_B = 0x4000_1000               # L0[1] → XONLY_PA（只执行）

DATA_MAGIC = 0x1122_3344         # DATA_PA 预置值（< 2^31 ⇒ li 零扩展）
XONLY_MAGIC = 0x5A5A_1234        # XONLY_PA 预置值
NEW_VALUE = 0x5566_7788           # T2 经 VA_A 写入的新值

# ── 页表项（PA 都在 32 bit 内，li 零扩展即可）───────────────────────────────
PTE_ROOT1 = ((L1_PA >> 12) << 10) | 0x1           # 非叶：V → L1
PTE_L1_0 = ((L0_PA >> 12) << 10) | 0x1            # 非叶：V → L0
PTE_L0_0 = ((DATA_PA >> 12) << 10) | 0xC7         # V|R|W|A|D 叶（无 X）
PTE_L0_1 = ((XONLY_PA >> 12) << 10) | 0xC9        # V|X|A|D 叶（R=W=0）
# S 态要取指（0x8000_0000 代码页）并写 sig/tohost，故把 0x8000_0000 起的三个页
# **恒等映射**：VPN[2] = 2 起一条独立的三级链，避免与 0x4000_xxxx 那条混用。
#
# 2026-11-26 更正：L0C[1]/L0C[2] 未随 harness retarget 一起改成恒等映射
#   （mini_asm 已 retarget 为 SIG_BASE=0x8000_2000 / TOHOST=0x8000_1000），
#   旧式写法把 **VA 0x8000_1000** 映射到 PA 0x8000_2000、**VA 0x8000_2000**
#   映射到 PA 0x8000_1000（即一条反向映射）。于是 S 态写 signature
#   0x8000_2000 → 实际落到 tohost 页 ⇒ harness 看到 tohost=0x11223344
#   （= sig[0] 的 DATA_MAGIC），用例判 FAIL。
#   恒等映射后：VA 0x8000_1000 → PA 0x8000_1000（tohost），
#               VA 0x8000_2000 → PA 0x8000_2000（signature），与 PTE_L0C_0 一致。
PTE_ROOT2 = ((L1_CODE_PA >> 12) << 10) | 0x1      # 非叶：V → L1_CODE
PTE_L1C_0 = ((L0_CODE_PA >> 12) << 10) | 0x1      # 非叶：V → L0_CODE
PTE_L0C_0 = ((0x8000_0000 >> 12) << 10) | 0xCB    # 代码页 V|R|X|A|D（恒等）
PTE_L0C_1 = ((TOHOST >> 12) << 10) | 0xC7         # tohost 页 V|R|W|A|D（恒等）
PTE_L0C_2 = ((SIG_BASE >> 12) << 10) | 0xC7       # sig 页 V|R|W|A|D（恒等）

MPRV_MPP_S = 0x2_0800            # MPRV(17) | MPP=S(11:12=01)
MSTATUS_CLR = 0x2_1800           # MPRV | MPP 掩码
MPRVMASK = 0x2_0000
MXRmask = 0x8_0000
MPP_M = 0x1800

# ── PMP：entry0 = 1 MiB NAPOT RWX（L=0），覆盖整个 RAM ──────────────────────
# 走查（S 态隐式读）与 T5 在 S 态写 sig/tohost 都需要这条放行。
PMP_ADDR0 = (0x8000_0000 >> 2) | ((0x10_0000 >> 3) - 1)   # 0x2001_FFFF
PMP_CFG0 = 0x1F                                            # NAPOT | RWX，L=0


def orr(rd, rs1, rs2):
    return (REG[rs2] << 20) | (REG[rs1] << 15) | (0x6 << 12) | (REG[rd] << 7) | 0x33


def nop(a):
    a.addi("zero", "zero", 0)


def set_mprv(a):
    """MPRV=1 + MPP=S，留 CSR 排空（EX 级写、下一条才可见）。

    先清后置：复位 mstatus.MPP=3（M），只 csrs 0x20800 会把 MPP 或成 3，
    EffectivePriv 仍是 M ⇒ 翻译不发生（m2_mtval README 口径 2）。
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
    a.la_abs("tp", SIG_BASE)
    a.li("s10", 0)                           # trap 计数

    # MXR=0（T3 要页错）；同时清掉复位后的 MPRV/MPP 残值
    a.li("t2", MXRmask)
    a.csrc("mstatus", "t2")
    a.li("t2", MSTATUS_CLR)
    a.csrc("mstatus", "t2")
    nop(a)
    nop(a)

    # ── PMP：先放行 RAM，否则页表走查先撞 cause 5 ───────────────────────────
    a.li("t3", PMP_ADDR0)
    a.csrw("pmpaddr0", "t3")
    a.li("t3", PMP_CFG0)
    a.csrw("pmpcfg0", "t3")
    nop(a)

    # ── 页表（M 态、无翻译）────────────────────────────────────────────────
    a.la_abs("t0", ROOT_PA)
    a.li("t3", PTE_ROOT1)
    a.sd("t3", 8, "t0")                      # root[1] → L1
    a.la_abs("t0", L1_PA)
    a.li("t3", PTE_L1_0)
    a.sd("t3", 0, "t0")                      # L1[0] → L0
    a.la_abs("t0", ROOT_PA)
    a.li("t3", PTE_ROOT2)
    a.sd("t3", 16, "t0")                     # root[2] → L1_CODE（恒等映射链）
    a.la_abs("t0", L1_CODE_PA)
    a.li("t3", PTE_L1C_0)
    a.sd("t3", 0, "t0")                      # L1C[0] → L0_CODE
    a.la_abs("t0", L0_CODE_PA)
    a.li("t3", PTE_L0C_0)
    a.sd("t3", 0, "t0")                      # 代码页（S 态取指）
    a.li("t3", PTE_L0C_1)
    a.sd("t3", 8, "t0")                      # sig 页
    a.li("t3", PTE_L0C_2)
    a.sd("t3", 16, "t0")                     # tohost 页

    a.la_abs("t0", L0_PA)
    a.li("t3", PTE_L0_0)
    a.sd("t3", 0, "t0")                      # L0[0] → DATA_PA（R|W）
    a.li("t3", PTE_L0_1)
    a.sd("t3", 8, "t0")                      # L0[1] → XONLY_PA（X only）

    # ── 两个数据页的预置 magic ─────────────────────────────────────────────
    a.la_abs("t0", DATA_PA)
    a.li("t3", DATA_MAGIC)
    a.sd("t3", 0, "t0")
    a.la_abs("t0", XONLY_PA)
    a.li("t3", XONLY_MAGIC)
    a.sd("t3", 0, "t0")

    # ── 打开 Sv39（MODE=8 在位 63：li 只装 32 bit ⇒ slli 造高位再 or）──────
    a.li("t2", 0x8)
    a.word(enc_i(0x13, 1, "t2", "t2", 60))   # slli t2,t2,60 → MODE=Sv39
    a.li("t3", ROOT_PA >> 12)
    a.word(orr("t2", "t2", "t3"))
    a.csrw("satp", "t2")
    a.sfence_vma()
    nop(a)
    nop(a)

    # ── T1：MPRV=1 + MPP=S，ld VA_A ⇒ DATA_PA 的 magic（正向翻译）──────────
    a.li("a1", VA_A)
    set_mprv(a)
    a.ld("s0", 0, "a1")                      # T1

    # ── T2：sd 新值到 VA_A → VA 读回 → MPRV=0 按 PA 读回 ──────────────────
    a.li("t3", NEW_VALUE)
    a.sd("t3", 0, "a1")                      # 写经 VA 翻译落到 DATA_PA
    a.ld("s2", 0, "a1")                      # 经 VA 读回
    a.li("t2", MPRVMASK)
    a.csrc("mstatus", "t2")                  # MPRV=0 ⇒ 后续按物理地址
    nop(a)
    nop(a)
    a.la_abs("t0", DATA_PA)
    a.ld("s1", 0, "t0")                      # 按 PA 读回同一 magic
    set_mprv(a)                              # 恢复 MPRV=1 + MPP=S

    # ── T3：MXR=0，ld VA_B（X-only 页）⇒ cause 13、mtval = VA_B ───────────
    a.li("a1", VA_B)
    a.ld("a6", 0, "a1")                      # trap#1
    a.mv("s3", "t5")                         # mcause
    a.mv("s4", "t4")                         # mtval
    set_mprv(a)                              # trap 返回 M 态后恢复 MPRV/MPP=S

    # ── T4：MXR=1 重试同一地址 ⇒ 读到 XONLY magic ─────────────────────────
    a.li("t2", MXRmask)
    a.csrs("mstatus", "t2")
    nop(a)
    nop(a)
    a.ld("s5", 0, "a1")                      # T4

    # ── T5：mret 到 S（MPP=S），转用 S 侧 handler 观察 MPRV ────────────────
    a.la("t0", "post_s_handler")
    a.csrw("mtvec", "t0")
    a.la("t0", "s_entry")
    a.csrw("mepc", "t0")
    nop(a)
    nop(a)
    a.mret()

    a.label("s_entry")
    a.li("a1", VA_A)
    a.csrr("t0", "mstatus")                  # trap#2：S 态访问 M-only CSR
    # handler 已把 mstatus.MPRV 位存进 s6；本指令 trap 后从 +4 继续
    a.ld("s7", 0, "a1")                      # T5：S 态翻译仍工作

    # ── signature：16 × 64 bit（S 态、satp 仍开，sig/tohost 走恒等映射）───
    a.la_abs("t0", SIG_BASE)
    a.sd("s0", 0, "t0")                      #  0 T1 经 VA 读到的 magic
    a.sd("s2", 8, "t0")                      #  1 T2 经 VA 读回
    a.sd("s1", 16, "t0")                     #  2 T2 按 PA 读回
    a.sd("s3", 24, "t0")                     #  3 T3 cause = 13
    a.sd("s4", 32, "t0")                     #  4 T3 mtval = VA_B
    a.sd("s5", 40, "t0")                     #  5 T4 XONLY magic
    a.sd("s6", 48, "t0")                     #  6 mret 后 MPRV 位 = 0
    a.sd("s7", 56, "t0")                     #  7 T5 S 态经 VA 读到的值
    a.sd("s10", 64, "t0")                    #  8 trap 总数 = 2
    for off in range(72, 128, 8):
        a.sd("zero", off, "t0")              #  9..15 补 0（显式，不依赖初值）

    a.label("pass")
    a.la_abs("t0", TOHOST)
    a.li("t1", 1)
    a.sd("t1", 0, "t0")
    a.label("halt")
    a.jal("zero", "halt")

    # ── M 态 trap handler（T3 的页错）：记现场 → 清 MPRV、MPP=M → mepc+4 ───
    #   必须回到 M：trap 的 MPP 由硬件写成 M，若这里置 MPP=S 就会 mret 进 S，
    #   而 S 态取指要走页表（第一版实测：cause 12 死循环）。MPRV 由调用点重开。
    #   clobber：t3/t4/t5/t6/s11；t4/t5/t6 留给调用点取 (mtval/mcause/mepc)。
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

    # ── S 态之后的 handler（T5 的非法 CSR）：只取 MPRV 位、mepc+4、mret ────
    #   进这里时 MPP 已被 trap 自动写成 S ⇒ mret 回 S；不动 MPRV/MPP。
    a.label("post_s_handler")
    a.csrr("t3", "mstatus")
    a.word(enc_i(0x13, 1, "t3", "t3", 46))   # slli 46：bit17 → bit63
    a.word(enc_i(0x13, 5, "t3", "t3", 63))   # srli 63：只留 MPRV
    a.mv("s6", "t3")
    a.addi("s10", "s10", 1)
    a.csrr("t6", "mepc")
    a.addi("t6", "t6", 4)
    a.csrw("mepc", "t6")
    a.mret()

    return a.assemble(), a.labels


def main():
    words, labels = build()
    hexp = os.path.join(HERE, "m3_mprv.hex")
    elfp = os.path.join(HERE, "m3_mprv.elf")
    write_hex(words, hexp)
    write_elf(words, elfp)
    for k in sorted(labels):
        print("  %-16s 0x%08x" % (k, labels[k]))
    print("words: %d (%d B)" % (len(words), 4 * len(words)))
    print("wrote %s" % hexp)
    print("wrote %s" % elfp)


if __name__ == "__main__":
    main()
