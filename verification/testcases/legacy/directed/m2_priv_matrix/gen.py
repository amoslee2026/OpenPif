#!/usr/bin/env python3
# =============================================================================
# m2_priv_matrix —— M/S/U 特权级切换 + CSR 权限矩阵 + MPRV 定向用例（6 trap）
#
# 覆盖点（每一条都对应一个可失败的 signature 字）：
#   ① M→S：mstatus.MPP=S 后 mret 真的落入 S —— 用 **ecall 的 cause=9** 自证
#      （M 态是 11、U 态是 8；cause 只由「触发时的实际特权级」决定，
#       不依赖 handler 回读 mstatus，故与 MPP 字段互相独立）。
#   ② M→U：S 态 sret（SPP=0）落 U —— 用 **ecall 的 cause=8** 自证。
#   ③ MPIE→MIE：trap 入口 MPIE←MIE、MIE←0；mret 后 MIE←MPIE、MPIE←1。
#   ④ MPRV：M 态 MPRV=1 + MPP=S 时 load 按 S 态权限判定（PMP entry1 无权限
#      ⇒ cause 5 load access fault，mtval=地址）；MPRV=0 时同一地址可读。
#   ⑤ U 态读 M CSR（mepc）⇒ cause 2；U 态读 S CSR（sstatus）⇒ cause 2；
#      S 态写 M CSR（mstatus）⇒ cause 2。
#
# 为什么用 PMP 才能看到 MPRV：MPRV 只影响 load/store 的**保护判定**，
#   而 M2 核里唯一能让「S/U 被拒绝、M 被放行」的机制就是 PMP（L=0 表项对 M
#   放行、对 S/U 按 R/W/X 判定）。因此本用例配两级 TOR：
#     entry0 = OFF
#     entry1 = [0x0000_0000, 0x8000_3000)  RWX  → 取指/signature/tohost 都放行
#     entry2 = [0x8000_3000, 0x8000_4000)  无权限 → 只有 M 态（L=0 旁路）能读
#   （TOR 表项 i 的上界 = pmpaddr[i]、下界 = pmpaddr[i-1]，故第一段必须落在 entry1；
#    PMP 粒度 4 KiB，pmpaddr 的 bit[8:0] 被忽略 ⇒ 边界必须 4 KiB 对齐。）
#   数据字放在 0x8000_3000。若把 entry2 的权限做成 RW，④ 不会 trap → 失配。
#
# trap 记录（每条 1 个 64 bit 字，handler 顺序写到 sig[0..5]）：
#   bit[7:0]   = mcause（低 8 位；本用例无中断，Interrupt 位恒 0）
#   bit[9:8]   = trap 入口的 mstatus.MPP（= 触发时的特权级：M=3/S=1/U=0）
#   bit[10]    = trap 入口的 mstatus.MIE（trap 必须清零 ⇒ 期望 0）
#   bit[11]    = trap 入口的 mstatus.MPIE（= trap 前的 MIE）
#   bit[12]    = trap 入口的 mstatus.MPRV
#   bit[23:13] = mepc & 0x7FF（BASE 相对字节偏移；镜像 < 2 KiB，故等于 mepc-0x8000_0000）
#   bit[63:32] = mtval
#   即每条 trap 的 (cause, mtval, mepc) 三元组 + 触发时特权级都在一个字里。
#   注意：trap 入口 MPP 会被硬件**改写**为触发时的特权级，所以 MPRV 那一条
#   （在 M 态触发）记到的 MPP 是 3（M），它证明 ④ 不是靠「跑到 S 里」才实现的；
#   ④ 的「按 S 判定」证据是 cause=5 + mtval=0x8000_2100（对照组 ⑦ 同址可读）。
#
# signature 布局（16 × 64 bit，与 expected.txt 逐行比对）：
#   sig[0]  T_A 记录字：MPRV load 访问错误（cause 5 / MPP=M / MPRV=1 / tval=0x8000_2100）
#   sig[1]  T_B 记录字：S 态 ecall（cause 9 / MPP=S / MPIE=1）
#   sig[2]  T_C 记录字：S 态写 mstatus（cause 2 / MPP=S / tval=0x30001073）
#   sig[3]  T_D 记录字：U 态 ecall（cause 8 / MPP=U）
#   sig[4]  T_E 记录字：U 态读 mepc（cause 2 / MPP=U / tval=0x34102573）
#   sig[5]  T_F 记录字：U 态读 sstatus（cause 2 / MPP=U / tval=0x10002573）
#   sig[6]  T_A 的 mret 之后的 mstatus（MIE=1←MPIE、MPIE=1、MPP 保持 M、MPRV 保持 1）
#   sig[7]  对照组：MPRV=0 时同一地址读回 0x5a5a5a5a（证明 ④ 是 MPRV 造成的）
#   sig[8]  S 态读到的 sstatus（SIE=1、SPIE=1、SPP=0：mret 只动 M 侧位段）
#   sig[9]  trap 次数 = 6
#   sig[10] U 态两条非法 CSR 读之后 a0 = 0xAA（非法 CSR 不得写回 rd）
#   sig[11..15] 保留 0
#
# 汇编器见 ../common/mini_asm.py（远端节点 无 riscv 工具链）；本用例只用到它的
#   基类能力，andi/srli/slli/or 在本文件里用 enc_i/本地 R 型编码补上（不改 common）。
#
# @spec-ref: spec/ip/csr.md §2.1–§2.3（M/S/U CSR 权限）、§3.1（mret/sret）、§3.2（MPRV）
# @spec-ref: spec/ip/exceptions.md §2.1（trap 五步：MPIE←MIE、MIE←0、MPP←cur）
# @spec-ref: spec/ip/exceptions.md §3.1–§3.5（特权级切换与 mret/sret）
# @spec-ref: spec/design/assumptions.md#A-37（mret：MPP←U、MPRV 按新特权级清 0）
# @spec-ref: spec/ip/memory_model.md §4.1–§4.4（PMP TOR / M 旁路 / S/U 拒绝）
# =============================================================================
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "common"))
from mini_asm import (  # noqa: E402
    Asm, REG, BASE, SIG_BASE, TOHOST, write_elf, write_hex, enc_i,
)

