#=============================================================================
# m3_intr_redirect.S —— 「重定向拍的在途取指」被误当成中断返回地址（mepc/sepc）
#
# 背景（2026-11-14 boot 取证，VERIFIED）：OpenSBI `_trap_exit` 的 `mret` 提交那一拍，
#   IFU 已按顺序地址发过一拍取指（`if_busy_q=1, if_pc_q=mret+4`）。`flush_younger`
#   只挡新 issue 并丢弃响应，**不清** `if_busy_q/if_pc_q`；于是下一拍进中断时
#   `intr_epc` 取到「重定向前」的 fall-through ⇒ mepc/sepc 记成 `mret+4`。
#   boot 里表现为：SBI IPI 的 ecall 让本 hart 的 MSIP 挂起，mret 回 S 后第一拍进
#   M 中断、mepc=0x80000616(=mret+4)，OpenSBI 清 IPI 后 mret 回该物理地址，S 态取指
#   → instruction page fault（cause=0xc）→ oops。
#   见 plan/boot_parallel_ckpt.md §12.13。
#
# 判据（程序内自检 + signature；两 hunk 都不依赖时序可见性）：
#   Case 1  mret(M→S) 后第一拍进委托 SSI：sepc MUST = mret 目标（≠ mret+4）
#   Case 2  S 态 ecall → M handler 里置 SSIP 后 mret 回 S（boot 同构）：
#             sepc MUST = ecall 的下一条（≠ M handler 里 mret+4）
#   Case 3  对照（非重定向）：使能 SIE 后第一拍进中断，sepc MUST = 下一条
#
# signature（SIG_BASE = 0x80002000）：
#   w0/w1  Case 1 的 scause / sepc
#   w2/w3  Case 2 的 scause / sepc
#   w4/w5  Case 3 的 scause / sepc
#   w6     汇总：0x5a | (失配计数 << 8)
# tohost = 1（PASS）/ 0xee0001（有失配或无中断）。
#
# 本用例与 m1_fencei_basic 同构：golden 由 RTL 产物固化（build.sh --golden），
# 判据本体是程序内自检。
#=============================================================================

    .equ SIG,     0x80002000
    .equ TOHOST,  0x80001000
    .equ MT_BASE, 0x80002800
    .equ ST_BASE, 0x80002A00

    .section .text
    .globl _start

_start:
    li      tp, SIG
    li      s0, 0                   # case 号（M/S handler 共用）
    li      s1, 0                   # 失配计数

    # ---- 陷阱向量：mtvec MODE=1（异常→BASE、中断→BASE+4×cause）；stvec MODE=0 ----
    li      t0, MT_BASE
    ori     t0, t0, 1
    csrw    mtvec, t0
    li      t0, ST_BASE
    csrw    stvec, t0
    csrw    medeleg, x0
    li      t0, 2
    csrw    mideleg, t0             # SSIP 交给 S
    li      t0, 2
    csrw    mie, t0                 # SSIE = 1（S 视图：sie.SSIE）
    csrci   sstatus, 2              # SIE = 0

    # ---- PMP：TOR entry1 放行全空间（S 态取指/访存，与 m2_trap_su 一致）----
    li      t0, 0
    csrw    pmpaddr0, t0
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0xf00
    csrw    pmpcfg0, t0

# =============================================================================
# Case 1：mret(M→S) 重定向 + 已有挂起的委托 SSI ⇒ 下一拍进 S 中断
#   sepc MUST = c1_target（= mepc），而不是 mret 的 fall-through。
# =============================================================================
    li      s0, 1
    li      t0, 2
    csrs    mip, t0                 # sip.SSIP = 1（在 M 态不可投递）
    li      t0, 2
    csrs    mstatus, t0             # sstatus.SIE = 1
    li      t0, 0x1800
    csrc    mstatus, t0             # MPP = 0
    li      t0, 0x800
    csrs    mstatus, t0             # MPP = S
    la      t0, c1_target
    csrw    mepc, t0
    nop                             # 给 IFU 时间发出顺序取指（mret+4 在途）
    mret                            # <== 被测：重定向拍
    # 只有「中断未在 mret 后投递」才会落到这里（fall-through，不该成为 sepc）
    li      a0, 1
    j       c1_ret                  # 命中 bug 时 sepc 落到这里 ⇒ s1 已由 handler 置位
c1_target:
    li      a0, 1                   # 正常路径：S 中断 handler 已校验并 sret 回来
    j       c1_ret
c1_ret:
    ecall                           # a0=1 → M handler 回 M 态的 cont_c1

cont_c1:
# =============================================================================
# Case 2（boot 同构）：S 态 ecall → M handler 置 SSIP → mret 回 S
#   S 中断必须在 mret 回 S 的下一拍投递，sepc MUST = s2_after_ecall
#   （而不是 M handler 里 mret 的 fall-through）。
# =============================================================================
    li      s0, 2
    li      t0, 2
    csrs    mstatus, t0             # SIE = 1（此时无 pending）
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0             # MPP = S
    la      t0, s_phase2
    csrw    mepc, t0
    nop
    mret

s_phase2:
    li      a0, 2
    ecall                           # → M handler 置 SSIP 后 mret 回来
s2_after_ecall:
    li      a0, 3                   # 正常路径（sepc 已被校验）
    j       c2_ret
