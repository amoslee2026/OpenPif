# =============================================================================
# wt_csr_unimpl —— 「访问未实现 CSR 地址 → illegal instruction」单变量探针
#
# 目的：验证 openpif_csr 的 o_csr_access_illegal 接入 f_csr_impl() 之后，
#   * 未实现地址（RW 编码 0x3FF / RO 编码 0x7FF）的**读**与**写**都投递 cause 2；
#   * 真实存在的地址（平台 ID / 厂商扩展 / PMU / 触发器 / PMP）**不被**误判。
#
# signature（0x80002000，8×8B，低 32 位在前）：
#   w0 = 合法段结束时的 stage 序号（期望 10；0..9 表示在第几步之后中断）
#   w1 = mcor(0x7C2) 复位读值（期望 0）
#   w2 = mcor 写 1 后读回（自清 ⇒ 期望 0）
#   w3 = 陷阱总数（期望 4）
#   w4 = `csrr a0,0x3ff` 的 mtval（期望 0x3FF02573）
#   w5 = `csrw 0x3ff,a1` 的 mtval（期望 0x3FF59073）
#   w6 = `csrr a0,0x7ff` 的 mtval（期望 0x7FF02573）
#   w7 = `csrw 0xfff,a1` 的 mtval（期望 0xFFF59073）
#
# 退出协议：tohost = 1 → PASS；tohost = (1<<16)|code → FAIL。
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .equ ERR_LEGAL_TRAP,  21
    .equ ERR_MCOR_RST,    22
    .equ ERR_MCOR_WR,     23
    .equ ERR_ILL_COUNT,   24
    .equ ERR_ILL_CAUSE,   25
    .equ ERR_ILL_TVAL,    26

_start:
    li      tp, SIG_BASE
    li      s11, 0                  # 陷阱计数
    li      s7, 0                   # 最近一次 mcause
    li      s6, 0                   # 最近一次 mtval
    la      t0, m_handler
    csrw    mtvec, t0

    # menvcfg.STCE=1（bit63）：stimecmp 在 STCE=0 时任何特权级都非法（PMU 的
    # stcmp_gate_err，既有行为，与本实验无关），先打开再测「地址是否实现」。
    li      t1, 1
    slli    t1, t1, 63
    csrw    0x30a, t1

    # ---------------- 合法段：下列访问 MUST 不陷入 ----------------
    li      s0, 0
    csrr    a0, 0x301               # 1 misa
    addi    s0, s0, 1
    sd      s0, 0(tp)
    csrr    a0, 0xf11               # 2 mvendorid
    addi    s0, s0, 1
    sd      s0, 0(tp)
    csrr    a0, 0x7c7               # 3 mrvbr
    addi    s0, s0, 1
    sd      s0, 0(tp)
    csrr    a0, 0x3b0               # 4 pmpaddr0
    addi    s0, s0, 1
    sd      s0, 0(tp)
    csrr    a0, 0x7a0               # 5 tselect（触发器域 claim）
    addi    s0, s0, 1
    sd      s0, 0(tp)
    csrr    a0, 0xb03               # 6 mhpmcounter3（PMU 域 claim）
    addi    s0, s0, 1
    sd      s0, 0(tp)
    csrr    a0, 0x7c4               # 7 ECC 域 claim
    addi    s0, s0, 1
    sd      s0, 0(tp)
    csrr    a0, 0x100               # 8 sstatus（[9:8]=01，M 态合法）
    addi    s0, s0, 1
    sd      s0, 0(tp)
    csrr    a0, 0x5c2               # 9 ECC 域 claim（S 视图）
    addi    s0, s0, 1
    sd      s0, 0(tp)
    csrr    a0, 0x14d               # 10 stimecmp（PMU claim，M 态 STCE 无门槛）
    addi    s0, s0, 1
    sd      s0, 0(tp)

    li      t0, 0
    bne     s11, t0, err_legal
    # w0 保持最后一次 stage（=10）

    # mcor（0x7C2）：复位 0；操作位自清 ⇒ 写 1 后读回仍 0
    csrr    a0, 0x7c2
    sd      a0, 8(tp)               # w1
    bnez    a0, err_mcor_rst
    li      t1, 1
    csrw    0x7c2, t1
    csrr    a0, 0x7c2
    sd      a0, 16(tp)              # w2
    bnez    a0, err_mcor_wr

    # ---------------- 非法段：未实现地址读写都必须 cause 2 ----------------
    # I.1 读未实现、RW 编码（[11:10]=00）的 0x3FF
    csrr    a0, 0x3ff
    li      t0, 1
    bne     s11, t0, err_ill_count
    li      t1, 2
    bne     s7, t1, err_ill_cause
    sd      s6, 32(tp)              # w4

    # I.2 写未实现、RW 编码的 0x3FF（csrw → rs1=a1）
    li      a1, 0x1234
    csrw    0x3ff, a1
    li      t0, 2
    bne     s11, t0, err_ill_count
    bne     s7, t1, err_ill_cause
    sd      s6, 40(tp)              # w5

    # I.3 读未实现、RO 编码（[11:10]=11）的 0x7FF
    csrr    a0, 0x7ff
    li      t0, 3
    bne     s11, t0, err_ill_count
    bne     s7, t1, err_ill_cause
    sd      s6, 48(tp)              # w6

    # I.4 写未实现、RO 编码的 0xFFF
    csrw    0xfff, a1
    li      t0, 4
    bne     s11, t0, err_ill_count
    bne     s7, t1, err_ill_cause
    sd      s6, 56(tp)              # w7

    sd      s11, 24(tp)             # w3 = 4

    # mtval 逐条精确比对（指令编码）
    ld      t2, 32(tp)
    li      t3, 0x3ff02573
    bne     t2, t3, err_ill_tval
    ld      t2, 40(tp)
    li      t3, 0x3ff59073
    bne     t2, t3, err_ill_tval
    ld      t2, 48(tp)
    li      t3, 0x7ff02573
    bne     t2, t3, err_ill_tval
    ld      t2, 56(tp)
    li      t3, 0xfff59073
    bne     t2, t3, err_ill_tval

    # ---------------- PASS ----------------
    li      a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
1:  j       1b

err_legal:      li a0, ERR_LEGAL_TRAP
                j  err_exit
err_mcor_rst:   li a0, ERR_MCOR_RST
                j  err_exit
err_mcor_wr:    li a0, ERR_MCOR_WR
                j  err_exit
err_ill_count:  li a0, ERR_ILL_COUNT
                j  err_exit
err_ill_cause:  li a0, ERR_ILL_CAUSE
                j  err_exit
err_ill_tval:   li a0, ERR_ILL_TVAL
                j  err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# M 态陷阱入口：记录 cause/tval，计数，mepc += 4（全是 4 字节指令）
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    csrr    t4, mtval
    mv      s7, t5
    mv      s6, t4
    addi    s11, s11, 1
    addi    t6, t6, 4
    csrw    mepc, t6
    mret
