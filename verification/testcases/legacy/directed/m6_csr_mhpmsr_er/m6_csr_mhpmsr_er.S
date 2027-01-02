# =============================================================================
# m6_csr_mhpmsr_er.S —— mhpmsr(0x7F1) / mhpmer(0x7F2) 触发 PC 寄存器往返
#
# 目的：PMU 触发寄存器 `mhpmsr`/`mhpmer`（0x7F1/0x7F2，别名 `mhpmep`）是否存在、
#       是否为两份**独立**存储（不互相别名）、复位是否为 0。
#
# 覆盖点（`spec/ip/pmu.md` §3.11 / §2）：
#   P1 两份寄存器复位值 MUST 都为 0；
#   P2 写 mhpmsr = 0x8000_0000_0000_0140 → 读回逐位相同（触发 PC 是 64 bit 存储）；
#   P3 写 mhpmer = 0x8000_0000_0000_0180 → 读回相同，且 mhpmsr 仍为 P2 的值
#      （证明两份不别名——手册 §15.5 表 15.13 把起始/终止 PC 定为两个 CSR）；
#   P4 再写 mhpmsr 一个新值 → mhpmer 不变（双向独立）。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/pmu.md §3.11（mhpmsr=0x7F1 起始触发 PC、mhpmer=0x7F2 终止触发 PC）
#   @spec-ref spec/ip/pmu.md §2（两者 MRW，复位 0，归属 openpif_pmu）
#   @spec-ref spec/ip/csr.md §3.1（PMU 域由外部 claim：0x7F0–0x7F2 必须在实现集内）
#   @scope-ref spec/ip/scope.md#2（第十五章 性能监测单元）
#
# signature：
#   w0/w1 = mhpmsr/mhpmer 复位读回       w2/w3 = P2/P3 后的 mhpmsr/mhpmer
#   w4/w5 = P3 后读回的 mhpmsr / P4 后读回的 mhpmer
#   w6    = 失败时的 mcause（诊断）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,        0x80002000
    .equ TOHOST,     0x80001000
    .equ CSR_MHPMSR, 0x7f1
    .equ CSR_MHPmer, 0x7f2

    .equ ERR_ILL,        1              # 访问被 trap（CSR 不在实现集）
    .equ ERR_RESET,      2
    .equ ERR_SR,         3              # mhpmsr 往返失败
    .equ ERR_ER,         4              # mhpmer 往返失败
    .equ ERR_ALIAS,      5              # 两份互相覆盖
    .equ ERR_UNEXPECTED, 0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0

    # ---- P1：复位 0 ----
    la      s6, p1_trapped
    csrr    s0, CSR_MHPMSR
    csrr    s1, CSR_MHPmer
    j       p1_eval
p1_trapped:
    sd      s7, 48(tp)                  # w6
    li      a0, ERR_ILL
    j       fail
p1_eval:
    sd      s0, 0(tp)                   # w0
    sd      s1, 8(tp)                   # w1
    bnez    s0, err_reset
    bnez    s1, err_reset
    la      s6, err_unexpected

    # ---- P2：mhpmsr 往返 ----
    li      t0, 0x8000000000000140
    csrw    CSR_MHPMSR, t0
    csrr    s0, CSR_MHPMSR
    sd      s0, 16(tp)                  # w2
    bne     s0, t0, err_sr

    # ---- P3：mhpmer 往返 + mhpmsr 不受影响 ----
    li      t1, 0x8000000000000180
    csrw    CSR_MHPmer, t1
    csrr    s1, CSR_MHPmer
    csrr    s2, CSR_MHPMSR
    sd      s1, 24(tp)                  # w3
    sd      s2, 32(tp)                  # w4
    bne     s1, t1, err_er
    bne     s2, s0, err_alias

    # ---- P4：反方向独立 ----
    li      t0, 0x80000000000001c0
    csrw    CSR_MHPMSR, t0
    csrr    s3, CSR_MHPmer
    sd      s3, 40(tp)                  # w5
    bne     s3, t1, err_alias

    # ---- PASS ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

    .balign 4
err_reset:
    li      a0, ERR_RESET
    j       fail
err_sr:
    li      a0, ERR_SR
    j       fail
err_er:
    li      a0, ERR_ER
    j       fail
err_alias:
    li      a0, ERR_ALIAS
    j       fail
err_unexpected:
    li      a0, ERR_UNEXPECTED
fail:
    sd      s7, 56(tp)                  # w7 = 诊断
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

    .balign 4
m_trap:
    csrr    s7, mcause
    csrw    mepc, s6
    mret
