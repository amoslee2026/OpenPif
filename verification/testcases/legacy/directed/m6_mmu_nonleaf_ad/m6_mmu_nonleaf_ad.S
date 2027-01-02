# =============================================================================
# m6_mmu_nonleaf_ad.S —— 非叶 PTE 的 A/D 位必须报页错误（2026-12-04 口径翻转）
#
# 目的：钉住 `rtl/mmu/openpif_mmu_pkg.sv::MMU_NONLEAF_AD_FAULT=1` 的交付口径：
#   特权规范 1.12 §4.3.2 把非叶 PTE 的 D/A/U 列为「软件 MUST 清零」的保留位，
#   保留位置位必须 page fault（Sail/ACT 一致）；旧口径（忽略，I-283 waiver）作废。
#
# 覆盖点（S 态 Sv39）：
#   T1 root[0] 是带 A=1,D=1 的**非叶** PTE（0xC1: V|A|D）→ load MUST 页错误 13；
#   T2 root[0] 清 A/D、L1[0] 仍 A=1,D=1 → load MUST 页错误 13（逐级独立判定）；
#   T3 两级都清 A/D → load MUST 成功并读到标记值；
#   T4 叶子（A=1,D=1）store/load MUST 成功（A/D 只在叶子级检查）。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/memory_model.md §3.3（页表项结构：非叶 A/D/U 为保留位）
#   @spec-ref rtl/mmu/openpif_ptw.sv（`r_nonleaf_ad` 受 MMU_NONLEAF_AD_FAULT 门控）
#   @spec-ref spec/design/mmu_reserved_bits_compliance.md（旧 waiver，已按 2026-12-04 裁决翻转）
#   @scope-ref spec/ip/memory_model.md#3-分页-tlb-与-satp
#
# signature：
#   w0 = T1 scause（期望 13）   w1 = T2 scause（期望 13）
#   w2 = T3 读回（期望 0xAAAA_BBBB_CCCC_DDDD）   w3 = T4 读回
#   w4 = s_trap 计数（期望 2）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,      0x80002000
    .equ TOHOST,   0x80001000
    .equ ROOT_PT,  0x80004000
    .equ L1_PT,    0x80005000
    .equ L0_PT,    0x80006000
    .equ PAGE_X,   0x80007000
    .equ VA_T,     0x00001000
    .equ MARK_X,   0xaaaabbbbccccdddd

    .equ PTE_LEAF, 0x20001ccf          # PA 0x8000_7000，V|R|W|X|A|D

    .equ ERR_T1, 1
    .equ ERR_T2, 2
    .equ ERR_T3, 3
    .equ ERR_T4, 4
    .equ ERR_M_TRAP, 0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0
    la      t0, s_trap
    csrw    stvec, t0

    # ---- PMP：entry1 = TOR [0, 0xFFFF_FFFC) RWX（S/U 取指与访存放行；M 无限制）----
    csrw    pmpaddr0, zero
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0xf00                  # entry0 = OFF，entry1 = TOR|RWX
    csrw    pmpcfg0, t0

    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xcf
    sd      t0, 16(s0)                  # root[2]：1 GB 恒等大页
    li      t0, (0x80005 << 10) | 0xc1  # root[0]：非叶 + A|D
    sd      t0, 0(s0)

    li      s1, L1_PT
    li      t0, (0x80006 << 10) | 0xc1  # L1[0]：非叶 + A|D
    sd      t0, 0(s1)

    li      s2, L0_PT
    sd      zero, 0(s2)
    li      t0, PTE_LEAF
    sd      t0, 8(s2)                   # L0[1]：叶子
    sd      zero, 16(s2)

    li      t0, PAGE_X
    li      t1, MARK_X
    sd      t1, 0(t0)

    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0
    sfence.vma zero, zero

    li      t0, (1 << 12) | (1 << 13) | (1 << 15)
    csrw    medeleg, t0

    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    li      t0, 0x80
    csrs    mstatus, t0
    mret

# =============================================================================
# S 态
# =============================================================================
    .balign 4
s_entry:
    li      s9, 0
    li      s10, VA_T
    li      s6, 0                       # s_trap 计数

    # ---- T1：root[0] 非叶 A/D=1 → load MUST 页错误 13 ----
    li      s7, 0
    ld      s11, 0(s10)
    li      t0, 13
    bne     s7, t0, err_t1
    sd      s7, 0(tp)                   # w0

    # ---- T2：root[0] 清 A/D；L1[0] 仍 A/D=1 → load MUST 页错误 13 ----
    li      t0, (0x80005 << 10) | 0x01
    li      t1, ROOT_PT
    sd      t0, 0(t1)
    sfence.vma zero, zero
    li      s7, 0
    ld      s11, 0(s10)
    li      t0, 13
    bne     s7, t0, err_t2
    sd      s7, 8(tp)                   # w1

    # ---- T3：L1[0] 也清 A/D → load MUST 成功并读到标记值 ----
    li      t0, (0x80006 << 10) | 0x01
    li      t1, L1_PT
    sd      t0, 0(t1)
    sfence.vma zero, zero
    li      s7, 0
    ld      s11, 0(s10)
    bnez    s7, err_t3
    sd      s11, 16(tp)                 # w2
    li      t0, MARK_X
    bne     s11, t0, err_t3

    # ---- T4：叶子（A=1,D=1）store/load MUST 成功 ----
    li      t1, 0x0badc0de0badc0de
    sd      t1, 0(s10)
    li      s7, 0
    ld      s11, 0(s10)
    bnez    s7, err_t4
    sd      s11, 24(tp)                 # w3
    bne     s11, t1, err_t4

    sd      s6, 32(tp)                  # w4
    li      t0, 2
    bne     s6, t0, err_t4

    ecall

# =============================================================================
    .balign 4
err_t1:
    li      a0, ERR_T1
    j       fail
err_t2:
    li      a0, ERR_T2
    j       fail
err_t3:
    li      a0, ERR_T3
    j       fail
err_t4:
    li      a0, ERR_T4
    j       fail
err_m_trap:
    li      a0, ERR_M_TRAP
fail:
    sd      s7, 32(tp)
    sd      s8, 40(tp)
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

    .balign 4
m_trap:
    csrr    t5, mcause
    li      t0, 9
    bne     t5, t0, err_m_trap
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:  j       3b

    .balign 4
s_trap:
    addi    s6, s6, 1
    csrr    s7, scause
    csrr    s8, stval
    csrr    t5, sepc
    addi    t5, t5, 4
    csrw    sepc, t5
    sret