c2_bug:                             # M handler 里 mret 的 fall-through：bug 时 sepc 落这里
    li      s1, 7
    addi    s1, s1, 1
    li      a0, 3
c2_ret:
    ecall                           # a0=3 → M handler 回 M 态的 cont_c3

cont_c3:
# =============================================================================
# Case 3（对照，无重定向）：置 pending 后再开 SIE ⇒ 下一条边界进中断
#   sepc MUST = s3_after。
# =============================================================================
    li      s0, 3
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0             # MPP = S
    la      t0, s_phase3
    csrw    mepc, t0
    csrci   sstatus, 2
    mret

s_phase3:
    li      t0, 2
    csrs    sip, t0                 # SSIP = 1（SIE=0 不投递）
    csrs    sstatus, t0             # SIE = 1 ⇒ 下一条边界投递
s3_after:
    li      a0, 4
    j       s3_ret
s3_bug:
    li      s1, 9
    addi    s1, s1, 1
    li      a0, 4
s3_ret:
    ecall                           # a0=4 → M handler 回 M 态的 cont_done

cont_done:
# =============================================================================
# 汇总
# =============================================================================
    slli    t0, s1, 8
    li      t1, 0x5a
    or      t0, t0, t1
    sd      t0, 48(tp)              # w6

    li      t0, TOHOST
    bnez    s1, 1f
    li      t1, 1                   # PASS
    sd      t1, 0(t0)
    j       2f
1:  li      t1, 0xee0001            # FAIL：有失配 / 中断未投递
    sd      t1, 0(t0)
2:  j       2b

#=============================================================================
# 陷阱入口（.handlers 段基址 0x8000_2800，见 link.ld）
#=============================================================================
    .section .handlers,"ax",@progbits

    .balign 4
m_exc_entry:                        # 0x8000_2800：mtvec.BASE（同步异常）
    j       m_exc_body
    .org    0x00c
m_int3:                             # BASE + 4×3（MSIP）
    j       m_int_body
    .org    0x01c
m_int7:                             # BASE + 4×7（MTIP）
    j       m_int_body
    .org    0x02c
m_int11:                            # BASE + 4×11（MEIP）
    j       m_int_body

    .org    0x040
m_exc_body:
    csrr    t5, mcause
    li      t0, 9                   # ecall from S
    bne     t5, t0, mh_bad
    li      t0, 1
    beq     a0, t0, mh_to_m_c1
    li      t0, 2
    beq     a0, t0, mh_arm_s
    li      t0, 3
    beq     a0, t0, mh_to_m_c3
    li      t0, 4
    beq     a0, t0, mh_to_m_done
    j       mh_bad

mh_to_m_c1:                         # 回 M 态：cont_c1
    li      t0, 0x1800
    csrs    mstatus, t0             # MPP = M
    la      t0, cont_c1
    csrw    mepc, t0
    mret

mh_arm_s:                           # 置 SSIP 后原路回 S（mepc = ecall 的下一条）
    csrr    t0, mepc                # 有陷阱的指令要推进：ecall 本身不算执行完
    addi    t0, t0, 4
    csrw    mepc, t0
    li      t0, 2
    csrs    mip, t0
    nop
    mret                            # <== 被测：boot 同构的重定向拍
    j       c2_bug                  # 曾经的 bug：sepc 落到这条地址（S 态执行）

mh_to_m_c3:                         # 回 M 态：cont_c3
    li      t0, 0x1800
    csrs    mstatus, t0
    la      t0, cont_c3
    csrw    mepc, t0
    mret

mh_to_m_done:                       # 回 M 态：cont_done
    li      t0, 0x1800
    csrs    mstatus, t0
    la      t0, cont_done
    csrw    mepc, t0
    mret

mh_bad:                             # 预期外的 M 异常：计入失配并停在 tohost
    li      s1, 0x40
    la      t0, cont_done
    csrw    mepc, t0
    li      t0, 0x1800
    csrs    mstatus, t0
    mret

m_int_body:                         # 预期外的 M 中断：计入失配后回 cont_done
    li      s1, 0x80
    la      t0, cont_done
    csrw    mepc, t0
    li      t0, 0x1800
    csrs    mstatus, t0
    mret

    .org    0x200
s_int_body:                         # 0x8000_2900：stvec（直接模式：中断/异常同入口）
    csrr    t5, scause
    csrr    t6, sepc
    bltz    t5, 1f                  # Interrupt=1 → 本用例期望的路径
    li      s1, 0x20                # S 同步异常：意外
    j       2f
1:
    li      t0, 2
    csrc    sip, t0                 # 清 SSIP（防重入）
2:
    # 记录 (scause, sepc) → SIG + 16×(s0-1)
    slli    t1, s0, 4
    li      t0, SIG
    add     t0, t0, t1
    sd      t5, -16(t0)
    sd      t6, -8(t0)
    # 期望值比对：exp_tab[s0-1]
    la      t0, exp_tab
    slli    t1, s0, 3
    add     t0, t0, t1
    ld      t2, -8(t0)
    beq     t6, t2, 3f
    addi    s1, s1, 1
3:
    sret

#=============================================================================
# 期望 sepc 表（绝对地址，链接期解析）
#=============================================================================
    .section .data
    .balign 8
    .globl exp_tab
exp_tab:
    .quad   c1_target               # Case 1
    .quad   s2_after_ecall          # Case 2
    .quad   s3_after                # Case 3
