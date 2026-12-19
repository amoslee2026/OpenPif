# =============================================================================
# m2_amo_ext.S —— RV64A 覆盖薄弱点的最小定向用例（m2_amo 的补充，不替代它）
#
# 目的（m2_amo 未覆盖或只覆盖一半的组合）：
#   E1  lr.w → sc.w 同址同宽（4 B 预留的成功路径；m2_amo 只测了 lr.w→sc.d 失败
#       与 lr.d→sc.w 成功）
#   E2  无预留的 sc.w（rd=1、零写）
#   E3  lr.w/sc.w 落在 8 B 槽的 +4（4 B 对齐、非 8 B 对齐）——`.W` 的 lane 移位
#   E4  `.aq` / `.rl` / `.aqrl` 修饰位不改变语义：
#       amoswap.d.aq、amoadd.w.rl、amoswap.w.aqrl、lr.d.aq、sc.d.rl
#   E5  lr.d（8 B 预留）→ sc.w.rl（4 B 子集）成功，且只改低 4 B
#
# 判据：任一自检失配 ⇒ tohost=(1<<16)|err；全过 ⇒ tohost=1。
#   `w0 = err`（0 = PASS）写入 signature，便于外部诊断；err 取首个失败的
#   用例编号（见每个 CHECK 的第二操作数）。
#
# 内存映射（与 verification/tb/harness/openpif_ooo_main.cpp 一致）：
#   0x8000_0000 复位桩（j 到 0x8000_3000）
#   0x80002000 signature   0x80001000 tohost    0x8000_3000 A 数据区
#
# @spec-ref RISC-V Unprivileged ISA 2.1 §8（A 扩展：aq/rl 位、LR/SC 预留集）
# =============================================================================

    .section .text.start
    .globl _start
_start:
    j    real_start

    .section .text
real_start:
    .equ SIG_BASE,  0x80002000
    .equ TOHOST,    0x80001000
    .equ DATA_BASE, 0x80003000

    li      tp, SIG_BASE
    la      t0, m_handler
    csrw    mtvec, t0
    li      s11, 0                  # 记录最近一次 mcause
    li      a6, 0                   # err（0 = 通过）
    li      t2, DATA_BASE

# ---------------------------------------------------------------------------
# E1 lr.w → sc.w 同址成功：rd(old, 符号扩展) / rd(sc)=0 / 内存只改低 4 B
# ---------------------------------------------------------------------------
    li      t1, 0x1122334455667788
    sd      t1, 0(t2)
    lr.w    a0, (t2)
    li      t3, 0x0000000055667788
    bne     a0, t3, fail1
    li      a1, 0xDEADBEEF
    sc.w    a2, a1, (t2)
    bnez    a2, fail1
    ld      t5, 0(t2)
    li      t6, 0x11223344DEADBEEF
    bne     t5, t6, fail1
    j       e2
fail1:  li      a6, 1
        j       report

# ---------------------------------------------------------------------------
# E2 无预留的 sc.w：rd=1 且零写
# ---------------------------------------------------------------------------
e2:
    li      t1, 0x1020304050607080
    sd      t1, 0(t2)
    li      a1, 0xFFFFFFFFFFFFFFFF
    sc.w    a2, a1, (t2)
    li      t3, 1
    bne     a2, t3, fail2
    ld      t5, 0(t2)
    bne     t5, t1, fail2
    j       e3
fail2:  li      a6, 2
        j       report

# ---------------------------------------------------------------------------
# E3 lr.w/sc.w 在 8 B 槽的 +4（4 B 对齐、非 8 B 对齐）
#    init 0x1122334455667788；lr.w(+4) 旧值 = 0x11223344；
#    sc.w(+4)=0xCAFEBABE 成功 ⇒ 内存 0xCAFEBABE55667788
# ---------------------------------------------------------------------------
e3:
    addi    t4, t2, 4
    li      t1, 0x1122334455667788
    sd      t1, 0(t2)
    lr.w    a0, (t4)
    li      t3, 0x0000000011223344
    bne     a0, t3, fail3
    li      a1, 0xCAFEBABE
    sc.w    a2, a1, (t4)
    bnez    a2, fail3
    ld      t5, 0(t2)
    li      t6, 0xCAFEBABE55667788
    bne     t5, t6, fail3
    j       e4
