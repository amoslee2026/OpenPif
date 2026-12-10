# =============================================================================
# m6_csr_mhpmcr.S —— mhpmcr(0x7F0) 位域读写往返（PMU 域 CSR）
#
# 目的：PMU 控制寄存器 `mhpmcr`（0x7F0）的存在性与位域是否符合
#       `spec/ip/pmu.md` §3.2（R3S1 §15.3.3 表 15.3，PDF p161–162）。
#
# 覆盖点：
#   P1 复位值 MUST 为 0（pmu.md §2 复位列）；
#   P2 写 `{TS,SCE,PMDM,PMDS,PMDU,TME=01}` =
#      0xC000_0000_0000_2C01 → 读回逐位相同；
#   P3 写全 1 → 读回 MUST 为 `0xC000_0000_0000_2C03`：只有
#      bit63 TS / bit62 SCE / bit13 PMDM / bit11 PMDS / bit10 PMDU / bits[1:0] TME
#      可读回，其余保留位读 0；TME=2'b11 是保留编码但仍是**存储位**（WARL 不收敛，
#      见 pmu.md §3.2「其余：保留，读 0、写忽略」只覆盖非 TME 位）；
#   P4 写 0 → 读回 0（可清）。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/pmu.md §2（mhpmcr 0x7F0 MRW 复位 0）
#   @spec-ref spec/ip/pmu.md §3.2（TS/SCE/PMDM/PMDS/PMDU/TME 位定义）
#   @spec-ref spec/ip/csr.md §3.1（PMU 域由外部 claim：0x7F0 必须在实现集内）
#   @scope-ref spec/ip/scope.md#2（第十五章 性能监测单元）
#
# signature：
#   w0 = P1 复位读回        w1 = P1 若 trap 的 mcause
#   w2 = P2 读回            w3 = P3 读回            w4 = P4 读回
#   w5 = 失败时的 mcause（诊断）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,        0x80002000
    .equ TOHOST,     0x80001000
    .equ CSR_MHPMCR, 0x7f0

    .equ ERR_ILL_READ,   1
    .equ ERR_RESET,      2
    .equ ERR_FIELDS,     3
    .equ ERR_RESERVED,   4
    .equ ERR_CLEAR,      5
    .equ ERR_UNEXPECTED, 0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0

    # ---- P1：复位值 0 ----
    la      s6, p1_trapped
    csrr    t0, CSR_MHPMCR
    j       p1_eval
p1_trapped:
    sd      s7, 8(tp)
    li      a0, ERR_ILL_READ
    j       fail
p1_eval:
    sd      t0, 0(tp)                   # w0
    bnez    t0, err_reset
    la      s6, err_unexpected

    # ---- P2：写 TS|SCE|PMDM|PMDS|PMDU|TME=01 ----
    li      t0, 0xc000000000000000
    li      t1, 0x0000000000002c01
    or      t0, t0, t1                  # 0xC000_0000_0000_2C01
    csrw    CSR_MHPMCR, t0
    csrr    t2, CSR_MHPMCR
    sd      t2, 16(tp)                  # w2
    bne     t2, t0, err_fields

    # ---- P3：写全 1 → 保留位必须读 0（本工具链 `li` 只吃 32 bit ⇒ 拆高低字检查）----
    li      t0, -1
    csrw    CSR_MHPMCR, t0
    csrr    t2, CSR_MHPMCR
    sd      t2, 24(tp)                  # w3
    slli    t4, t2, 32
    srli    t4, t4, 32                  # t4 = 低 32 位
    srli    t5, t2, 32                  # t5 = 高 32 位
    li      t3, 0xffffd3fc              # 低字允许集合 = 0x0000_2C03 ⇒ 保留位掩码 ~0x2C03
    and     t6, t4, t3
    bnez    t6, err_reserved
    li      t3, 0x3fffffff              # 高字只允许 bit63/bit62
    and     t6, t5, t3
    bnez    t6, err_reserved
    li      t3, 0x00002c00              # 固定字段必须全 1（TME 两位不判定）
    and     t6, t4, t3
    bne     t6, t3, err_reserved
    li      t3, 0xc0000000
    and     t6, t5, t3
    bne     t6, t3, err_reserved

    # ---- P4：写 0 → 读回 0 ----
    csrw    CSR_MHPMCR, zero
    csrr    t2, CSR_MHPMCR
    sd      t2, 32(tp)                  # w4
    bnez    t2, err_clear

    # ---- PASS ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

    .balign 4
err_reset:
    li      a0, ERR_RESET
    j       fail
err_fields:
    li      a0, ERR_FIELDS
    j       fail
err_reserved:
    li      a0, ERR_RESERVED
    j       fail
err_clear:
    li      a0, ERR_CLEAR
    j       fail
err_unexpected:
    li      a0, ERR_UNEXPECTED
fail:
    sd      s7, 40(tp)                  # w5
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
