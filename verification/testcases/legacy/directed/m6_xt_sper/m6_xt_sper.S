# =============================================================================
# m6_xt_sper.S —— th.*cache.* 21 条的**权限门控矩阵**常驻用例（I-548）
#
# 规格依据
#   `spec/ip/csr.md:309`（MCPER.SPER=bit0，复位 1）+ A-169：
#     * M 态：不受 SPER 限制（`SPER=0/1` 都必须 0 陷阱）；
#     * S 态：`SPER=0` ⇒ 21 条全部 cause 2；`SPER=1` ⇒ 0 陷阱；
#     * U 态：由 `MXSTATUS.UCME(bit16)` 独立决定（`UCME=0` ⇒ 21 条全 trap，
#             `UCME=1` ⇒ 0 陷阱），与 SPER 正交。
#   指令集 = 表 3.9 的 18 条 + `l2cache.*` 3 条 = RTL 的 21 条（与
#   `m3_csr_ext2` §B 同一份编码）。
#
# 判据（强断言；任一不成立即 `tohost = (1<<16)|code`）
#   P1 M/SPER=0 → 0 陷阱；P2 M/SPER=1 → 0 陷阱
#   P3 S/SPER=0 → 21 陷阱；P4 S/SPER=1 → 0 陷阱
#   P5 U/UCME=0 → 21 陷阱；P6 U/UCME=1 → 0 陷阱
#   每个陷阱必须 `cause == 2` 且 `mtval == 该地址上的指令字`（`lw` 回读；
#   21 条均 4 B 对齐，不依赖 `mxstatus.MM`）。
#   六相位全过才写 `tohost = 1`。
#
# 错误码（`tohost = (1<<16)|code`）：相位×10 + 原因（1 = 计数不符，2 = cause/
# mtval 不符）。相位 1..6 与上表一一对应。
#
# 内存映射（与 `verification/tb/core` 的 AXI RAM / sysmap 复位值一致）
#   0x8000_0000 程序；0x8000_1000 tohost（Device/NC，写 1 = PASS）；
#   0x8000_2000 signature（每相位计数：sig[0..5] = P1..P6 的陷阱数）
#
# @spec-ref spec/ip/csr.md:309（MCPER.SPER / UCME 与 A-169 指令范围）
# @spec-ref reports/experiment/ledger.md 的 REG-SPER-MATRIX（矩阵出处）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ VA_OPND,  0x80003000          # CMO 操作数（Bare，PA=VA）

    .equ ERR_P1_CNT, 11
    .equ ERR_P1_VAL, 12
    .equ ERR_P2_CNT, 21
    .equ ERR_P2_VAL, 22
    .equ ERR_P3_CNT, 31
    .equ ERR_P3_VAL, 32
    .equ ERR_P4_CNT, 41
    .equ ERR_P4_VAL, 42
    .equ ERR_P5_CNT, 51
    .equ ERR_P5_VAL, 52
    .equ ERR_P6_CNT, 61
    .equ ERR_P6_VAL, 62

# ---------------------------------------------------------------------------
# 21 条 cache 维护指令（顺序固定；带 rs1 的 13 条取 s1 = x9）
#   编码 = 0x0b | (op<<20) 或 | (rs1<<15) | (op<<20)（与 m3_csr_ext2 同一口径）
# ---------------------------------------------------------------------------
    .macro CMO_SEQ
    .word (0x0b | (0x001 << 20))              # th.dcache.call
    .word (0x0b | (0x002 << 20))              # th.dcache.iall
    .word (0x0b | (0x003 << 20))              # th.dcache.ciall
    .word (0x0b | (0x015 << 20))              # th.l2cache.call
    .word (0x0b | (0x016 << 20))              # th.l2cache.iall
    .word (0x0b | (0x017 << 20))              # th.l2cache.ciall
    .word (0x0b | (0x010 << 20))              # th.icache.iall
    .word (0x0b | (0x011 << 20))              # th.icache.ialls
    .word (0x0b | (9 << 15) | (0x029 << 20))  # th.dcache.cpa
    .word (0x0b | (9 << 15) | (0x02a << 20))  # th.dcache.ipa
    .word (0x0b | (9 << 15) | (0x02b << 20))  # th.dcache.cipa
    .word (0x0b | (9 << 15) | (0x025 << 20))  # th.dcache.cva
    .word (0x0b | (9 << 15) | (0x027 << 20))  # th.dcache.civa
    .word (0x0b | (9 << 15) | (0x028 << 20))  # th.dcache.cpal1
    .word (0x0b | (9 << 15) | (0x024 << 20))  # th.dcache.cval1
    .word (0x0b | (9 << 15) | (0x030 << 20))  # th.icache.iva
    .word (0x0b | (9 << 15) | (0x038 << 20))  # th.icache.ipa
    .word (0x0b | (9 << 15) | (0x026 << 20))  # th.dcache.iva
    .word (0x0b | (9 << 15) | (0x021 << 20))  # th.dcache.csw
    .word (0x0b | (9 << 15) | (0x022 << 20))  # th.dcache.isw
    .word (0x0b | (9 << 15) | (0x023 << 20))  # th.dcache.cisw
    .endm