fail3:  li      a6, 3
        j       report

# ---------------------------------------------------------------------------
# E4 .aq/.rl/.aqrl 修饰位：语义与无修饰一致
# ---------------------------------------------------------------------------
e4:
    # (a) amoswap.d.aq：old=0x0123456789ABCDEF，new=0xFEDCBA9876543210
    li      t1, 0x0123456789ABCDEF
    sd      t1, 0(t2)
    li      t0, 0xFEDCBA9876543210
    amoswap.d.aq t3, t0, (t2)
    li      t4, 0x0123456789ABCDEF
    bne     t3, t4, fail4
    ld      t5, 0(t2)
    li      t6, 0xFEDCBA9876543210
    bne     t5, t6, fail4

    # (b) amoadd.w.rl：init 0x111111117FFFFFFF + 1 ⇒ 0x1111111180000000，
    #     rd = 旧值低 32 的符号扩展 = 0x000000007FFFFFFF
    li      t1, 0x111111117FFFFFFF
    sd      t1, 0(t2)
    li      t0, 1
    amoadd.w.rl t3, t0, (t2)
    li      t4, 0x000000007FFFFFFF
    bne     t3, t4, fail4
    ld      t5, 0(t2)
    li      t6, 0x1111111180000000
    bne     t5, t6, fail4

    # (c) amoswap.w.aqrl：init 0xAABBCCDD00000000，new=0x7FFFFFFF
    #     ⇒ rd=0（旧低 32），内存 0xAABBCCDD7FFFFFFF
    li      t1, 0xAABBCCDD00000000
    sd      t1, 0(t2)
    li      t0, 0x7FFFFFFF
    amoswap.w.aqrl t3, t0, (t2)
    bnez    t3, fail4
    ld      t5, 0(t2)
    li      t6, 0xAABBCCDD7FFFFFFF
    bne     t5, t6, fail4

    # (d) lr.d.aq → sc.d.rl 成功
    li      t1, 0x8000000000000001
    sd      t1, 0(t2)
    lr.d.aq a0, (t2)
    bne     a0, t1, fail4
    li      a1, 0x1234
    sc.d.rl a2, a1, (t2)
    bnez    a2, fail4
    ld      t5, 0(t2)
    li      t6, 0x1234
    bne     t5, t6, fail4
    j       e5
fail4:  li      a6, 4
        j       report

# ---------------------------------------------------------------------------
# E5 lr.d（8 B 预留）→ sc.w.rl（4 B 子集）成功，且只改低 4 B
# ---------------------------------------------------------------------------
e5:
    li      t1, 0x1122334455667788
    sd      t1, 0(t2)
    lr.d    a0, (t2)
    bne     a0, t1, fail5
    li      a1, 0xAABBCCDD
    sc.w.rl a2, a1, (t2)
    bnez    a2, fail5
    ld      t5, 0(t2)
    li      t6, 0x11223344AABBCCDD
    bne     t5, t6, fail5
    j       report
fail5:  li      a6, 5

# ---------------------------------------------------------------------------
# 出口
# ---------------------------------------------------------------------------
report:
    sd      a6, 0(tp)               # w0 = err
    sd      s11, 8(tp)              # w1 = 最近一次 mcause
    li      t0, TOHOST
    beqz    a6, pass
    slli    t1, a6, 16
    ori     t1, t1, 1
    sd      t1, 0(t0)
1:  j       1b
pass:
    li      t1, 1
    sd      t1, 0(t0)
2:  j       2b

# 陷阱入口：记录 mcause → mepc += 4 → mret（与 m2_amo 同口径）
    .balign 4
m_handler:
    csrr    t5, mepc
    addi    t5, t5, 4
    csrw    mepc, t5
    csrr    s11, mcause
    mret
