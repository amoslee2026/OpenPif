# =============================================================================
# m6_fp_fflags.S —— fcsr.fflags 的**累积**语义（NX/DZ/OF/NV 逐位粘滞）
#
# 目的：钉住 RISC-V F 扩展的 fflags 语义：异常标志是**粘滞累积**的，只有软件
#       显式写 `fcsr` 才清除；单条指令的异常不得覆盖既有标志，也不得被清零。
#
# 覆盖点：
#   P1 `fdiv.d 1.0/3.0` ⇒ NX(bit0) 置位；
#   P2 `fdiv.d 1.0/0.0` ⇒ DZ(bit3) 置位，且 P1 的 NX **仍为 1**（累积）；
#   P3 `fmul.d max*max` ⇒ OF(bit2) 置位，且 NX/DZ 仍为 1；
#   P4 `fmul.d 0.0*inf` ⇒ NV(bit4) 置位，且前三者仍为 1；
#   P5 `csrw fcsr, 0` 清除后 fflags 全 0（软件清除有效）；
#   P6 清除后再做一次精确乘法（1.5*2）⇒ fflags 仍为 0（精确运算不置位）。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/isa.md（F 扩展 §11：fflags 为粘滞异常标志；fmul/fdiv 的 NV/DZ/OF/NX）
#   @spec-ref spec/ip/csr.md §2（fcsr 0x003：fflags[4:0]，软件可写清零）
#   @scope-ref spec/ip/scope.md#2（第三章 指令集：RV64F/D 在 M2）
#
# signature：
#   w0..w3 = P1..P4 之后读到的 fflags（fcsr & 0x1F）
#   w4     = P5 清除后 fflags   w5 = P6 之后 fflags
#   w6     = 精确乘法结果（1.5*2 = 3.0）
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
    .equ ERR_P6, 6
    .equ ERR_TRAP, 0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0

    li      t0, 0x6000                 # FS = Dirty
    csrs    mstatus, t0
    csrw    FCSR, zero

    # 常量：1.0 / 3.0 / 0.0 / max_double / inf / 1.5 / 2.0
    li      t0, 0x3ff0000000000000
    fmv.d.x f0, t0                     # 1.0
    li      t0, 0x4008000000000000
    fmv.d.x f1, t0                     # 3.0
    li      t0, 0x0000000000000000
    fmv.d.x f2, t0                     # 0.0
    li      t0, 0x7fefffffffffffff
    fmv.d.x f3, t0                     # DBL_MAX
    li      t0, 0x7ff0000000000000
    fmv.d.x f4, t0                     # +inf
    li      t0, 0x3ff8000000000000
    fmv.d.x f5, t0                     # 1.5
    li      t0, 0x4000000000000000
    fmv.d.x f6, t0                     # 2.0

    # ---- P1：NX ----
    fdiv.d  f7, f0, f1                 # 1/3 → 不精确
    call    get_flags
    sd      t1, 0(tp)                  # w0
    andi    t2, t1, 0x01
    beqz    t2, err_p1

    # ---- P2：DZ（NX 保持）----
    fdiv.d  f7, f0, f2                 # 1/0 → DZ
    call    get_flags
    sd      t1, 8(tp)                  # w1
    andi    t2, t1, 0x08
    beqz    t2, err_p2
    andi    t2, t1, 0x01
    beqz    t2, err_p2                 # NX 必须仍为 1（累积）

    # ---- P3：OF（NX/DZ 保持）----
    fmul.d  f7, f3, f3                 # max*max → 上溢
    call    get_flags
    sd      t1, 16(tp)                 # w2
    andi    t2, t1, 0x04
    beqz    t2, err_p3
    andi    t2, t1, 0x09
    li      t3, 0x09
    bne     t2, t3, err_p3

    # ---- P4：NV（其余保持）----
    fmul.d  f7, f2, f4                 # 0*inf → 无效
    call    get_flags
    sd      t1, 24(tp)                 # w3
    andi    t2, t1, 0x10
    beqz    t2, err_p4
    andi    t2, t1, 0x0d
    li      t3, 0x0d
    bne     t2, t3, err_p4

    # ---- P5：软件清零 ----
    csrw    FCSR, zero
    csrr    t1, FCSR
    andi    t1, t1, 0x1f
    sd      t1, 32(tp)                 # w4
    bnez    t1, err_p5

    # ---- P6：精确运算不置位 ----
    fmul.d  f7, f5, f6                 # 1.5*2 = 3.0（精确）
    csrr    t1, FCSR
    andi    t1, t1, 0x1f
    sd      t1, 40(tp)                 # w5
    bnez    t1, err_p6
    fsd     f7, 48(tp)                 # w6
    ld      t2, 48(tp)
    li      t3, 0x4008000000000000     # 3.0
    bne     t2, t3, err_p6

    # ---- PASS ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# ---- 读 fcsr 低 5 位到 t1（不改变 fflags）----
    .balign 4
get_flags:
    csrr    t1, FCSR
    andi    t1, t1, 0x1f
    ret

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
err_p6:
    li      a0, ERR_P6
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
    sd      t5, 56(tp)
    j       err_trap
