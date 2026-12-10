# =============================================================================
# m6_csr_mcounterwen.S —— mcounterwen(0x7C9) 读写往返 + WARL 位
#
# 目的：PMU 域 CSR `mcounterwen`（0x7C9）在核内是否存在、复位值与位域是否符合
#       `spec/ip/pmu.md` §3.3（R3S1 §15.3.4 表 15.4，PDF p163）。
#
# 覆盖点：
#   P1 复位值 MUST 为 0（`spec/ip/pmu.md` §2「复位」列：0，归属 openpif_pmu）；
#   P2 写全 1 → 读回 MUST 为 `0xFFFF_FFFD`：bit1 是保留位（WARL，读 0），
#      bits[31:3]（HPM_n）与 bit2（MIR）、bit0（MCY）可读写；bits[63:32] 读 0；
#   P3 写 0 → 读回 0（可清）；
#   P4 单 bit 往返：bit3|bit2 = 0x0C（逐位授权写，而非整字哑寄存器）。
#
# 期望：P1..P4 全过 → tohost = 1（PASS）；任一失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/pmu.md §2（寄存器总表：mcounterwen 0x7C9 MRW 复位 0）
#   @spec-ref spec/ip/pmu.md §3.3（bit31:3 HPM_n / bit2 MIR / bit1 保留读 0 / bit0 MCY）
#   @spec-ref spec/ip/csr.md §3.1（PMU 域 0x7C9 由外部 claim：未集成时必须报
#             非法指令，而不是让别的模块抢先认领）
#   @scope-ref spec/ip/scope.md#2（第十五章 性能监测单元：M2 CSFM → M3 事件）
#
# signature（16 × 64 bit）：
#   w0 = P1 复位读回        w1 = P1 若 trap 的 mcause
#   w2 = P2 写全 1 后读回   w3 = P3 写 0 后读回   w4 = P4 单 bit 读回
#   w5 = 触发的 trap 的 mcause/诊断（失败时）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,              0x80002000
    .equ TOHOST,           0x80001000
    .equ CSR_MCOUNTERWEN,  0x7c9

    .equ ERR_ILL_READ,     1            # 读 0x7C9 被 trap（CSR 不存在/认领错误）
    .equ ERR_RESET,        2            # 复位值非 0
    .equ ERR_WARL,         3            # 写全 1 后读回不符（WARL 位/宽度错）
    .equ ERR_CLEAR,        4            # 写 0 后读回非 0
    .equ ERR_UNEXPECTED,   0x10         # 非预期 trap

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0

    # ---- P1：复位值 MUST 为 0 ----
    la      s6, p1_trapped
    csrr    t0, CSR_MCOUNTERWEN
    j       p1_eval
p1_trapped:
    sd      s7, 8(tp)                   # w1 = mcause（诊断：2 = 非法指令）
    li      a0, ERR_ILL_READ
    j       fail
p1_eval:
    sd      t0, 0(tp)                   # w0 = 复位读回
    bnez    t0, err_reset

    la      s6, err_unexpected

    # ---- P2：写全 1 → 读回 0xFFFF_FFFD ----
    li      t0, -1
    csrw    CSR_MCOUNTERWEN, t0
    csrr    t1, CSR_MCOUNTERWEN
    sd      t1, 16(tp)                  # w2
    li      t2, 0xfffffffd
    bne     t1, t2, err_warl

    # ---- P3：写 0 → 读回 0 ----
    csrw    CSR_MCOUNTERWEN, zero
    csrr    t3, CSR_MCOUNTERWEN
    sd      t3, 24(tp)                  # w3
    bnez    t3, err_clear

    # ---- P4：单 bit 往返（bit3 = HPM3 授权，bit2 = MIR）----
    li      t0, 0x0c
    csrw    CSR_MCOUNTERWEN, t0
    csrr    t1, CSR_MCOUNTERWEN
    sd      t1, 32(tp)                  # w4
    li      t2, 0x0c
    bne     t1, t2, err_warl

    # ---- PASS ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# =============================================================================
# 错误出口
# =============================================================================
    .balign 4
err_reset:
    li      a0, ERR_RESET
    j       fail
err_warl:
    li      a0, ERR_WARL
    j       fail
err_clear:
    li      a0, ERR_CLEAR
    j       fail
err_unexpected:
    li      a0, ERR_UNEXPECTED
fail:
    sd      s7, 40(tp)                  # w5 = 最近一次 trap 的 mcause（诊断）
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# 陷阱入口：记录 mcause，跳到探测点预设的恢复标签（s6）
# =============================================================================
    .balign 4
m_trap:
    csrr    s7, mcause
    csrw    mepc, s6
    mret