# 相位入口：清零计数（s3）与 cause/mtval 不符标志（s6）
    .macro PH_BEGIN
    li      s3, 0
    li      s6, 0
    .endm

# =============================================================================
# 启动（M 态，Bare）
# =============================================================================
_start:
    li      tp, SIG_BASE
    li      s3, 0
    li      s6, 0
    li      s1, VA_OPND
    la      t0, m_handler
    csrw    mtvec, t0
    la      t0, s_handler
    csrw    stvec, t0
    li      t0, (1<<2)                 # illegal → S（S/U 相位用；ecall 不委托）
    csrw    medeleg, t0
    li      t0, 0x400000               # MXSTATUS.CUSTISAEE=1
    csrs    mxstatus, t0
    li      t0, 0x3fffffffff           # PMP：TOR 覆盖 [0, 2^38)，S/U 可取指/访存
    csrw    pmpaddr0, t0
    li      t0, 0x0f
    csrw    pmpcfg0, t0

    # ---------------- P1：M / SPER=0 → 0 陷阱 ----------------
    PH_BEGIN
    csrw    0x7d9, zero                # SPER = 0
    CMO_SEQ
    bnez    s3, err_p1_cnt
    bnez    s6, err_p1_val
    sd      s3, 0(tp)                  # sig[0] = 0

    # ---------------- P2：M / SPER=1 → 0 陷阱 ----------------
    PH_BEGIN
    li      t0, 1
    csrw    0x7d9, t0                  # SPER = 1
    CMO_SEQ
    bnez    s3, err_p2_cnt
    bnez    s6, err_p2_val
    sd      s3, 8(tp)                  # sig[1] = 0

    # ---------------- P3：S / SPER=0 → 21 陷阱 ----------------
    PH_BEGIN
    csrw    0x7d9, zero                # SPER = 0（M 态写）
    la      t0, s_ph3
    csrw    mepc, t0
    li      t0, 0x1000
    csrc    mstatus, t0                # MPP = S
    li      t0, 0x800
    csrs    mstatus, t0
    li      t0, 0x80
    csrs    mstatus, t0                # MPIE
    mret
    .balign 4
s_ph3:
    CMO_SEQ
    li      s5, 21
    bne     s3, s5, err_p3_cnt
    bnez    s6, err_p3_val
    sd      s3, 16(tp)                 # sig[2] = 21
    ecall                              # S → M（ecall_s 未委托，进 m_handler 跳过）

    .balign 4
m_after3:
    # ---------------- P4：S / SPER=1 → 0 陷阱 ----------------
    PH_BEGIN
    li      t0, 1
    csrw    0x7d9, t0
    la      t0, s_ph4
    csrw    mepc, t0
    li      t0, 0x1000
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    li      t0, 0x80
    csrs    mstatus, t0
    mret
    .balign 4
s_ph4:
    CMO_SEQ
    bnez    s3, err_p4_cnt
    bnez    s6, err_p4_val
    sd      s3, 24(tp)                 # sig[3] = 0
    ecall

    .balign 4
m_after4:
    # ---------------- P5：U / UCME=0 → 21 陷阱 ----------------
    PH_BEGIN
    csrw    0x7d9, zero                # SPER=0（U 态不应受它影响）
    li      t0, 0x10000
    csrc    mxstatus, t0               # UCME = 0
    la      t0, s_ph5
    csrw    mepc, t0
    li      t0, 0x1000
    csrc    mstatus, t0                # MPP = S
    li      t0, 0x800
    csrs    mstatus, t0
    li      t0, 0x80
    csrs    mstatus, t0
    mret
    .balign 4
