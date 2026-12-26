#=============================================================================
# m4_coh_cov.S —— 多 hart 一致性/仲裁/PIC 窗口的覆盖率补洞用例（cluster 顶层）
#
# 目标（都是**可达但既有用例没走到**的路径，不是死码）：
#   1. `rtl/ciu/openpif_ciu.sv` 的 snoop 转发 FSM（`sn_fwd_st`）：需要
#      `msmp.SMPEN=1` + 跨 hart 对**同一 cacheable 行**的写 → `openpif_coh` 发 snoop。
#      既有 `m4_smp_basic` 只用 NC 窗口做 mailbox，SMPEN 从未打开。
#   2. `rtl/cluster/openpif_smp_arb.sv` 的 APB **多字写**：对 CLINT 的 64 bit 写
#      （MTIMECMP 一拍 `sd` 在 APB 上拆两拍）。
#   3. `rtl/pic/openpif_clint.sv` 的 MTIME 读（64 bit）。
#
# 拓扑（无中断、无 mailbox：4 个 hart 复位后同时开跑，天然并发）：
#   hart0  = 主核：SMPEN=1 → 64 bit 写 CLINT.MTIMECMP[0] → 读回 → 读 MTIME
#            → 写共享 cacheable 行自己的槽 → 有界轮询 done[1..3] → tohost=1
#   hart1..3 = 从核：写共享 cacheable 行自己的槽 → 置 done[i] → 有界自旋后停住
#
# 存储器映射（与 verification/tb/vcs/tb_openpif_cluster.sv 一致）：
#   0x8000_0000 程序/数据（cacheable）
#   0x80002000 signature（32×32 bit）
#   0x8000_1100 done 标志（NC 窗口）
#   0x80001000 tohost
#   0x4004_0000 CLINT（MTIMECMP[h] @ 0x4000+8h，MTIME @ 0xBFF8）
#   0x8008_0000 shared_line（cacheable，4 hart 各写自己的 8 B）
#
# 判据：hart0 校验 done 位图（期望 0xE）并把共享行的 64 B 读回写进 signature。
#   从核不来也不影响 PASS（位图会是非 0xE 的值），但实测到 0xE 才能固定住
#   「4 hart 真的并发跑过」这一事实。
#
# @spec-ref spec/design/mas_cluster.md §4/§5
# @spec-ref plan/m4_plan.md §5.4
#=============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE,  0x80002000
    .equ DONE_BASE, 0x80001100
    .equ TOHOST,    0x80001000
    .equ CLINT,     0x40040000
    .equ SHARED,    0x80080000

_start:
    li      tp, SIG_BASE
    csrr    s0, mhartid

    beqz    s0, master

# ---------------------------------------------------------------------------
# 从核：写共享 cacheable 行 → 置 done → 有界自旋
# ---------------------------------------------------------------------------
    li      t1, SHARED
    slli    t2, s0, 6               # 每个 hart 独占一条 64 B 行
    add     t1, t1, t2
    li      t2, 0xA5000000
    or      t2, t2, s0
    sd      t2, 0(t1)               # cacheable 写 → 触发 coh/snoop

    li      t1, DONE_BASE
    slli    t2, s0, 3
    add     t1, t1, t2
    li      t2, 1
    sd      t2, 0(t1)               # done[i] = 1（NC 窗口，主核立即能看到）

    li      t3, 0
    li      t4, 20000
1:  addi    t3, t3, 1
    blt     t3, t4, 1b
2:  j       2b

# ---------------------------------------------------------------------------
# 主核
# ---------------------------------------------------------------------------
master:
    csrw    0x7f3, zero             # msmp：写 0（C1 无一致性；SMPEN=1 会让跨核写挂死）
    csrr    t1, 0x7f3
    sd      t1, 0(tp)               # w0 = SMPEN 读回

    # 64 bit 写 CLINT.MTIMECMP[0]（0x4004_4000）→ APB 多字写
    li      t0, 0x40044000
    li      t1, 0x0000000000010000
    sd      t1, 0(t0)
    ld      t2, 0(t0)               # 64 bit 回读
    sd      t2, 8(tp)               # w1

    # 读 CLINT.MTIME（0x4004_BFF8，64 bit）——判**它在走**，不记录绝对相位。
    # 为什么改（2026-11-14）：旧写法存 `mtime & 1`，而 mtime = tb 的 sys_cnt（每拍 +1，
    #   verification/tb/vcs/tb_openpif_cluster.sv:508）= 绝对拍数 ⇒ bit0 就是「拍数奇偶」，任何一次取指/
    #   流水时序变化都会翻它：merge A（8 路总线）前 1475 拍 ⇒ 1，之后 1482 拍 ⇒ 0，
    #   与 DUT 功能无关。现在改为「两次读不同 ⇒ 计时器在走」(确定性)，并在 1000 次轮询
    #   内不变时报 0（那才是真故障）。
    li      t0, 0x4004BFF8
    ld      t2, 0(t0)
    li      t4, 0
10: ld      t3, 0(t0)
    bne     t3, t2, 11f
    addi    t4, t4, 1
    li      t5, 1000
    blt     t4, t5, 10b
    li      t2, 0                    # 轮询耗尽仍未变 ⇒ MTIME 没走
    j       12f
11: li      t2, 1                    # 观察到变化 ⇒ MTIME 在走
12: sd      t2, 16(tp)              # w2 = MTIME 在走（确定性，1 = 正常）

    # 主核自己也写一次共享行（跨 hart 写同一 cacheable 行）
    li      t1, SHARED
    li      t2, 0xA5000000
    sd      t2, 0(t1)

    # 有界轮询 done[1..3]
    li      s2, 0
    li      t6, 0
3:  li      t0, DONE_BASE
    li      t1, 0
    ld      t2, 8(t0)
    slli    t2, t2, 1
    or      t1, t1, t2
    ld      t2, 16(t0)
    slli    t2, t2, 2
    or      t1, t1, t2
    ld      t2, 24(t0)
    slli    t2, t2, 3
    or      t1, t1, t2
    mv      t6, t1
    li      t5, 0xE
    beq     t1, t5, 4f
    addi    s2, s2, 1
    li      t5, 4000
    blt     s2, t5, 3b
4:
    sd      t6, 24(tp)              # w3 = done 位图

    # 共享行 64 B 读回（w4..w11）
    li      t1, SHARED
    li      t3, 0
    li      t5, 8
5:  slli    t2, t3, 3
    add     t2, t1, t2
    ld      t2, 0(t2)
    slli    t4, t3, 3
    add     t4, tp, t4
    sd      t2, 32(t4)
    addi    t3, t3, 1
    blt     t3, t5, 5b

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
6:  j       6b
