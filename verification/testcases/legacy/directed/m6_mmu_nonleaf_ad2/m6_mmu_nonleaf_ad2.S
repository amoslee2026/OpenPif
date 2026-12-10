# =============================================================================
# m6_mmu_nonleaf_ad2.S —— 非叶 A/D「忽略」的边界：非叶 U 必须报错、叶子 A/D 必须检查
#
# 目的：把 `MMU_NONLEAF_AD_FAULT=0`（非叶 A/D 忽略）与它**不覆盖**的三种形态
#       分开钉住，防止「忽略」被实现成「什么都忽略」：
#   T1 叶子 A=1、D=0 的 **load** MUST 成功（D 只在写时要求）；
#   T2a 同一形态但**冷走查**（VA_D 从未被访问）的 **store** MUST 页错误 15
#       —— `menvcfg.ADUE=0` 时 PTW 判 `r_need_ad && !ADUE`（Svade）；
#   T2b 同页、**TLB 已命中**（T1 刚装入 VA_A）的 **store** MUST 同样页错误 15
#       —— D 检查与是否命中 TLB 无关（否则一次 load 就能绕过 Svade）；
#   T3 叶子 A=0 的 **load** MUST 页错误 13（A 缺失，任意访问都要 A）；
#   T4 非叶 PTE 的 **U=1** MUST 页错误 13 —— 非叶 U 是保留编码（`r_nonleaf_u`）；
#   T5 对照：把同一非叶 PTE 的 U 清 0 后，同一 VA 的 load MUST 成功
#      ⇒ 证明 T4 的页错误来自 U 位，而不是走查链本身坏了。
#
# 内存映射：root[2] = 1 GB 恒等大页；root[0] → L1 → L0（VA_A/VA_B/VA_D）；
#   root[1] → L1B → L0B（VA_C=0x4000_0000）。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/memory_model.md §3.3（非叶 A/D/U 为保留位；叶子 A/D 由硬件或 Svade 检查）
#   @spec-ref spec/ip/memory_model.md §3.5（地址转换流程与权限检查）
#   @spec-ref rtl/mmu/openpif_ptw.sv（r_nonleaf_u / r_need_a / r_need_d / r_need_ad）
#   @scope-ref spec/ip/memory_model.md#3-分页-tlb-与-satp
#
# signature：
#   w0=T1 读回  w1/w2=T2b cause/stval  w3/w4=T3 cause/stval
#   w5/w6=T4 cause/stval  w7=T5 读回  w8=trap 总数（期望 4）
#   w9/w10=T2a cause/stval（冷走查 D=0 store）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,      0x80002000
    .equ TOHOST,   0x80001000
    .equ ROOT_PT,  0x80004000
    .equ L1_PT,    0x80005000
    .equ L0_PT,    0x80006000
    .equ L1B_PT,   0x80009000
    .equ L0B_PT,   0x8000A000
    .equ PAGE_X,   0x80007000

    .equ VA_A,     0x00001000          # L0[1]：叶子 A=1,D=0
    .equ VA_B,     0x00002000          # L0[2]：叶子 A=0
    .equ VA_C,     0x40000000          # root[1]/L1B[0]/L0B[0]
    .equ VA_D,     0x00004000          # L0[4]：叶子 A=1,D=0（冷走查，不与 VA_A 共享 TLB 项）

    .equ MARK_X,   0xaaaabbbbccccdddd
    .equ PTE_A1D0, 0x20001c4f          # PA 0x8000_7000，V|R|W|X|A（D=0）
    .equ PTE_A0,   0x20001c0f          # 同页，V|R|W|X（A=0,D=0）
    .equ PTE_OK,   0x20001ccf          # 同页，V|R|W|X|A|D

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

    li      s0, ROOT_PT
    li      t0, (0x80000 << 10) | 0xcf
    sd      t0, 16(s0)                  # root[2]：1 GB 恒等大页
    li      t0, (0x80005 << 10) | 0x01
    sd      t0, 0(s0)                   # root[0] → L1（非叶，A/D=0：忽略）
    li      t0, (0x80009 << 10) | 0x11  # root[1] → L1B，**非叶 U=1**（保留编码）
    sd      t0, 8(s0)

    li      s1, L1_PT
    li      t0, (0x80006 << 10) | 0x01
    sd      t0, 0(s1)                   # L1[0] → L0

    li      s2, L0_PT
    sd      zero, 0(s2)
    li      t0, PTE_A1D0
    sd      t0, 8(s2)                   # L0[1] = VA_A（A=1,D=0）
    li      t0, PTE_A0
    sd      t0, 16(s2)                  # L0[2] = VA_B（A=0）
    li      t0, PTE_A1D0
    sd      t0, 32(s2)                  # L0[4] = VA_D（A=1,D=0；冷走查用）
    sd      zero, 24(s2)

    li      s3, L1B_PT
    li      t0, (0x8000a << 10) | 0x01
    sd      t0, 0(s3)
    li      s4, L0B_PT
    li      t0, PTE_OK
    sd      t0, 0(s4)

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
    li      s10, VA_A

    # ---- T1：A=1,D=0 的 leaf load 成功 ----
    li      s7, 0
    ld      s11, 0(s10)
    bnez    s7, err_t1
    sd      s11, 0(tp)                  # w0
    li      t0, MARK_X
    bne     s11, t0, err_t1

    # ---- T2a：**冷走查**路径（该 VA 从未访问过）的 D=0 store ⇒ 页错误 15 ----
    #   VA_D 的叶子与 VA_A 同页但从未被 access 过 ⇒ 必须由 PTW 判 D=0。
    li      s7, 0
    li      s10, VA_D
    li      t1, 0x1234
    sd      t1, 0(s10)
    sd      s7, 72(tp)                  # w9（期望 15）
    sd      s8, 80(tp)                  # w10（期望 VA_D）
    li      t0, 15
    bne     s7, t0, err_t2a
    li      t0, VA_D
    bne     s8, t0, err_t2a
    addi    s9, s9, 1

    # ---- T2b：**TLB 命中**路径（T1 的 load 已装入该 VA）的 D=0 store ⇒ 页错误 15 ----
    #   Svade（menvcfg.ADUE=0）语义与是否命中 TLB 无关。
    li      s7, 0
    li      s10, VA_A
    li      t1, 0x1234
    sd      t1, 0(s10)
    sd      s7, 8(tp)                   # w1（期望 15）
    sd      s8, 16(tp)                  # w2（期望 VA_A）
    li      t0, 15
    bne     s7, t0, err_t2
    li      t0, VA_A
    bne     s8, t0, err_t2
    addi    s9, s9, 1

    # ---- T3：A=0 的 leaf load ⇒ 页错误 13 ----
    li      s7, 0
    li      s10, VA_B
    ld      s11, 0(s10)
    sd      s7, 24(tp)                  # w3（期望 13）
    sd      s8, 32(tp)                  # w4（期望 VA_B）
    li      t0, 13
    bne     s7, t0, err_t3
    li      t0, VA_B
    bne     s8, t0, err_t3
    addi    s9, s9, 1

    # ---- T4：非叶 U=1 ⇒ 页错误 13 ----
    li      s7, 0
    li      s10, VA_C
    ld      s11, 0(s10)
    sd      s7, 40(tp)                  # w5（期望 13）
    sd      s8, 48(tp)                  # w6（期望 VA_C）
    li      t0, 13
    bne     s7, t0, err_t4
    li      t0, VA_C
    bne     s8, t0, err_t4
    addi    s9, s9, 1

    # ---- T5：清非叶 U ⇒ 同一 VA 成功 ----
    li      t0, (0x80009 << 10) | 0x01
    li      t1, ROOT_PT
    sd      t0, 8(t1)
    sfence.vma zero, zero
    li      s7, 0
    ld      s11, 0(s10)
    bnez    s7, err_t5
    sd      s11, 56(tp)                 # w7
    li      t0, MARK_X
    bne     s11, t0, err_t5

    sd      s9, 64(tp)                  # w8（期望 3）
    ecall