DATA = 0x8000_3000          # PMP entry2 区内（无权限）：仅 M 态可读（4 KiB 对齐）
MAGIC = 0x5A5A_5A5A         # 预置数据字（对照组的期望读值）


def enc_r(op, f3, f7, rd, rs1, rs2):
    """R 型编码（mini_asm 只提供了 I/S/U/J 型）。"""
    return ((f7 & 0x7F) << 25) | (REG[rs2] << 20) | (REG[rs1] << 15) \
        | (f3 << 12) | (REG[rd] << 7) | op


class PrivAsm(Asm):
    """在 mini_asm.Asm 之上补 4 条 handler 需要的 ALU 指令。"""

    def andi(self, rd, rs1, imm):
        self.word(enc_i(0x13, 7, rd, rs1, imm))

    def srli(self, rd, rs1, sh):
        self.word(enc_i(0x13, 5, rd, rs1, sh))

    def slli(self, rd, rs1, sh):
        self.word(enc_i(0x13, 1, rd, rs1, sh))

    def or_(self, rd, rs1, rs2):
        self.word(enc_r(0x33, 6, 0x00, rd, rs1, rs2))


def build():
    a = PrivAsm()

    a.label("_start")
    # ---- 基础设施：mtvec（direct）+ trap 计数/log 指针 + 无委托 ----
    a.la("t0", "trap_entry")
    a.csrw("mtvec", "t0")
    a.la_abs("tp", SIG_BASE)
    a.mv("s6", "tp")                    # log 指针：每 trap 前进 8 B
    a.li("s7", 0)                       # trap 计数
    a.li("t0", 0)
    a.csrw("medeleg", "t0")             # 全部陷阱进 M，便于逐条记录

    # ---- PMP：entry0=OFF；entry1 TOR [0,0x8000_3000) RWX；
    #            entry2 TOR [0x8000_3000,0x8000_4000) 无权限 ----
    #   坑：TOR 表项 i 的**上界**是 pmpaddr[i]、下界是 pmpaddr[i-1]，
    #   所以「覆盖全空间的第一段」必须从 entry1 起（entry0 的上界只有 pmpaddr0）。
    #   第一版把区间写在 entry0/entry1 上（pmpaddr0=0 ⇒ entry0 上界=0），
    #   结果一个表项都不匹配 ⇒ S/U 一律被拒，M+MPRV 也照样吃 cause 7。
    #   第二版边界取了 0x8000_2100（非 4 KiB 对齐）⇒ 被粒度掩码吃成 0x80001000，
    #   tohost 落在区间外，U 态写 tohost 报 cause 7。
    a.li("t0", 0)
    a.csrw("pmpaddr0", "t0")            # entry1 的下界 = 0
    a.li("t0", 0x2000_0C00)             # 0x8000_3000 >> 2（entry1 上界）
    a.csrw("pmpaddr1", "t0")
    a.li("t0", 0x2000_1000)             # 0x8000_4000 >> 2（entry2 上界）
    a.csrw("pmpaddr2", "t0")
    a.li("t0", 0x080F00)                # entry0=OFF，entry1=TOR|RWX，entry2=TOR(无权限)
    a.csrw("pmpcfg0", "t0")

    # ---- 预置数据字（M 态：L=0 表项对 M 旁路，故能写进无权限区）----
    a.li("t1", MAGIC)
    a.la_abs("t0", DATA)
    a.sd("t1", 0, "t0")

    # =====================================================================
    # T_A：MPRV=1 + MPP=S 的 M 态 load ⇒ 按 S 态权限判定 ⇒ cause 5
    #   mstatus 同时置 MIE=1 / MPIE=0：trap 入口应看到 MPIE=1、MIE=0（③ 前半）
    # =====================================================================
    a.li("t0", 0x1800)                  # MPP = 0
    a.csrc("mstatus", "t0")
    a.li("t0", 0x800)                   # MPP = S
    a.csrs("mstatus", "t0")
    a.li("t0", 0x20000)                 # MPRV = 1
    a.csrs("mstatus", "t0")
    a.li("t0", 0x8)                     # MIE = 1
    a.csrs("mstatus", "t0")
    a.li("t0", 0x80)                    # MPIE = 0
    a.csrc("mstatus", "t0")
    a.la_abs("t0", DATA)
    a.label("mprv_ld")
    a.ld("a0", 0, "t0")                 # ← T_A（若 RTL 不做 MPRV/PMP，则正常读到 MAGIC）

    a.csrr("a1", "mstatus")             # ③ 后半：mret 后 MIE←MPIE=1、MPIE←1
    a.sd("a1", 48, "tp")                # sig[6]

    # ---- 对照组：MPRV=0，同地址可读（M 态旁路 PMP）----
    a.li("t0", 0x20000)
    a.csrc("mstatus", "t0")             # MPRV = 0
    a.la_abs("t0", DATA)
    a.ld("a2", 0, "t0")
    a.sd("a2", 56, "tp")                # sig[7] = MAGIC

    # =====================================================================
    # ① M→S：MPP=S，MPIE=1（S 态 MIE 链），SIE/SPIE=1 一并置上
    # =====================================================================
    a.li("t0", 0x1800)
    a.csrc("mstatus", "t0")             # MPP = 0
    a.li("t0", 0x800)
    a.csrs("mstatus", "t0")             # MPP = S
    a.li("t0", 0x0022)                  # SIE(1) | SPIE(5)
    a.csrs("mstatus", "t0")
    a.li("t0", 0x80)
    a.csrs("mstatus", "t0")             # MPIE = 1
    a.li("t0", 0x8)
    a.csrs("mstatus", "t0")             # MIE = 1
    a.la("t0", "s_phase")
    a.csrw("mepc", "t0")
    a.mret()

    a.label("s_phase")
    a.csrr("a0", "sstatus")
    a.sd("a0", 64, "tp")                # sig[8]
    a.label("ecall_s")
    a.ecall()                           # T_B：S 态 ecall ⇒ cause 9
    a.label("csrw_mstatus_s")
    a.csrw("mstatus", "zero")           # T_C：S 态写 M CSR ⇒ cause 2

    # =====================================================================
    # ② S→U：SPP=0 的 sret
    # =====================================================================
    a.li("t0", 0x100)
    a.csrc("sstatus", "t0")             # SPP = 0
    a.li("t0", 0x20)
    a.csrs("sstatus", "t0")             # SPIE = 1
    a.la("t0", "u_phase")
    a.csrw("sepc", "t0")
    a.sret()

    a.label("u_phase")
    a.ecall()                           # T_D：U 态 ecall ⇒ cause 8
    a.li("a0", 0xAA)
    a.csrr("a0", "mepc")                # T_E：U 读 M CSR ⇒ cause 2
    a.li("a0", 0xAA)
    a.csrr("a0", "sstatus")             # T_F：U 读 S CSR ⇒ cause 2
    a.sd("a0", 80, "tp")                # sig[10]：非法 CSR 不得写回 rd
    a.sd("s7", 72, "tp")                # sig[9]：trap 次数 = 6

    a.sd("zero", 88, "tp")              # sig[11..15] 保留
    a.sd("zero", 96, "tp")
    a.sd("zero", 104, "tp")
    a.sd("zero", 112, "tp")
    a.sd("zero", 120, "tp")

    a.label("pass")
    a.la_abs("t0", TOHOST)
    a.li("t1", 1)
    a.sd("t1", 0, "t0")                 # U 态写 tohost 也依赖 PMP entry0 的 W
    a.label("halt")
    a.jal("zero", "halt")

    # =====================================================================
    # trap handler（M 态，direct mtvec）：打包现场到 sig[s6] → mepc+4 → mret
    #   clobber：t0/t1/t3/t4/t5/t6 + s7（计数）+ s6（log 指针）
    # =====================================================================
    a.label("trap_entry")
    a.csrr("t5", "mcause")
    a.csrr("t4", "mtval")
    a.csrr("t3", "mstatus")
    a.csrr("t6", "mepc")
    a.addi("s7", "s7", 1)
    a.andi("t0", "t5", 0xFF)            # cause
    a.srli("t1", "t3", 11)
    a.andi("t1", "t1", 3)
    a.slli("t1", "t1", 8)               # MPP << 8
    a.or_("t0", "t0", "t1")
    a.srli("t1", "t3", 3)
    a.andi("t1", "t1", 1)
    a.slli("t1", "t1", 10)              # MIE << 10
    a.or_("t0", "t0", "t1")
    a.srli("t1", "t3", 7)
    a.andi("t1", "t1", 1)
    a.slli("t1", "t1", 11)              # MPIE << 11
    a.or_("t0", "t0", "t1")
    a.srli("t1", "t3", 17)
    a.andi("t1", "t1", 1)
    a.slli("t1", "t1", 12)              # MPRV << 12
    a.or_("t0", "t0", "t1")
    a.slli("t1", "t4", 32)              # mtval << 32
    a.or_("t0", "t0", "t1")
    a.andi("t2", "t6", 0x7FF)           # mepc 的低 11 位 = BASE 相对字节偏移
    a.slli("t2", "t2", 13)              # （BASE=0x8000_0000，低 11 位全 0；镜像 < 2 KiB）
    a.or_("t0", "t0", "t2")
    a.sd("t0", 0, "s6")
    a.addi("s6", "s6", 8)
    a.addi("t6", "t6", 4)               # 跳过故障指令（含 ecall）
    a.csrw("mepc", "t6")
    a.mret()

    return a.assemble(), a.labels


def main():
    words, labels = build()
    hexp = os.path.join(HERE, "m2_priv_matrix.hex")
    elfp = os.path.join(HERE, "m2_priv_matrix.elf")
    write_hex(words, hexp)
    write_elf(words, elfp)
    for k in sorted(labels):
        print("  %-16s 0x%08x" % (k, labels[k]))
    print("words: %d (%d B)" % (len(words), 4 * len(words)))
    print("wrote %s" % hexp)
    print("wrote %s" % elfp)


if __name__ == "__main__":
    main()
