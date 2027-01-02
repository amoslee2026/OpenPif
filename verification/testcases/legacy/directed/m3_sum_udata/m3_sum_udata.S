# =============================================================================
# m3_sum_udata —— DEF-02 修复的**正向回归钉**：S 态 + `mstatus.SUM=1` 访问 U 页数据
#                必须成功（并顺带证明 SUM=0 时 load/store 仍然报页错误）。
#
# @spec-ref spec/ip/memory_model.md（mstatus.SUM 语义：只管 S 态 load/store）
# @spec-ref spec/design/mas_memory.md §3.4（权限检查顺序）
# @why 修 DEF-02（S 态从 U 页取指被错误放行）时最容易的过度修复是「把 SUM 一律清零」，
#      那会把合法的 S 态 U 页数据访问一起掐死。本用例把合法路径钉住：
#        · SUM=1：`sd`/`ld` 到 U=1 叶必须成功，读回魔数；
#        · SUM=0：`ld` 报 13（load page fault）、`sd` 报 15（store page fault）；
#        · 重新置 SUM=1：同一条 uTLB 项再次读取必须成功（证明 SUM 是**按访问实时**生效，
#          而不是在 uTLB 回填时被固化）。
#      U 页取指那一侧由 ACT `Sv_sv39_upage_mstatus_sum_set_Smode` 与
#      `verification/testcases/directed/m3_smode_fetch` 的 A/B 记录负责，本文件不重复。
#
# 内存布局（恒等映射，全部在前 64 KB 内）：
#   0x8000_0000 代码   0x80002000 signature   0x80001000 tohost
#   0x8000_4000 根表   0x8000_5000 一级表      0x8000_6000 二级表
#   0x8000_9000 U=1 数据页（二级表 index 9）
# =============================================================================

    .section .text
    .globl _start

    .equ SIG,        0x80002000
    .equ TOHOST,     0x80001000
    .equ ROOT,       0x80004000
    .equ L1PT,       0x80005000
    .equ L2PT,       0x80006000
    .equ DATA_U,     0x80009000          # U=1 恒等叶（VA == PA）

    .equ PTE_NL,     0x01                # 非叶：仅 V（2026-12-04：非叶 A/D 是保留位）
    .equ PTE_LEAF,   0xCF                # 叶：V|R|W|X|A|D（U=0）
    .equ PTE_U,      0x10                # 叶额外置 U

    .equ SUM_BIT,    0x40000             # sstatus.SUM = bit18
    .equ MAGIC,      0x0123456789abcdef

    .equ ERR_DATA,   1                   # SUM=1 时 U 页数据访问被拒（修复过度）
    .equ ERR_SUM0,   2                   # SUM=0 时 load 没报 13（修复不足）
    .equ ERR_SD0,    3                   # SUM=0 时 store 没报 15
    .equ ERR_REREAD, 4                   # 重新置 SUM=1 后读取失败（SUM 被固化）
    .equ ERR_TRAP,   5                   # 非预期 trap

# =============================================================================
# M 态启动：PMP / 三级页表 / satp / mret → S
# =============================================================================
_start:
    li      tp, SIG
    la      t0, m_handler
    csrw    mtvec, t0

    # ---- PMP：单条 TOR 覆盖 [0, 0x1_0000_0000)，L=0 / RWX（不参与本用例判据）----
    li      t0, 0x3FFFFFFFFF
    csrw    pmpaddr0, t0
    li      t0, 0x0F
    csrw    pmpcfg0, t0

    # ---- 三级页表：VA 0x8000_0000 起恒等映射 40 KB ----
    li      s0, ROOT
    li      t0, (0x80005 << 10) | PTE_NL      # root[2] → 一级表
    sd      t0, 16(s0)
    li      s0, L1PT
    li      t0, (0x80006 << 10) | PTE_NL      # L1[0] → 二级表
    sd      t0, 0(s0)
    li      s0, L2PT
    li      s1, 0x80000                        # 恒等 PPN 基址
    li      s2, 0                              # i = 0..9
    li      s3, 10
1:  slli    t1, s2, 3
    add     t1, s0, t1
    add     t2, s1, s2
    slli    t2, t2, 10
    ori     t2, t2, PTE_LEAF
    li      t3, 9
    bne     s2, t3, 2f
    ori     t2, t2, PTE_U                      # index 9 → U=1 叶
