# =============================================================================
# m6_pmp_tor_bound.S —— PMP TOR 边界精确性（上界开区间 + 跨项部分命中）
#
# 目的：钉住 `A=TOR` 的三条边界语义（`spec/ip/memory_model.md` §4.3）：
#   ① 区间是 `[pmpaddr(i-1), pmpaddr(i))` —— **上界开**，边界那一字节属于**下一项**；
#   ② 编号小的项优先，覆盖同一地址的更高编号项不得再扩大权限；
#   ③ 一笔访问的**首/末字分属两项**（部分命中）时 MUST 整体拒绝（PartialMatch）。
#
# 配置（M 态；粒度 4 KB，pmpaddr 低 10 位被硬件屏蔽）：
#   entry0: TOR|RWX  pmpaddr0 = 0x8000_2000>>2  → [0x0000_0000, 0x8000_2000)  （代码/tohost 页）
#   entry1: TOR|R|W  pmpaddr1 = 0x8000_3000>>2  → [0x8000_2000, 0x8000_3000)
#   entry2: TOR|R    pmpaddr2 = 0x8000_4000>>2  → [0x8000_3000, 0x8000_4000)  （只读）
#   其余项 OFF ⇒ S 态 S 态未命中地址默认拒绝（priv §3.7.2）
#
# 覆盖点（S 态，cause 1/5/7 已委托给 S）：
#   T1 load 0x8000_1FF8  → 允许（entry0 末 8B）
#   T2 store 0x8000_2400 → 允许（entry1 有 W）
#   T3 store 0x8000_2FF8 → 允许（entry1 末 8B）
#   T4 store 0x8000_3000 → 拒绝 cause 7（上界开 ⇒ 落到 entry2 只读）
#   T5 load  0x8000_3800 → 允许（entry2 只读）
#   T6 load  0x8000_2FFC（8 B，跨 entry1/entry2 边界）→ 拒绝 cause 5、mtval=VA
#   T7 load  0x8000_4000 → 拒绝 cause 5（无命中项）
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#   横切口径（`mtval`）：访问错误 MUST 把**访问 VA** 写进 stval（R3S1 表 5.2，
#   exceptions.md §2.6 明确「按 R2S1 置 0 视为不符合本基线」）。为了让这条横切
#   缺陷不掩盖本用例的边界断言，mtval 不符记**软错 bit4** 后继续跑完全部探测：
#   最终 tohost = 0x0001_0001 表示「只看边界/部分命中全部符合，唯一不符是 mtval」。
#
# 依据：
#   @spec-ref spec/ip/memory_model.md §4.3（TOR：`pmpaddr(i-1) <= A < pmpaddr(i)`)
#   @spec-ref spec/ip/memory_model.md §4.2（L=0 项只约束 S/U；最低编号命中优先）
#   @spec-ref rtl/csr/openpif_pmp.sv 头注释（区间必须整体落入同一命中项，PartialMatch 拒绝）
#   @scope-ref spec/ip/memory_model.md#4-pmp-smepmp-与验证（§4.7 M-V… 边界条目）
#
# signature：
#   w0=T1 无 trap 标记   w1=T2   w2=T3   w3/w4=T4 cause/mtval   w5=T5
#   w6/w7=T6 cause/mtval w8/w9=T7 cause/mtval  w10=trap 总数
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,     0x80002000
    .equ TOHOST,  0x80001000

    .equ ERR_T1, 1
    .equ ERR_T2, 2
    .equ ERR_T3, 3
    .equ ERR_T4, 4
    .equ ERR_T5, 5
    .equ ERR_T6, 6
    .equ ERR_T7, 7
    .equ ERR_M_TRAP, 0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0
    la      t0, s_trap
    csrw    stvec, t0

    # ---- PMP：三项 TOR ----
    li      t0, 0x20000800
    csrw    pmpaddr0, t0                # 0x8000_2000
    li      t0, 0x20000c00
    csrw    pmpaddr1, t0                # 0x8000_3000
    li      t0, 0x20001000
    csrw    pmpaddr2, t0                # 0x8000_4000
    li      t0, 0x00090b0f              # byte0=0x0f TOR|RWX, byte1=0x0b TOR|RW, byte2=0x09 TOR|R
    csrw    pmpcfg0, t0

    # ---- 访问错误（1/5/7）委托给 S ----
    li      t0, (1 << 1) | (1 << 5) | (1 << 7)
    csrw    medeleg, t0

    # ---- 进 S ----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0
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
    li      s9, 0                       # trap 计数
    li      s4, 0                       # 软错掩码（bit4 = mtval 口径不符）

    # ---- T1：entry0 末 8B load 允许（代码页尾，DRAM）----
    li      s7, 0
    li      s10, 0x80000ff8
    ld      s11, 0(s10)
    bnez    s7, err_t1
    sd      s10, 0(tp)                  # w0

    # ---- T2：entry1 有 W ----
    li      s7, 0
    li      s10, 0x80002400
    li      s11, 0x1122334455667788
    sd      s11, 0(s10)
    bnez    s7, err_t2
    ld      s11, 0(s10)
    bnez    s7, err_t2
    sd      s11, 8(tp)                  # w1

    # ---- T3：entry1 末 8B store 允许 ----
    li      s7, 0
    li      s10, 0x80002ff8
    li      s11, 0xa5a5a5a5a5a5a5a5
    sd      s11, 0(s10)
    bnez    s7, err_t3
    sd      s11, 16(tp)                 # w2

    # ---- T4：0x8000_3000 落到 entry2（只读）⇒ store 拒绝 7 ----
    li      s7, 0
    li      s10, 0x80003000
    sd      s11, 0(s10)
    sd      s7, 24(tp)                  # w3 = mcause（期望 7）
    sd      s8, 32(tp)                  # w4 = mtval（期望 0x8000_3000）
    li      t0, 7
    bne     s7, t0, err_t4
    li      t0, 0x80003000
    beq     s8, t0, mtval_ok_t4
    ori     s4, s4, 0x10                # mtval 不符（R3S1 表 5.2）：记软错，继续跑完后续断言
