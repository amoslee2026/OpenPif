# =============================================================================
# m6_pmp_off_lock.S —— A=OFF 且 L=1：不匹配任何地址、但 cfg 被冻结
#
# 目的：钉住「A=OFF」与「L 锁定」两个**正交**语义（`spec/ip/memory_model.md`
#       §4.2 表 6.7）：
#   ① `A=OFF` 的表项不匹配任何地址（既不限制什么，也不放行什么）；
#   ② `L=1` 把该表项的 `pmpcfg` 字节冻结：M 态写被 WARL 丢弃，**不报异常**；
#   ③ 因此「OFF + L」既不会因为 L 而开始限制访问，也不会因为 OFF 而失去锁定。
#
# 配置（M 态）：
#   entry0: A=OFF, L=1 → cfg 字节 = 0x80；pmpaddr0 = 0（作 entry1 的 TOR 下界）
#   entry1: TOR|RWX, pmpaddr1 = 0xFFFF_FFFF_FFFF_FFFF（粒度屏蔽后 = 全物理空间）
#
# 覆盖点：
#   P1 M 写 `pmpcfg0 = 0x0000_0f00`（试图把 entry0 清成 OFF/L=0）→ 读回 MUST
#      仍是 `0x0000_0f80`（entry0 的字节被锁定不改，entry1 正常写入）；
#   P2 M 再写 `pmpcfg0 = 0x0000_0f1f`（试图把 entry0 改成 NAPOT|RWX）→ 读回仍
#      `0x0000_0f80`（A 位也被冻结）；
#   P3 进 S 后 load/store/取指均成功（全空间由 entry1 放行；OFF+L 项不限制）；
#   P4 回 M 再读 pmpcfg0 → 仍 `0x0000_0f80`。
#
# 期望：全过 → tohost = 1；失配 → tohost = (code<<16)|1。
#
# 依据：
#   @spec-ref spec/ip/memory_model.md §4.2（A 位编码表 6.7；L=1 冻结 cfg、写丢弃不报异常）
#   @spec-ref spec/ip/memory_model.md §4.3（TOR 下界 = pmpaddr(i-1)）
#   @spec-ref rtl/csr/openpif_pmp.sv 头注释（「对已锁定项的写按 WARL 丢弃，不报异常」）
#   @scope-ref spec/ip/memory_model.md#4-pmp-smepmp-与验证
#
# signature：
#   w0 = P1 读回（期望 0x0F80）   w1 = P2 读回（期望 0x0F80）
#   w2 = P3 读值                  w3 = P4 读回（期望 0x0F80）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,     0x80002000
    .equ TOHOST,  0x80001000

    .equ ERR_LOCK1,  1
    .equ ERR_LOCK2,  2
    .equ ERR_S_ACC,  3
    .equ ERR_FINAL,  4
    .equ ERR_M_TRAP, 0x10

_start:
    li      tp, SIG
    la      t0, m_trap
    csrw    mtvec, t0
    la      t0, s_trap
    csrw    stvec, t0

    li      t0, 0
    csrw    pmpaddr0, t0
    li      t0, -1
    csrw    pmpaddr1, t0
    li      t0, 0x0f80                 # entry0 = 0x80（L=1, A=OFF），entry1 = 0x0f（TOR|RWX）
    csrw    pmpcfg0, t0
    csrr    t1, pmpcfg0
    sd      t1, 88(tp)                 # w11 = 初始读回（诊断）

    # ---- P1：试清 entry0 的 L ----
    li      t0, 0x0f00
    csrw    pmpcfg0, t0
    csrr    t1, pmpcfg0
    sd      t1, 0(tp)                  # w0（期望 0x0F80）
    li      t2, 0x0f80
    bne     t1, t2, err_lock1

    # ---- P2：试把 entry0 改成 NAPOT|RWX ----
    li      t0, 0x0f1f
    csrw    pmpcfg0, t0
    csrr    t1, pmpcfg0
    sd      t1, 8(tp)                  # w1（期望 0x0F80）
    li      t2, 0x0f80
    bne     t1, t2, err_lock2

    # ---- 委托访问错误给 S（P3 若被错误限制就能观察到）----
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
# S 态：全空间放行
# =============================================================================
    .balign 4
s_entry:
    li      s7, 0
    li      s10, 0x80003000
    li      s11, 0x5a5a5a5a5a5a5a5a
    sd      s11, 0(s10)
    bnez    s7, err_s_acc
    ld      s11, 0(s10)
    bnez    s7, err_s_acc
    sd      s11, 16(tp)                # w2
    ecall                              # → M

# =============================================================================
    .balign 4
err_lock1:
    li      a0, ERR_LOCK1
    j       fail
err_lock2:
    li      a0, ERR_LOCK2
    j       fail
err_s_acc:
    li      a0, ERR_S_ACC
    j       fail
err_final:
    li      a0, ERR_FINAL
    j       fail
err_m_trap:
    li      a0, ERR_M_TRAP
fail:
    sd      s7, 96(tp)
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

    .balign 4
m_trap:
    csrr    t5, mcause
    li      t0, 9
    bne     t5, t0, err_m_trap
    # ---- P4：回 M 复核 cfg 仍被冻结 ----
    csrr    t1, pmpcfg0
    sd      t1, 24(tp)                 # w3
    li      t2, 0x0f80
    bne     t1, t2, err_final
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:  j       3b

    .balign 4
s_trap:
    csrr    s7, scause
    csrr    s8, stval
    csrr    t5, sepc
    addi    t5, t5, 4
    csrw    sepc, t5
    sret