2:  sd      t2, 0(t1)
    addi    s2, s2, 1
    bne     s2, s3, 1b

    # ---- satp = Sv39 | PPN(根表) ----
    sfence.vma x0, x0
    li      t0, 8
    slli    t0, t0, 60
    li      t1, (ROOT >> 12)
    or      t0, t0, t1
    csrw    satp, t0

    # ---- mret → S（MPP=S，SUM 由 S 态自己开）----
    la      t0, s_entry
    csrw    mepc, t0
    li      t0, 0x1800
    csrc    mstatus, t0                        # MPP = 0
    li      t0, 0x800
    csrs    mstatus, t0                        # MPP = 1（S）
    mret

# =============================================================================
# S 态
# =============================================================================
s_entry:
    li      t0, SIG
    li      t1, 0x5a5a5a5a00000001
    sd      t1, 0(t0)                          # slot0：走到 S 态才写

    # ---- SUM=1：U 页 store + load 必须成功 ----
    li      t0, SUM_BIT
    csrs    sstatus, t0
    li      s0, DATA_U
    li      s1, MAGIC
    sd      s1, 0(s0)
    ld      a1, 0(s0)
    li      t0, SIG
    sd      a1, 8(t0)                          # slot1 = 读回值
    li      t1, MAGIC
    bne     a1, t1, err_data

    # ---- SUM=0：load 必须报 13 ----
    li      t0, SUM_BIT
    csrc    sstatus, t0
    li      s7, 0
    ld      a0, 0(s0)                          # 期望 load page fault
    li      t0, SIG
    sd      s7, 24(t0)                         # slot3 = scause（放行则仍是 0）
    li      t1, 13
    bne     s7, t1, err_sum0

    # ---- SUM=0：store 必须报 15 ----
    li      s7, 0
    sd      zero, 0(s0)                        # 期望 store page fault
    li      t0, SIG
    sd      s7, 32(t0)                         # slot4 = scause
    li      t1, 15
    bne     s7, t1, err_sd0

    # ---- 重新置 SUM=1：同一条 uTLB 项再次读取必须成功（SUM 不固化的证据）----
    li      t0, SUM_BIT
    csrs    sstatus, t0
    ld      a1, 0(s0)
    li      t0, SIG
    sd      a1, 16(t0)                         # slot2 = 再次读回值
    li      t1, MAGIC
    bne     a1, t1, err_reread

    ecall                                      # → M（cause 9）

# =============================================================================
# 错误出口
# =============================================================================
    .balign 4
err_data:   li a0, ERR_DATA
    j   err_exit
err_sum0:   li a0, ERR_SUM0
    j   err_exit
err_sd0:    li a0, ERR_SD0
    j   err_exit
err_reread: li a0, ERR_REREAD
    j   err_exit
err_exit:
    slli    a0, a0, 16
    ori     a0, a0, 1
    li      t0, TOHOST
    sd      a0, 0(t0)
2:  j       2b

# =============================================================================
# M 态陷阱入口
#   cause 9（S 态 ecall）→ m_done
#   cause 13/15（预期内的页错误）→ 记 s7、跳过出错指令、回 S
#   其余 → 记 mcause/mepc 到 slot5/slot6，tohost 报错
# =============================================================================
    .balign 4
m_handler:
    csrr    t5, mcause
    csrr    t6, mepc
    li      t0, 9
    beq     t5, t0, m_ecall
    li      t0, 13
    beq     t5, t0, m_pf_skip
    li      t0, 15
    beq     t5, t0, m_pf_skip
    li      t0, SIG
    sd      t5, 40(t0)                         # slot5 = 非预期 mcause
    sd      t6, 48(t0)                         # slot6 = 非预期 mepc
    slli    a0, t5, 16
    ori     a0, a0, ERR_TRAP
    li      t0, TOHOST
    sd      a0, 0(t0)
3:  j       3b

m_pf_skip:
    mv      s7, t5
    addi    t6, t6, 4
    csrw    mepc, t6
    mret

m_ecall:
    li      t0, SIG
    sd      t5, 64(t0)                         # slot8 = ecall 的 mcause（9）
    la      t0, m_done
    csrw    mepc, t0
    li      t0, 0x1800
    csrs    mstatus, t0                        # MPP = M
    mret

    .balign 4
m_done:
    li      t0, SIG
    li      t1, 0x00000000f1f1f1f1
    sd      t1, 56(t0)                         # slot7：M 态收尾
    li      t1, 1
    li      t0, TOHOST
    sd      t1, 0(t0)                          # PASS
4:  j       4b
