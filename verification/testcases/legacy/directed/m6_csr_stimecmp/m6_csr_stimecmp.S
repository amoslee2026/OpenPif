# =============================================================================
# m6_csr_stimecmp.S —— stimecmp(0x14D)：门控、复位全 1、读写往返、S 视图
#
# 目的：S 态定时器比较寄存器 `stimecmp`（0x14D）的授权门控与存储行为。
#
# 覆盖点：
#   P1 `menvcfg.STCE=0` 时 M 态读 MUST 报非法指令（cause 2，mtval = 指令编码）；
#   P2 置 `menvcfg.STCE=1`（bit63）后 M 态读 MUST 成功，且复位值为
#      `0xFFFF_FFFF_FFFF_FFFF`（`spec/ip/pmu.md` §2 复位列，A-188 定案「全 1」）；
#   P3 M 态写 `0x0000_0000_0001_2340` → 读回逐位相同（64 bit 全宽存储）；
#   P4 S 态读：`mcounteren.TM=0` 时 MUST 非法（pmu.md §3.6「S/U 访问按 TM 门控」）；
#   P5 S 态读：`mcounteren.TM=1` 时 MUST 成功且读回 P3 写的值；
#   P6 S 态**写** `0x0000_0000_0002_0000`（STCE=1 且 TM=1）⇒ 合法；回 M 后读回新值。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/pmu.md §3.6（stimecmp：需 STCE & TM，复位全 1，S/U 受 TM 门控）
#   @spec-ref spec/ip/csr.md §2（`stimecmp` 读写条件行，R3S1 §19.2.6.1 图 19.23，PDF p387）
#   @spec-ref spec/design/assumptions.md#A-188（复位全 1 的采纳口径）
#   @scope-ref spec/ip/scope.md#2（第十五章 性能监测单元）
#
# signature：
#   w0/w1 = P1 的 mcause(2) / mtval
#   w2    = P2 复位读回（期望 0xFFFF_FFFF_FFFF_FFFF）
#   w3    = P3 写后读回
#   w4    = P4 S 态（TM=0）读的 mcause（期望 2）
#   w5    = P5 S 态（TM=1）读回
#   w6    = P6 S 态写后、M 态读回（期望 0x2_0000）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,            0x80002000
    .equ TOHOST,         0x80001000
    .equ CSR_STIMECMP,   0x14d
    .equ CSR_MENVCFG,    0x30a
    .equ CSR_MCOUNTEREN, 0x306

    .equ ERR_NO_ILL_STCE0, 1            # STCE=0 时未报非法
    .equ ERR_RESET_VAL,    2            # 复位值不是全 1
    .equ ERR_WR_RB,        3            # M 态写后读回不符
    .equ ERR_S_NO_ILL,     4            # TM=0 时 S 读未报非法
    .equ ERR_S_RD,         5            # TM=1 时 S 读值不符
    .equ ERR_S_WR,         6            # S 写未生效
    .equ ERR_UNEXPECTED,   0x10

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

    # ---- P1：STCE=0 ⇒ M 读非法 ----
    li      s7, 0
    csrr    s0, CSR_STIMECMP
    sd      s7, 0(tp)                   # w0 = mcause
    li      t0, 2
    bne     s7, t0, err_no_ill_stce0
    sd      s8, 8(tp)                   # w1 = mtval

    # ---- P2：置 STCE=1 后读复位值 ----
    li      t0, 0x8000000000000000
    csrs    CSR_MENVCFG, t0
    li      s7, 0
    csrr    s0, CSR_STIMECMP
    sd      s0, 16(tp)                  # w2
    bnez    s7, err_no_ill_stce0
    li      t0, -1
    bne     s0, t0, err_reset_val

    # ---- P3：M 写 + 读回 ----
    li      t1, 0x0000000000012340
    csrw    CSR_STIMECMP, t1
    csrr    s0, CSR_STIMECMP
    sd      s0, 24(tp)                  # w3
    bne     s0, t1, err_wr_rb

    # ---- 进 S（P4：TM=0 ⇒ 非法）----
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
    li      s7, 0
    csrr    s0, CSR_STIMECMP           # P4：TM=0 ⇒ 必须 trap（M handler 跳过该指令）
    sd      s7, 32(tp)                 # w4 = mcause
    li      t0, 2
    bne     s7, t0, err_s_no_ill
s_ecall1:
    ecall                              # → M：置 TM 后重入 S（P5）

    .balign 4
s_p5:
    li      s7, 0
    csrr    s0, CSR_STIMECMP           # P5：TM=1 ⇒ 合法
    sd      s7, 32(tp)                 # 覆盖为 0（诊断）
    sd      s0, 40(tp)                 # w5
    bnez    s7, err_s_rd
    li      t0, 0x0000000000012340
    bne     s0, t0, err_s_rd

    li      t1, 0x0000000000020000     # P6：S 写
    csrw    CSR_STIMECMP, t1
    li      s7, 0
    csrr    s0, CSR_STIMECMP
    bnez    s7, err_s_wr
    bne     s0, t1, err_s_wr
    ecall                              # → M：读回验证 + PASS

# =============================================================================
# 错误出口
# =============================================================================
    .balign 4
err_no_ill_stce0:
    li      a0, ERR_NO_ILL_STCE0
    j       fail
err_reset_val:
    li      a0, ERR_RESET_VAL
    j       fail
err_wr_rb:
    li      a0, ERR_WR_RB
    j       fail
err_s_no_ill:
    li      a0, ERR_S_NO_ILL
    j       fail
err_s_rd:
    li      a0, ERR_S_RD
    j       fail
err_s_wr:
    li      a0, ERR_S_WR
    j       fail
err_unexpected:
    li      a0, ERR_UNEXPECTED
fail:
    sd      s7, 56(tp)                 # w7 = 诊断
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# M 态陷阱入口
#   * ecall（cause 9）：阶段切换（置 mcounteren.TM 重入 S / 最终校验 PASS）
#   * 其它（本条用例里只可能是非法指令）：记录并**跳过**该指令（mepc += 4），
#     这样 P1/P4 的「期望非法」探针能直接落到下一条指令。
# =============================================================================
    .balign 4
m_trap:
    csrr    s7, mcause
    csrr    s8, mtval
    li      t0, 9
    beq     s7, t0, m_ecall
    csrr    t1, mepc
    addi    t1, t1, 4
    csrw    mepc, t1
    mret

m_ecall:
    csrr    t1, mepc
    la      t3, s_ecall1
    beq     t1, t3, m_set_tm
    # 第二次 ecall：S 写已回写，M 侧复核
    li      s7, 0
    csrr    s0, CSR_STIMECMP
    sd      s0, 48(tp)                  # w6
    li      t0, 0x0000000000020000
    bne     s0, t0, err_s_wr

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:  j       3b

m_set_tm:
    li      t0, 0x2                     # mcounteren.TM = bit1（表 15.1：time 与 stimecmp 同受 TM 门控）
    csrw    CSR_MCOUNTEREN, t0
    la      t0, s_p5
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0                 # MPP = S
    mret
