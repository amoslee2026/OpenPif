# =============================================================================
# m6_csr_scountovf.S —— scountovf(0xDA0)：只读、S 可读、M 态写非法
#
# 目的：S 态计数器溢出指示寄存器 `scountovf`（0xDA0）的存在性、权限与读值。
#
# 覆盖点（`spec/ip/pmu.md` §3.7，R3S1 §15.3.9 表 15.7，PDF p165–166）：
#   P1 M 态可读，复位值 MUST 为 0（无溢出）；
#   P2 M 态**写** MUST 报非法指令（S-RO；A-217「只读 CSR 写 ⇒ cause 2」），
#      mcause=2、mtval=指令编码；
#   P3 S 态可读（`[9:8]=2'b01` ⇒ S 级），且 `mcounteren=0` 时逐位门控 ⇒ 读值 0；
#   P4 M 态置 `mcounteren.CY(bit0)=1` 后 S 态仍读 0（`mhpmevent0.OF` 未置位，
#      scountovf[0] 映射 mhpmevent0[63]）——证明不是「mcounteren 一置位就报 1」。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/pmu.md §3.7（scountovf：只读，逐位 = mhpmevent_n[63] & mcounteren[n]）
#   @spec-ref spec/ip/csr.md §3.1（只读 CSR 写 ⇒ 非法指令；PMU 域 0xDA0 在实现集内）
#   @scope-ref spec/ip/scope.md#2（第十五章 性能监测单元）
#
# signature：
#   w0 = P1 M 读值            w1 = P1 若 trap 的 mcause
#   w2 = P2 写后的 mcause(2)  w3 = P2 的 mtval
#   w4 = P3 S 读值            w5 = P4 S 读值
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,           0x80002000
    .equ TOHOST,        0x80001000
    .equ CSR_SCOUNTOVF, 0xda0
    .equ CSR_MCOUNTEREN, 0x306

    .equ ERR_ILL_READ,   1
    .equ ERR_NONZERO,    2
    .equ ERR_NO_WR_TRAP, 3             # 写只读 CSR 未 trap
    .equ ERR_WR_CAUSE,   4             # 写只读 CSR trap 的 cause 不是 2
    .equ ERR_S_ILL,      5             # S 态读被 trap（应在 S 可读）
    .equ ERR_S_NONZERO,  6
    .equ ERR_UNEXPECTED, 0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0

    # ---- PMP：entry1 = TOR [0, 0xFFFF_FFFC) RWX（S/U 取指与访存放行；M 无限制）----
    csrw    pmpaddr0, zero
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0xf00                  # entry0 = OFF，entry1 = TOR|RWX
    csrw    pmpcfg0, t0

    # ---- P1：M 态读，复位 0 ----
    la      s6, p1_trapped
    csrr    s0, CSR_SCOUNTOVF
    j       p1_eval
p1_trapped:
    sd      s7, 8(tp)                   # w1
    li      a0, ERR_ILL_READ
    j       fail
p1_eval:
    sd      s0, 0(tp)                   # w0
    bnez    s0, err_nonzero

    # ---- P2：M 态写 MUST 非法（cause 2）----
    li      s7, 0
    la      s6, p2_done
    li      t0, 1
    csrw    CSR_SCOUNTOVF, t0           # 只读 CSR → 必须 trap
    j       p2_no_trap
p2_done:
    sd      s7, 16(tp)                  # w2 = mcause
    li      t0, 2
    bne     s7, t0, err_wr_cause
    sd      s8, 24(tp)                  # w3 = mtval（= 指令编码）
    j       p2_ok
p2_no_trap:
    li      a0, ERR_NO_WR_TRAP
    j       fail
p2_ok:

    # ---- 进 S 态（P3/P4）----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0                 # 清 MPP
    li      t0, 0x800
    csrs    mstatus, t0                 # MPP = S
    li      t0, 0x80
    csrs    mstatus, t0                 # MPIE
    mret

# =============================================================================
# S 态
# =============================================================================
    .balign 4
s_entry:
    la      s6, p3_done                 # M 态 handler 的恢复点（S 态回到这里）
    csrr    s0, CSR_SCOUNTOVF           # P3：mcounteren=0 ⇒ 读 0
    j       p3_eval
p3_done:
    sd      s7, 32(tp)                  # w4（trap 时是 mcause）
    li      a0, ERR_S_ILL
    j       fail
p3_eval:
    sd      s0, 32(tp)                  # w4
    bnez    s0, err_s_nonzero

s_ecall1:
    ecall                               # 回 M：置 mcounteren.CY 后再进 S（P4）

    .balign 4
s_p4:
    la      s6, p4_done
    csrr    s0, CSR_SCOUNTOVF           # P4：仍必须为 0
    j       p4_eval
p4_done:
    sd      s7, 40(tp)                  # w5（trap 时是 mcause）
    li      a0, ERR_S_ILL
    j       fail
p4_eval:
    sd      s0, 40(tp)                  # w5
    bnez    s0, err_s_nonzero
    ecall                               # 回 M：PASS

# =============================================================================
# 错误出口
# =============================================================================
    .balign 4
err_ill_read:
    li      a0, ERR_ILL_READ
    j       fail
err_nonzero:
    li      a0, ERR_NONZERO
    j       fail
err_wr_cause:
    li      a0, ERR_WR_CAUSE
    j       fail
err_s_nonzero:
    li      a0, ERR_S_NONZERO
    j       fail
err_unexpected:
    li      a0, ERR_UNEXPECTED
fail:
    sd      s7, 48(tp)                  # w6 = 诊断
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# M 态陷阱入口：记录 mcause/mtval，跳到 s6 预设的恢复点
# =============================================================================
    .balign 4
m_trap:
    csrr    s7, mcause
    csrr    s8, mtval
    li      t0, 9                       # S 态 ecall
    beq     s7, t0, m_ecall
    csrw    mepc, s6
    mret

m_ecall:                                # S → M 的 ecall：阶段切换
    csrr    t1, mepc
    la      t2, s_ecall1
    beq     t1, t2, m_to_p4
    # 第二次 ecall（从 s_p4 之后）⇒ PASS
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:  j       3b

m_to_p4:                                # 置 mcounteren.CY 后重入 S（s_p4）
    li      t0, 1
    csrw    CSR_MCOUNTEREN, t0
    la      t0, s_p4
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0                 # MPP = S
    mret
