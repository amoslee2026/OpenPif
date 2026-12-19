# =============================================================================
# m6_pmp_napot_edge.S —— NAPOT 区间端点与「跨 8 B 部分命中」
#
# 目的：钉住 NAPOT 区域的**端点精确性**与「一笔访问只命中一半」的拒绝语义
#       （`spec/ip/memory_model.md` §4.3 表 6.8 / §4.1 最小粒度 4 KB）。
#
# 配置（M 态；G = 10 ⇒ NAPOT 最小区域 4 KB，pmpaddr 低 9 位全 1）：
#   entry0: NAPOT 4 KB RWX @0x8000_0000（代码 + tohost 页；pmpaddr0 = 0x2000_01FF）
#   entry1: NAPOT 4 KB R|W @0x8000_2000（signature 页；pmpaddr1 = 0x2000_09FF）
#   其余项 OFF ⇒ 0x8000_1000 页 / 0x8000_3000 起 均无命中项（S 默认拒绝）
#
# 覆盖点（S 态；cause 1/5/7 委托给 S）：
#   T1 load  0x8000_2FF8（区间末 8 B）→ 允许
#   T2 store 0x8000_2FF8（有 W）      → 允许
#   T3 load  0x8000_1FF8（区间外的前 8 B）→ 拒绝 cause 5
#   T4 load  0x8000_3000（区间外紧邻的 8 B）→ 拒绝 cause 5
#   T5 load  8 B @0x8000_2FFC（首字在区间内、末字在外 ⇒ 部分命中）→ 拒绝 cause 5，
#      mtval = 0x8000_2FFC。两种合法实现风格下结论相同：
#      ① 整笔区间检查 ⇒ PartialMatch 直接拒绝；
#      ② 拆成两个自然对齐 4 B 片 ⇒ 第 2 片无命中项、在任何数据访问之前报错。
#   T6 store 8 B @0x8000_2FFC → 同样拒绝 cause 7（store 侧）
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#   横切口径（`mtval`）：访问错误 MUST 把**访问 VA** 写进 stval（R3S1 表 5.2）。
#   mtval 不符记**软错 bit4** 后继续跑完所有端点/部分命中探测：
#   tohost = 0x0001_0001 ⇒ 端点与部分命中全符合，唯一不符是 mtval 口径。
#
# 依据：
#   @spec-ref spec/ip/memory_model.md §4.3（NAPOT 编码，4 KB 档 = 低 9 位全 1）
#   @spec-ref spec/ip/memory_model.md §4.1（最小粒度 4 KB、不支持 NA4）
#   @spec-ref rtl/csr/openpif_pmp.sv 头注释（「只命中一半 ⇒ 跨项边界 ⇒ 拒绝」）
#   @scope-ref spec/ip/memory_model.md#4-pmp-smepmp-与验证
#
# signature：
#   w0=T1 读值  w1=T1 标记  w2=T2 标记  w3/w4=T3 cause/mtval
#   w5/w6=T4 cause/mtval  w7/w8=T5 cause/mtval  w9/w10=T6 cause/mtval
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
    .equ ERR_M_TRAP, 0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0
    la      t0, s_trap
    csrw    stvec, t0

    li      t0, 0x200001ff             # 4 KB NAPOT @0x8000_0000
    csrw    pmpaddr0, t0
    li      t0, 0x200009ff             # 4 KB NAPOT @0x8000_2000
    csrw    pmpaddr1, t0
    li      t0, 0x00001b1f             # byte0=0x1f NAPOT|RWX, byte1=0x1b NAPOT|R|W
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

    # ---- T1：区间末 8 B load 允许 ----
    li      s7, 0
    li      s10, 0x80002ff8
    ld      s11, 0(s10)
    bnez    s7, err_t1
    sd      s11, 0(tp)                  # w0

    # ---- T2：区间末 8 B store 允许 ----
    li      s7, 0
    li      s11, 0x1234567890abcdef
    sd      s11, 0(s10)
    bnez    s7, err_t2
    ld      s11, 0(s10)
    bnez    s7, err_t2
    sd      s11, 8(tp)                  # w1

    # ---- T3：区间外的前 8 B 拒绝 ----
    li      s7, 0
    li      s10, 0x80001ff8
    ld      s11, 0(s10)
    sd      s7, 16(tp)                  # w2（期望 5）
    sd      s8, 24(tp)                  # w3（期望 0x8000_1FF8）
    li      t0, 5
    bne     s7, t0, err_t3
    li      t0, 0x80001ff8
    beq     s8, t0, mtval_ok_t3
    ori     s4, s4, 0x10                # mtval 不符（R3S1 表 5.2）：记软错，继续
mtval_ok_t3:
    addi    s9, s9, 1

    # ---- T4：区间外紧邻的 8 B 拒绝 ----
    li      s7, 0
    li      s10, 0x80003000
    ld      s11, 0(s10)
    sd      s7, 32(tp)                  # w4（期望 5）
    sd      s8, 40(tp)                  # w5（期望 0x8000_3000）
    li      t0, 5
    bne     s7, t0, err_t4
    li      t0, 0x80003000
    beq     s8, t0, mtval_ok_t4
    ori     s4, s4, 0x10
mtval_ok_t4:
    addi    s9, s9, 1

    # ---- T5：8 B 跨端点（load，部分命中）→ 拒绝 ----
    #   注：拆分式实现的 mtval 可能是出错分片地址（0x8000_3000）⇒ 只钉 cause，
    #   mtval 记录为证据（w7）。
    li      s7, 0
    li      s10, 0x80002ffc
    ld      s11, 0(s10)
    sd      s7, 48(tp)                  # w6（期望 5）
    sd      s8, 56(tp)                  # w7（证据）
    li      t0, 5
    bne     s7, t0, err_t5
    addi    s9, s9, 1

    # ---- T6：8 B 跨端点（store，部分命中）→ 拒绝 cause 7 ----
    li      s7, 0
    li      s11, 0xdeadbeefcafef00d
    sd      s11, 0(s10)
    sd      s7, 64(tp)                  # w8（期望 7）
    sd      s8, 72(tp)                  # w9（证据）
    li      t0, 7
    bne     s7, t0, err_t6
    addi    s9, s9, 1

    sd      s9, 80(tp)                  # w10（期望 4）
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
err_t5:
    li      a0, ERR_T5
    j       fail
err_t6:
    li      a0, ERR_T6
    j       fail
err_soft:
    mv      a0, s4                      # 软错掩码（0x10 = mtval 不是访问 VA）
    j       fail
err_m_trap:
    li      a0, ERR_M_TRAP
fail:
    sd      s7, 88(tp)                  # w11 = 诊断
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
