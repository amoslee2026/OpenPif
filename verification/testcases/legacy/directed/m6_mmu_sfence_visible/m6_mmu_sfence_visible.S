# =============================================================================
# m6_mmu_sfence_visible.S —— 普通 store 改 PTE + sfence.vma ⇒ 新 PTE 立即可见
#
# 目的：钉住一条**规范级**语义（本轮 `m3_pte_visibility` 的真实失败点）：
#   用普通 store（经 L1D/L2，写回写分配）改页表后，一条 `sfence.vma` 是否
#   足以让紧随其后的第一次访问看见**新 PTE**。这正是 Linux 启动期
#   `pmd_populate_kernel()` + `set_pte()` + `local_flush_tlb_page()`
#   （= `sfence.vma va, 0`）的形态。
#
# 覆盖点（S 态 Sv39；页面 X/Y 由 M 态预置标记值）：
#   T1 VA_T 的叶子 PTE 初始无效（V=0）→ load MUST 页错误 13、stval = VA_T；
#   T2 用**普通 store** 把该 PTE 写成指向页 X 的有效叶子 → `sfence.vma zero,zero`
#      → 紧随的 load MUST 读到 X 的标记（PTE 从无到有）；
#   T3 PTE 改指向页 Y（V 一直为 1）→ `sfence.vma zero,zero` → MUST 读到 Y 的标记
#      （旧的同 VA 翻译必须被丢弃）；
#   T4 PTE 改回 X → **VA 粒度** `sfence.vma VA_T, zero` → MUST 读到 X 的标记；
#   T5 PTE 置无效 → sfence → load MUST 重新报页错误 13（有效翻译被丢弃）。
#
# 内存映射（RAM @0x8000_0000；页表在 1 GB 恒等大页 root[2] 内，故「写页表」
# 本身就是一次经 MMU 的普通 cacheable store）：
#   0x8000_4000 根页表    0x8000_5000 L1    0x8000_6000 L0
#   0x8000_7000 页 X（标记 0xAAAA_BBBB_CCCC_DDDD）
#   0x8000_8000 页 Y（标记 0x1111_2222_3333_4444）
#   VA_T = 0x0000_1000（root[0] → L1[0] → L0[1]）
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/memory_model.md §3.5（地址转换流程与权限检查）
#   @spec-ref spec/ip/memory_model.md §2.3（TLB 同步：`sfence.vma` 之后的访问 MUST
#             用此后写下的 PTE 重新翻译）
#   @spec-ref spec/design/mas_memory.md §3（MMU/PTW 页表走查）
#   @scope-ref spec/ip/memory_model.md#3-分页-tlb-与-satp
#
# signature：
#   w0/w1 = T1 scause/stval      w2 = T2 读回     w3 = T3 读回
#   w4    = T4 读回              w5 = T5 scause   w6 = s_trap 计数
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,      0x80002000
    .equ TOHOST,   0x80001000
    .equ ROOT_PT,  0x80004000
    .equ L1_PT,    0x80005000
    .equ L0_PT,    0x80006000
    .equ PAGE_X,   0x80007000
    .equ PAGE_Y,   0x80008000
    .equ VA_T,     0x00001000
    .equ L0_PTE1,  0x80006008          # L0[1] 的物理地址

    .equ MARK_X,   0xaaaabbbbccccdddd
    .equ MARK_Y,   0x1111222233334444

    # 叶子 PTE = V|R|W|X|A|D（0xCF）| PPN，U=0（S 可访问）
    .equ PTE_X,    0x20001ccf          # PA 0x8000_7000 → PPN 0x80007
    .equ PTE_Y,    0x200020cf          # PA 0x8000_8000 → PPN 0x80008

    .equ ERR_T1, 1
    .equ ERR_T2, 2
    .equ ERR_T3, 3
    .equ ERR_T4, 4
    .equ ERR_T5, 5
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

    # ---- 页表：root[2] = 1 GB 恒等大页；root[0] → L1；L1[0] → L0；L0[1] = 无效 ----
    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xcf
    sd      t0, 16(s0)                  # root[2]
    li      t0, (0x80005 << 10) | 0x01  # root[0] → L1（非叶）
    sd      t0, 0(s0)

    li      s1, L1_PT
    li      t0, (0x80006 << 10) | 0x01  # L1[0] → L0（非叶）
    sd      t0, 0(s1)

    li      s2, L0_PT
    sd      zero, 0(s2)                 # L0[0] = 0
    sd      zero, 8(s2)                 # L0[1] = 0（T1 的无效 PTE）
    sd      zero, 16(s2)

    # ---- 预置 X/Y 的标记 ----
    li      t0, PAGE_X
    li      t1, MARK_X
    sd      t1, 0(t0)
    li      t0, PAGE_Y
    li      t1, MARK_Y
    sd      t1, 0(t0)

    # ---- satp = Sv39 | 根表 PPN ----
    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT_PT >> 12)
    or      t0, t0, t1
    csrw    satp, t0
    sfence.vma zero, zero

    # ---- 页错误（12/13/15）委托给 S ----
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

    # ---- T1：无效 PTE ⇒ 页错误 13 ----
    li      s7, 0
    li      s10, VA_T
    ld      s11, 0(s10)
    sd      s7, 0(tp)                   # w0（期望 13）
    sd      s8, 8(tp)                   # w1（期望 0x1000）
    li      t0, 13
    bne     s7, t0, err_t1
    li      t0, VA_T
    bne     s8, t0, err_t1
    addi    s9, s9, 1

    # ---- T2：普通 store 写有效 PTE（X）+ sfence ⇒ 立即读到 X ----
    li      t0, PTE_X
    li      t1, L0_PTE1
    sd      t0, 0(t1)
    sfence.vma zero, zero
    li      s7, 0
    li      s10, VA_T
    ld      s11, 0(s10)
    bnez    s7, err_t2
    sd      s11, 16(tp)                 # w2
    li      t0, MARK_X
    bne     s11, t0, err_t2

    # ---- T3：改指向 Y（V 始终为 1）+ sfence ⇒ 丢弃旧翻译 ----
    li      t0, PTE_Y
    li      t1, L0_PTE1
    sd      t0, 0(t1)
    sfence.vma zero, zero
    li      s7, 0
    ld      s11, 0(s10)
    bnez    s7, err_t3
    sd      s11, 24(tp)                 # w3
    li      t0, MARK_Y
    bne     s11, t0, err_t3

    # ---- T4：改回 X + VA 粒度 sfence ----
    li      t0, PTE_X
    li      t1, L0_PTE1
    sd      t0, 0(t1)
    sfence.vma s10, zero
    li      s7, 0
    ld      s11, 0(s10)
    bnez    s7, err_t4
    sd      s11, 32(tp)                 # w4
    li      t0, MARK_X
    bne     s11, t0, err_t4

    # ---- T5：置无效 + sfence ⇒ 重新报页错误 ----
    li      t1, L0_PTE1
    sd      zero, 0(t1)
    sfence.vma zero, zero
    li      s7, 0
    ld      s11, 0(s10)
    sd      s7, 40(tp)                  # w5（期望 13）
    li      t0, 13
    bne     s7, t0, err_t5
    addi    s9, s9, 1

    sd      s9, 48(tp)                  # w6（期望 2）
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
err_t5:
    li      a0, ERR_T5
    j       fail
err_m_trap:
    li      a0, ERR_M_TRAP
fail:
    sd      s7, 56(tp)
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
