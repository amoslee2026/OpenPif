# =============================================================================
# m6_int_mip13.S —— mip.LCOFIP(bit13)：软件不可写、但 HPM/计数器溢出可置位
#
# 目的：钉住 `mip` 第 13 位（LCOFIP，计数器溢出中断 pending）的两条正交语义：
#   ① `mip` 的**软件可写位**只有 SSIP/STIP/SEIP（`MIP_SW_WMASK`），bit13 由硬件
#      置位 ⇒ 软件写 MUST 被忽略（读回 0）；
#   ② 计数器溢出（`mxstatus.OFINT=1` 且 `mcycle` 溢出）MUST 把 bit13 置 1，
#      且该位**不能**靠写 `mip` 清除，只能靠重写 `mhpmevent3..` 清掉粘滞位。
#
# 覆盖点：
#   P1 写 `mip = 0x2000` → 读回 bit13 MUST 仍为 0；
#   P2 对照：写 `mip = 0x2`（SSIP）→ 读回 bit1 = 1（软件可写位确实生效）；
#   P3 `mxstatus.OFINT=1` + `mcycle = 0xFFFF_FFFF_FFFF_FFFF` → 若干拍后 `mip[13]`
#      MUST 为 1（`o_lcofi` → 粘滞位 → `mip_comb[13]`）；
#   P4 写 `mip = 0` 不能清除 P3 置的 bit13（MUST 仍为 1）；
#   P5 写 `mhpmevent3 = 0`（0x323）清除粘滞位 → `mip[13]` MUST 回到 0。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/exceptions.md §1.2（中断 cause：LCOFI = 13）
#   @spec-ref spec/ip/csr.md §2（mip 软件可写位 SSIP/STIP/SEIP；其余硬件置位）
#   @spec-ref spec/ip/pmu.md §3.1/§5（计数器溢出 ⇒ LCOFIP；清粘滞位 = 重写 mhpmevent_n）
#   @scope-ref spec/ip/scope.md#2（第五章 异常与中断 / 第十五章 性能监测单元）
#
# signature：
#   w0 = P1 写后 mip      w1 = P2 写后 mip      w2 = P3 溢出后 mip
#   w3 = P4 清后 mip      w4 = P5 清粘滞后 mip  w5 = 诊断 mcause
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,     0x80002000
    .equ TOHOST,  0x80001000
    .equ CSR_MXSTATUS, 0x7c0
    .equ CSR_MHPMEVENT3, 0x323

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

    # ---- P1：写 mip[13] 必须无效 ----
    li      t0, 0x2000
    csrw    mip, t0
    csrr    t1, mip
    sd      t1, 0(tp)                  # w0
    li      t2, 0x2000
    and     t3, t1, t2
    bnez    t3, err_p1

    # ---- P2：SSIP 可写（对照）----
    li      t0, 0x2
    csrw    mip, t0
    csrr    t1, mip
    sd      t1, 8(tp)                  # w1
    li      t2, 0x2
    and     t3, t1, t2
    bne     t3, t2, err_p2
    csrw    mip, zero                  # 清 SSIP

    # ---- P3：cycle 计数溢出 ⇒ LCOFIP ----
    li      t0, 0x100                  # mxstatus.OFINT = bit8
    csrs    CSR_MXSTATUS, t0
    li      t0, -1
    csrw    mcycle, t0                 # 下一拍自增即溢出
    nop
    nop
    nop
    nop
    csrr    t1, mip
    sd      t1, 16(tp)                 # w2
    li      t2, 0x2000
    and     t3, t1, t2
    beqz    t3, err_p3

    # ---- P4：写 mip 不能清 LCOFIP ----
    csrw    mip, zero
    csrr    t1, mip
    sd      t1, 24(tp)                 # w3
    li      t2, 0x2000
    and     t3, t1, t2
    beqz    t3, err_p4

    # ---- P5：重写 mhpmevent3 清粘滞位 ----
    csrw    CSR_MHPMEVENT3, zero
    csrr    t1, mip
    sd      t1, 32(tp)                 # w4
    li      t2, 0x2000
    and     t3, t1, t2
    bnez    t3, err_p5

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
    sd      t5, 40(tp)                 # w5
    j       err_trap
