# =============================================================================
# m6_pmp_tor_pred_off.S —— TOR 下界取自「前一项 pmpaddr」，即使前一项 A=OFF
#
# 目的：钉住 TOR 下界的**唯一**来源（`spec/ip/memory_model.md` §4.3）：
#   `A(i)=TOR ⇒ 区间 = [pmpaddr(i-1), pmpaddr(i))`，`i=0` 时下界为 0；
#   规范**没有**「前一项 A=OFF 就退化为 0」这一分支。若实现把 OFF 前驱当成
#   「无下界」，一项 TOR 就会隐式放行 `[0, pmpaddr(i))` —— 权限被静默放大。
#
# 配置：
#   entry0: NAPOT 4 KB RWX @0x8000_0000  （代码/tohost 页；pmpaddr0=0x2000_01FF）
#   entry1: A=OFF（不匹配任何地址），pmpaddr1 = 0x8000_2000>>2 = 0x2000_0800
#   entry2: TOR|RWX，pmpaddr2 = 0x8000_4000>>2 ⇒ 区间 [0x8000_2000, 0x8000_4000)
#   ⇒ 0x8000_1800 **不在**任何命中项内（S 态默认拒绝）；
#      若下界被错算成 0，它就会落在 entry2 里被放行。
#
# 覆盖点（S 态；cause 1/5/7 委托给 S）：
#   T1 store 0x8000_2800 → 允许（entry2 内部）
#   T2 load  0x8000_1800 → 拒绝 cause 5（下界外；错误实现会放行）
#   T3 load  0x8000_3800 → 允许（上界内）
#   T4 load  0x8000_4800 → 拒绝 cause 5（上界外、无命中项）
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#   横切口径（`mtval`）：访问错误 MUST 把**访问 VA** 写进 stval（R3S1 表 5.2）。
#   mtval 不符记**软错 bit4** 后继续：tohost = 0x0001_0001 ⇒ 「TOR 下界取自
#   OFF 前驱的 pmpaddr」等断言全部符合，唯一不符是 mtval 口径。
#
# 依据：
#   @spec-ref spec/ip/memory_model.md §4.3（TOR 命中条件与 i=0 下界为 0）
#   @spec-ref rtl/csr/openpif_pmp.sv::f_allowed_range（lo 取 `pmpaddr_q[i-1]`，不查 A）
#   @scope-ref spec/ip/memory_model.md#4-pmp-smepmp-与验证
#
# signature：
#   w0=T1 标记  w1/w2=T2 cause/mtval  w3=T3 读值  w4/w5=T4 cause/mtval  w6=trap 总数
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,     0x80002000
    .equ TOHOST,  0x80001000

    .equ ERR_T1, 1
    .equ ERR_T2, 2
    .equ ERR_T3, 3
    .equ ERR_T4, 4
    .equ ERR_M_TRAP, 0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0
    la      t0, s_trap
    csrw    stvec, t0

    li      t0, 0x200001ff             # 4 KB NAPOT @0x8000_0000（k=9 ⇒ 低 9 位全 1）
    csrw    pmpaddr0, t0
    li      t0, 0x20000800             # 0x8000_2000（entry1 A=OFF 时仍作 entry2 下界）
    csrw    pmpaddr1, t0
    li      t0, 0x20001000             # 0x8000_4000（entry2 上界，开区间）
    csrw    pmpaddr2, t0
    li      t0, 0x000f001f             # byte0=0x1f NAPOT|RWX, byte1=0x00 OFF, byte2=0x0f TOR|RWX
    csrw    pmpcfg0, t0

    li      t0, (1 << 1) | (1 << 5) | (1 << 7)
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
    li      s4, 0                       # 软错掩码（bit4 = mtval 口径不符）

    # ---- T1：区间内 store 允许 ----
    li      s7, 0
    li      s10, 0x80002800
    li      s11, 0x0f0f0f0f0f0f0f0f
    sd      s11, 0(s10)
    bnez    s7, err_t1
    ld      s11, 0(s10)
    bnez    s7, err_t1
    sd      s11, 0(tp)                  # w0

    # ---- T2：下界外（0x8000_1800）必须拒绝 ----
    li      s7, 0
    li      s10, 0x80001800
    ld      s11, 0(s10)
    sd      s7, 8(tp)                   # w1（期望 5）
    sd      s8, 16(tp)                  # w2（期望 0x8000_1800）
    li      t0, 5
    bne     s7, t0, err_t2
    li      t0, 0x80001800
    beq     s8, t0, mtval_ok_t2
    ori     s4, s4, 0x10                # mtval 不符（R3S1 表 5.2）：记软错，继续
mtval_ok_t2:
    addi    s9, s9, 1

    # ---- T3：上界内 load 允许 ----
    li      s7, 0
    li      s10, 0x80003800
    ld      s11, 0(s10)
    bnez    s7, err_t3
    sd      s11, 24(tp)                 # w3

    # ---- T4：上界外（0x8000_4800）拒绝 ----
    li      s7, 0
    li      s10, 0x80004800
    ld      s11, 0(s10)
    sd      s7, 32(tp)                  # w4
    sd      s8, 40(tp)                  # w5
    li      t0, 5
    bne     s7, t0, err_t4
    li      t0, 0x80004800
    beq     s8, t0, mtval_ok_t4
    ori     s4, s4, 0x10
mtval_ok_t4:
    addi    s9, s9, 1

    sd      s9, 48(tp)                  # w6（期望 2）
    bnez    s4, err_soft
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
err_soft:
    mv      a0, s4                      # 软错掩码（0x10 = mtval 不是访问 VA）
    j       fail
err_m_trap:
    li      a0, ERR_M_TRAP
fail:
    sd      s7, 56(tp)
    li      s5, 1                       # 错误标记：让 M 态 handler 写 tohost
    ecall                               # 本用例的 tohost 页不在任何 PMP 项内（S 态不可写）
2:  j       2b

    .balign 4
m_trap:
    csrr    t5, mcause
    li      t0, 9
    bne     t5, t0, err_m_trap2
    bnez    s5, fail_tohost
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:  j       3b

    .balign 4
err_m_trap2:
    li      s5, 1
fail_tohost:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
4:  j       4b

    .balign 4
s_trap:
    csrr    s7, scause
    csrr    s8, stval
    csrr    t5, sepc
    addi    t5, t5, 4
    csrw    sepc, t5
    sret
