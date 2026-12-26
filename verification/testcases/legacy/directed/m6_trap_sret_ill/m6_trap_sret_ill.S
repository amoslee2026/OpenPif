# =============================================================================
# m6_trap_sret_ill.S —— 非法 sret：U 态执行 / S 态且 mstatus.TSR=1
#
# 目的：钉住 `sret` 的两条非法条件（`spec/ip/exceptions.md` §3.5，
#       R3S1 §19.1.2.1 PDF p368 / §17.1.53 PDF p206）：
#   ① **U 态**执行 `sret` ⇒ 非法指令异常（cause 2，`mtval` = 指令编码 0x1020_0073）；
#   ② **S 态**且 `mstatus.TSR=1` ⇒ 非法指令异常（同样 cause 2 / mtval 编码）；
#   ③ 对照：清 `TSR` 后同一 S 态 `sret` MUST 合法执行，并按 `sepc` 跳转
#      （证明前两条的异常确实来自特权/TSR 判定，而不是 sret 整体坏掉）。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/exceptions.md §3.5（sret 仅 S 可执行；TSR=1 时 S 执行非法）
#   @spec-ref spec/ip/csr.md §2（非法指令异常的 mcause=2、mtval=指令编码，A-217 口径）
#   @ref rtl/exec/openpif_ex_sys.sv（priv_ill_c：`is_sret && (prv==U || (prv==S && TSR))`）
#   @scope-ref spec/ip/scope.md#2（第五章 异常与中断）
#
# signature：
#   w0/w1 = ① cause/mtval    w2/w3 = ② cause/mtval    w4 = ③ 到达标记
#   w5    = 意外 trap 的 mcause（诊断）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,      0x80002000
    .equ TOHOST,   0x80001000
    .equ MS_TSR,   0x00400000          # mstatus.TSR = bit22
    .equ MS_SPP,   0x00000100          # mstatus.SPP = bit8
    .equ SRET_ENC, 0x10200073

    .equ ERR_CAUSE_A, 1
    .equ ERR_MTVAL_A, 2
    .equ ERR_CAUSE_B, 3
    .equ ERR_MTVAL_B, 4
    .equ ERR_NO_EXEC, 5
    .equ ERR_UNEXPECTED, 0x10

_start:
    li      tp, SIG
    li      s0, 0                       # 阶段号
    la      t0, m_trap
    csrw    mtvec, t0

    # ---- PMP：entry1 = TOR [0, 0xFFFF_FFFC) RWX（S/U 取指与访存放行；M 无限制）----
    csrw    pmpaddr0, zero
    li      t0, 0x3fffffff
    csrw    pmpaddr1, t0
    li      t0, 0xf00                  # entry0 = OFF，entry1 = TOR|RWX
    csrw    pmpcfg0, t0

    # ---- ① 进 U 态执行 sret ----
    la      t0, u_sret
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0                 # MPP = U
    li      t0, 0x80
    csrs    mstatus, t0                 # MPIE
    mret

    .balign 4
u_sret:
    sret                                # MUST 非法

# =============================================================================
# M 态陷阱入口
# =============================================================================
    .balign 4
m_trap:
    csrr    t5, mcause
    csrr    t6, mtval
    li      t0, 9
    beq     t5, t0, m_ecall
    beqz    s0, ph_a
    li      t0, 1
    beq     s0, t0, ph_b
    sd      t5, 40(tp)                  # w5
    j       err_unexpected

ph_a:                                   # ① U 态 sret
    sd      t5, 0(tp)                   # w0（期望 2）
    sd      t6, 8(tp)                   # w1（期望 SRET_ENC）
    li      t0, 2
    bne     t5, t0, err_cause_a
    li      t0, SRET_ENC
    bne     t6, t0, err_mtval_a
    li      s0, 1
    # ---- ② 置 TSR，进 S 执行 sret ----
    li      t0, MS_TSR
    csrs    mstatus, t0
    la      t0, s_sret
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0                 # MPP = S
    mret

ph_b:                                   # ② S 态 + TSR=1
    sd      t5, 16(tp)                  # w2（期望 2）
    sd      t6, 24(tp)                  # w3（期望 SRET_ENC）
    li      t0, 2
    bne     t5, t0, err_cause_b
    li      t0, SRET_ENC
    bne     t6, t0, err_mtval_b
    li      s0, 2
    # ---- ③ 清 TSR；sepc=s_after、SPP=1；进 S 执行合法 sret ----
    li      t0, MS_TSR
    csrc    mstatus, t0
    la      t0, s_after
    csrw    sepc, t0
    li      t0, MS_SPP
    csrs    mstatus, t0
    la      t0, s_sret_ok
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
    li      t0, 0x800
    csrs    mstatus, t0                 # MPP = S
    mret

    .balign 4
s_sret:                                 # ② S 态 + TSR=1 → MUST 非法
    sret

    .balign 4
s_sret_ok:                              # ③ 合法 sret → 跳到 sepc = s_after
    sret

    .balign 4
s_after:                                # 到达即合法
    li      t0, 0xc0de
    sd      t0, 32(tp)                  # w4
    ecall                               # → M：PASS

m_ecall:
    li      t0, 2
    bne     s0, t0, err_unexpected
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:  j       3b

# =============================================================================
    .balign 4
err_cause_a:
    li      a0, ERR_CAUSE_A
    j       fail
err_mtval_a:
    li      a0, ERR_MTVAL_A
    j       fail
err_cause_b:
    li      a0, ERR_CAUSE_B
    j       fail
err_mtval_b:
    li      a0, ERR_MTVAL_B
    j       fail
err_no_exec:
    li      a0, ERR_NO_EXEC
    j       fail
err_unexpected:
    li      a0, ERR_UNEXPECTED
fail:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b