s_ph5:
    la      t0, u_ph5
    csrw    sepc, t0
    li      t0, 0x100
    csrc    sstatus, t0                # SPP = U
    sret
    .balign 4
u_ph5:
    CMO_SEQ
    li      s5, 21
    bne     s3, s5, err_p5_cnt
    bnez    s6, err_p5_val
    sd      s3, 32(tp)                 # sig[4] = 21
    ecall                              # U → M（ecall_u 未委托）

    .balign 4
m_after5:
    # ---------------- P6：U / UCME=1 → 0 陷阱 ----------------
    PH_BEGIN
    li      t0, 0x10000
    csrs    mxstatus, t0               # UCME = 1
    la      t0, s_ph6
    csrw    mepc, t0
    li      t0, 0x1000
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0
    li      t0, 0x80
    csrs    mstatus, t0
    mret
    .balign 4
s_ph6:
    la      t0, u_ph6
    csrw    sepc, t0
    li      t0, 0x100
    csrc    sstatus, t0
    sret
    .balign 4
u_ph6:
    CMO_SEQ
    bnez    s3, err_p6_cnt
    bnez    s6, err_p6_val
    sd      s3, 40(tp)                 # sig[5] = 0
    ecall

    .balign 4
pass:
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)                  # tohost = 1 → PASS
1:  j       1b

# =============================================================================
# 错误出口：tohost = (1<<16) | code
# =============================================================================
    .balign 4
err_p1_cnt: li a0, ERR_P1_CNT
            j   err_exit
err_p1_val: li a0, ERR_P1_VAL
            j   err_exit
err_p2_cnt: li a0, ERR_P2_CNT
            j   err_exit
err_p2_val: li a0, ERR_P2_VAL
            j   err_exit
err_p3_cnt: li a0, ERR_P3_CNT
            j   err_exit
err_p3_val: li a0, ERR_P3_VAL
            j   err_exit
err_p4_cnt: li a0, ERR_P4_CNT
            j   err_exit
err_p4_val: li a0, ERR_P4_VAL
            j   err_exit
err_p5_cnt: li a0, ERR_P5_CNT
            j   err_exit
err_p5_val: li a0, ERR_P5_VAL
            j   err_exit
err_p6_cnt: li a0, ERR_P6_CNT
            j   err_exit
err_p6_val: li a0, ERR_P6_VAL
            j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    csrw    satp, zero                 # 与其它 S 态用例同口径的兜底（全程 Bare）
    sfence.vma zero, zero
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# 陷阱入口
#   m_handler：ecall（cause 8/9/11）只跳过、不计数 ⇒ 相位间切回 M 用；
#   s_handler：只收 illegal（medeleg 只开 bit2）。
#   每个非 ecall 陷阱：s3++，并校验 cause==2 且 mtval==该地址指令字；
#   不符则 s6++（由各相位尾部统一判错，避免 handler 内发散）。
# =============================================================================
    .balign 4
m_handler:
    csrr    t3, mcause
    csrr    t4, mtval
    csrr    t5, mepc
    li      t6, 8
    beq     t3, t6, m_skip_m             # ecall_u → 回 M
    li      t6, 9
    beq     t3, t6, m_skip_m             # ecall_s → 回 M
    li      t6, 11
    beq     t3, t6, m_skip_m             # ecall_m
    addi    s3, s3, 1
    li      t6, 2
    bne     t3, t6, m_bad
    lw      t6, 0(t5)                    # 指令字（21 条均 4 B 对齐）
    bne     t4, t6, m_bad
    j       m_skip
m_bad:
    addi    s6, s6, 1
    j       m_skip
m_skip_m:
    # 相位间用 ecall 从 S/U 回到 M：把 MPP 置成 M(0b11)，否则 mret 会回到 S/U
    li      t6, 0x1800
    csrs    mstatus, t6
m_skip:
    addi    t5, t5, 4
    csrw    mepc, t5
    mret

    .balign 4
s_handler:
    csrr    t3, scause
    csrr    t4, stval
    csrr    t5, sepc
    addi    s3, s3, 1
    li      t6, 2
    bne     t3, t6, s_bad
    lw      t6, 0(t5)
    bne     t4, t6, s_bad
    j       s_skip
s_bad:
    addi    s6, s6, 1
s_skip:
    addi    t5, t5, 4
    csrw    sepc, t5
    sret