# =============================================================================
    .balign 4
err_t1:
    li      a0, ERR_T1
    j       fail
err_t2:
    # 诊断分码（Main 2026-11-29 批准）：T2a/T2b 共用 ERR_T2 时无法定位断言，
    # 这里只把**失败码**拆开，所有检查项与期望值一字未改。
    li      a0, 0x0b                 # 0x0b = T2b（TLB 命中路径 D=0 store）
    j       fail
err_t2a:
    li      a0, 0x0a                 # 0x0a = T2a（冷走查路径 D=0 store）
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
    sd      s7, 72(tp)
    sd      s8, 80(tp)
    slli    a0, a0, 16
    ori     a0, a0, 1
    # 退出前关分页（见 m3_fault 同注）：A-230 让超级页属性取页基址段，
    # DRAM 段的 cacheable 属性会把 tohost 写吞进 L1D ⇒ harness 看不到。
    csrw    satp, zero
    sfence.vma zero, zero
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

    .balign 4
m_trap:
    csrr    t5, mcause
    li      t0, 9
    bne     t5, t0, err_m_trap
    # 退出前关分页（见 m3_fault 同注）：A-230 让超级页属性取页基址段，
    # DRAM 段的 cacheable 属性会把 tohost 写吞进 L1D ⇒ harness 看不到。
    csrw    satp, zero
    sfence.vma zero, zero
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