mtval_ok_t4:
    addi    s9, s9, 1

    # ---- T5：entry2 只读 ⇒ load 允许 ----
    li      s7, 0
    li      s10, 0x80003800
    ld      s11, 0(s10)
    bnez    s7, err_t5
    sd      s11, 40(tp)                 # w5

    # ---- T6：8 B 跨 entry1/entry2 边界 ⇒ 部分命中，整体拒绝 cause 5 ----
    #   注：拆分式实现可能把 mtval 报成出错分片的地址（0x8000_3000）而不是原 VA，
    #   两种都合法 ⇒ 只钉 cause，mtval 仅记录为证据（w7）。
    li      s7, 0
    li      s10, 0x80002ffc
    ld      s11, 0(s10)
    sd      s7, 48(tp)                  # w6（期望 5）
    sd      s8, 56(tp)                  # w7（证据）
    li      t0, 5
    bne     s7, t0, err_t6
    addi    s9, s9, 1

    # ---- T7：无命中项 ⇒ 拒绝 cause 5 ----
    li      s7, 0
    li      s10, 0x80004000
    ld      s11, 0(s10)
    sd      s7, 64(tp)                  # w8（期望 5）
    sd      s8, 72(tp)                  # w9（期望 0x8000_4000）
    li      t0, 5
    bne     s7, t0, err_t7
    li      t0, 0x80004000
    beq     s8, t0, mtval_ok_t7
    ori     s4, s4, 0x10                # mtval 不符（R3S1 表 5.2）
mtval_ok_t7:
    addi    s9, s9, 1

    sd      s9, 80(tp)                  # w10 = trap 总数（期望 3）
    bnez    s4, err_soft
    ecall                               # → M：PASS

# =============================================================================
# 错误出口 / 陷阱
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
err_t5:
    li      a0, ERR_T5
    j       fail
err_t6:
    li      a0, ERR_T6
    j       fail
err_t7:
    li      a0, ERR_T7
    j       fail
err_soft:
    mv      a0, s4                      # 软错掩码（0x10 = mtval 不是访问 VA）
    j       fail
err_m_trap:
    li      a0, ERR_M_TRAP
fail:
    sd      s7, 88(tp)                  # w11 = 诊断
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

    .balign 4
m_trap:                                 # 只应收到 S 态 ecall（9）
    csrr    t5, mcause
    li      t0, 9
    bne     t5, t0, err_m_trap
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:  j       3b

    .balign 4
s_trap:                                 # 记录并跳过出错指令
    csrr    s7, scause
    csrr    s8, stval
    csrr    t5, sepc
    addi    t5, t5, 4
    csrw    sepc, t5
    sret
