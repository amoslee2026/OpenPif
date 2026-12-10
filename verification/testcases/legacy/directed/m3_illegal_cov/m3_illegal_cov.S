#=============================================================================
# m3_illegal_cov.S —— 两类「RTL 判非法、ISS 曾按合法执行」的保留编码
#
# 目的：把 rtl/core/openpif_core.sv 的 OP / OP-32 译码 default 分支从残差里
# 摘出来（plan/coverage.md §8.3 曾登记为「ISS 缺口，无法构造 lockstep
# 用例」）。ISS 侧现在同样判非法指令（models/iss/internal/cpu/illegal_trap_test.go
# 的 TestReservedOPEncodingsIllegal 是硬门），因此两侧可对拍。
#
# 覆盖点（行号以 rtl/core/openpif_core.sv 当前版本为准）：
#   OP    : funct7=0001000（保留档）→ 走「既不是 0000000/0100000/0000001」
#           的最终 else，d_illegal=1；
#   OP-32 : funct7=0000001、funct3=010（MULH/MULHSU/MULHU 没有 W 形式）
#           → 走 RV64M *W 分支的 default，d_illegal=1。
#
# 判据：两条都必须 trap（mcause=2、mtval=原始编码、mepc=指令地址），
#   trap 后 rd 不被写（x30/x31 仍为 0 → 证明没有执行），handler 跳过 4 字节。
#   signature 与 ISS golden（expected.txt）逐字一致。
#
# 寄存器分配：本文件用 x28..x31（t3..t6）承载操作数/目的寄存器，避免与
#   s0..s3（trap 现场）和 t0/t1（收尾的立即数）冲突。
#
# @spec-ref RISC-V Unpriv 2.1 §2.4/§7（保留编码 → 非法指令）；R3S1 表 3.2
# @spec-ref spec/ip/csr.md（mtval = 原始编码）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0
    li      s0, 0                   # x8  = trap 计数
    li      s1, 0                   # x9  = 最近一次 mcause
    li      s2, 0                   # x18 = 最近一次 mtval
    li      s3, 0                   # x19 = 最近一次 mepc

    li      x28, 0x11               # 操作数 rs1（会被非法编码「读到」但不得写回）
    li      x29, 0x22               # 操作数 rs2
    li      x30, 0                   # 指令 A 的目的寄存器（必须保持 0）
    li      x31, 0                   # 指令 B 的目的寄存器（必须保持 0）

    # ---- A) OP：funct7=0001000（保留），rd=x30, rs1=x28, rs2=x29 -------------
    #      编码 0x11DE0F33
    .word   0x11DE0F33
    sd      s0, 8(tp)               # w1 = 1（trap 计数）
    sd      s1, 24(tp)              # w3 = mcause（=2）
    sd      s2, 32(tp)              # w4 = mtval（=0x11DE0F33）
    sd      s3, 56(tp)              # w7 = mepc（= 本指令地址）

    # ---- B) OP-32：funct7=0000001、funct3=010（保留），rd=x31 ----------------
    #      编码 0x03DE2FBB
    .word   0x03DE2FBB
    sd      s0, 16(tp)              # w2 = 2（trap 计数）
    sd      s1, 40(tp)              # w5 = mcause（=2）
    sd      s2, 48(tp)              # w6 = mtval（=0x03DE2FBB）
    sd      s3, 64(tp)              # w8 = mepc（= 本指令地址）

    # ---- 收尾：rd 未被写 + trap 计数 --------------------------------------
    sd      x30, 72(tp)             # w9  = 0（非法指令不得写 rd）
    sd      x31, 80(tp)             # w10 = 0（同上）
    sd      s0, 0(tp)               # w0  = 2

    li      t0, 2
    bne     s0, t0, .Lfail
    bne     x30, zero, .Lfail
    bne     x31, zero, .Lfail

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

.Lfail:
    li      t0, TOHOST
    li      t1, 0x20000
    or      t1, t1, s0
    sd      t1, 0(t0)
2:  j       2b

# ---------------------------------------------------------------------------
# M 态 trap handler：记录现场、跳过 4 字节故障指令、计数后返回
# ---------------------------------------------------------------------------
m_trap:
    csrr    s1, mcause
    csrr    s2, mtval
    csrr    s3, mepc
    addi    s0, s0, 1
    addi    t0, s3, 4
    csrw    mepc, t0
    mret
