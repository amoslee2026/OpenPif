# =============================================================================
# m6_fp_fmul_b2b.S —— fmul.d 背靠背写回同一端口 / 同一架构寄存器
#
# 目的：在**连续发射**（无气泡）的形态下钉住 FPU 乘法流水线 + 写回口：
#   ① 8 次**完全依赖**的 `fmul.d f2, f2, f1`（每条都读上一条刚写的 rd ⇒ 写回
#      → 旁路 → 下一次发射的最短路径）；
#   ② 4 条**彼此依赖**但 rd 各不相同的 `fmul.d`（冲写回口的 tag/序号比对）；
#   ③ 源寄存器在整段过程中不得被写坏（f0/f1 原值回读）。
#   本用例对应 `FpuIter2` 的延迟位宽口径：迭代类运算的完成延迟必须按**实际
#   迭代次数**编码，不能截断在一个过窄的计数位上（否则 b2b 写回会错序/丢写）。
#
# 覆盖点：
#   P1 依赖链 4 次后 = 24.0（0x4038_0000_0000_0000）；
#   P2 依赖链再 4 次后 = 384.0（0x4078_0000_0000_0000）；
#   P3 4 条独立-依赖链 = 3.0 / 6.0 / 12.0 / 24.0；
#   P4 f0=1.5、f1=2.0 原值未变；
#   P5 全程精确运算 ⇒ `fcsr.fflags[4:0] == 0`。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/isa.md（F/D 扩展：fmul 的 IEEE-754 语义与舍入）
#   @spec-ref spec/design/mas_factor.md（FMAU/FALU 写回口与迭代延迟，`FpuIter2` 位宽）
#   @scope-ref spec/ip/scope.md#2（第三章 指令集：RV64F/D 在 M2）
#
# signature：
#   w0/w1 = P1/P2 依赖链结果   w2..w5 = P3 四条结果   w6/w7 = f0/f1 原值
#   w8    = fcsr 读回（期望低 5 位为 0）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,     0x80002000
    .equ TOHOST,  0x80001000
    .equ FCSR,    0x003

    .equ ERR_P1, 1
    .equ ERR_P2, 2
    .equ ERR_P3, 3
    .equ ERR_P4, 4
    .equ ERR_P5, 5
    .equ ERR_TRAP, 0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0

    li      t0, 0x6000                 # mstatus.FS = Dirty（FS=Off 时 D 指令非法）
    csrs    mstatus, t0
    csrw    FCSR, zero                 # 清 fflags/frm

    li      t0, 0x3ff8000000000000     # 1.5
    fmv.d.x f0, t0
    li      t0, 0x4000000000000000     # 2.0
    fmv.d.x f1, t0

    # ---- P1/P2：同一 rd 的 8 级依赖链（b2b 写回同口）----
    fmul.d  f2, f0, f1                 # 3
    fmul.d  f2, f2, f1                 # 6
    fmul.d  f2, f2, f1                 # 12
    fmul.d  f2, f2, f1                 # 24
    fsd     f2, 0(tp)                  # w0
    fmul.d  f2, f2, f1                 # 48
    fmul.d  f2, f2, f1                 # 96
    fmul.d  f2, f2, f1                 # 192
    fmul.d  f2, f2, f1                 # 384
    fsd     f2, 8(tp)                  # w1

    # ---- P3：4 条依赖链、rd 各不相同 ----
    fmul.d  f10, f0, f1                # 3
    fmul.d  f11, f10, f1               # 6
    fmul.d  f12, f11, f1               # 12
    fmul.d  f13, f12, f1               # 24
    fsd     f10, 16(tp)                # w2
    fsd     f11, 24(tp)                # w3
    fsd     f12, 32(tp)                # w4
    fsd     f13, 40(tp)                # w5

    # ---- P4/P5 ----
    fsd     f0, 48(tp)                 # w6
    fsd     f1, 56(tp)                 # w7
    csrr    t1, FCSR
    sd      t1, 64(tp)                 # w8

    ld      t2, 0(tp)
    li      t3, 0x4038000000000000     # 24.0
    bne     t2, t3, err_p1
    ld      t2, 8(tp)
    li      t3, 0x4078000000000000     # 384.0
    bne     t2, t3, err_p2

    ld      t2, 16(tp)
    li      t3, 0x4008000000000000     # 3.0
    bne     t2, t3, err_p3
    ld      t2, 24(tp)
    li      t3, 0x4018000000000000     # 6.0
    bne     t2, t3, err_p3
    ld      t2, 32(tp)
    li      t3, 0x4028000000000000     # 12.0
    bne     t2, t3, err_p3
    ld      t2, 40(tp)
    li      t3, 0x4038000000000000     # 24.0
    bne     t2, t3, err_p3

    ld      t2, 48(tp)
    li      t3, 0x3ff8000000000000     # 1.5
    bne     t2, t3, err_p4
    ld      t2, 56(tp)
    li      t3, 0x4000000000000000     # 2.0
    bne     t2, t3, err_p4

    li      t3, 0x1f
    and     t2, t1, t3
    bnez    t2, err_p5

    # ---- PASS ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

    .balign 4
err_p1:
    li      a0, ERR_P1
    j       fail
err_p2:
    li      a0, ERR_P2
    j       fail
err_p3:
    li      a0, ERR_P3
    j       fail
err_p4:
    li      a0, ERR_P4
    j       fail
err_p5:
    li      a0, ERR_P5
    j       fail
err_trap:
    li      a0, ERR_TRAP
fail:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

    .balign 4
m_trap:
    csrr    t5, mcause
    sd      t5, 72(tp)
    j       err_trap
