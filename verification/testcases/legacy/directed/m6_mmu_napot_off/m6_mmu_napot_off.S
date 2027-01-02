# =============================================================================
# m6_mmu_napot_off.S —— 非法 NAPOT 编码（PPN[3:0]≠1000b）的叶子 PTE.N=1 必须报页错误
#
# 目的（2026-11-30 `X-03-02` 后口径）：Svnapot 已 in-scope（`MMU_SVNAPOT=1`），
#       **合法**编码是「零级叶 + ppn[3:0]=1000b（64 KiB 对齐）」；本用例的 PTE 是
#       `0x8000_0000_2000_1ccf`（ppn[3:0]=0b0111）⇒ **非法编码** ⇒ bit63（N）按保留位
#       处理，MUST 报 page fault 13（Svnapot 规范：其它 napot_bits 编码为保留）。
#       （本文件在 `MMU_SVNAPOT=0` 时代钉的是"扩展未声明 ⇒ 一律 fault"；两代口径下
#       本用例的判据与代码都不变，变的只是理由。合法 64 KiB 的正向覆盖见
#       `verification/tb/unit/mmu/tb_ptw.sv` / `tb_mmu_sv39.sv` 的 NAPOT 段。）
#
# 覆盖点（S 态 Sv39）：
#   T1 叶子 PTE = V|R|W|X|A|D + bit63=1 且 ppn[3:0]=0b0111（**非** 64 KiB 编码）的 load
#      → MUST 页错误 13；
#   T2 同一 PTE 的 store → MUST 页错误 15（保留位与访问类型无关）；
#   T3 对照：同页 PTE 清 bit63 后同一 VA 的 load MUST 成功（读到标记值）
#      ⇒ 证明 T1/T2 的页错误来自 N 位而不是表结构。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/memory_model.md §3.4（NAPOT/PBMT/XWR：未声明扩展的位按保留处理）
#   @spec-ref rtl/mmu/openpif_ptw.sv（`r_napot_err = r_leaf && r[63] && !(SVNAPOT && …)`）
#   @spec-ref rtl/mmu/openpif_mmu_pkg.sv（MMU_SVNAPOT=0 的判据来源）
#   @scope-ref spec/ip/scope.md#2（第六章 内存模型：Svnapot 的 as-built 口径）
#
# signature：
#   w0/w1 = T1 cause/stval   w2/w3 = T2 cause/stval   w4 = T3 读回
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

    .equ PTE_N,    0x8000000020001ccf  # PA 0x8000_7000，N=1 + V|R|W|X|A|D
    .equ PTE_OK,   0x0000000020001ccf  # 同页，N=0

    .equ ERR_T1, 1
    .equ ERR_T2, 2
    .equ ERR_T3, 3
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
    li      t0, (0x80005 << 10) | 0x01
    sd      t0, 0(s0)                   # root[0] → L1
    li      s1, L1_PT
    li      t0, (0x80006 << 10) | 0x01
    sd      t0, 0(s1)                   # L1[0] → L0
    li      s2, L0_PT
    sd      zero, 0(s2)
    li      t0, PTE_N
    sd      t0, 8(s2)                   # L0[1] = N=1 的叶子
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
    li      s10, VA_T

    # ---- T1：N=1 的 load ⇒ 页错误 13 ----
    li      s7, 0
    ld      s11, 0(s10)
    sd      s7, 0(tp)                   # w0（期望 13）
    sd      s8, 8(tp)                   # w1（期望 VA_T）
    li      t0, 13
    bne     s7, t0, err_t1
    li      t0, VA_T
    bne     s8, t0, err_t1

    # ---- T2：N=1 的 store ⇒ 页错误 15 ----
    li      s7, 0
    li      t1, 0x1234
    sd      t1, 0(s10)
    sd      s7, 16(tp)                  # w2（期望 15）
    sd      s8, 24(tp)                  # w3（期望 VA_T）
    li      t0, 15
    bne     s7, t0, err_t2
    li      t0, VA_T
    bne     s8, t0, err_t2

    # ---- T3：清 N 位后同一 VA 成功 ----
    li      t0, PTE_OK
    li      t1, L0_PT
    sd      t0, 8(t1)
    sfence.vma zero, zero
    li      s7, 0
    ld      s11, 0(s10)
    bnez    s7, err_t3
    sd      s11, 32(tp)                 # w4
    li      t0, MARK_X
    bne     s11, t0, err_t3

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
err_m_trap:
    li      a0, ERR_M_TRAP
fail:
    sd      s7, 40(tp)
    sd      s8, 48(tp)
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
    csrr    s7, scause
    csrr    s8, stval
    csrr    t5, sepc
    addi    t5, t5, 4
    csrw    sepc, t5
    sret
