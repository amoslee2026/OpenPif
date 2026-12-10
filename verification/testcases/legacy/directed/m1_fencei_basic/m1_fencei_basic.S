# m1_fencei_basic.S —— fence.i 最小复现（4 hart 变体：复现 cap 里的并发形态）
#
# 背景：m5_bus_mlp_cap 第一版在 jr 前插 fence.i，4 个 hart 全卡死（1M 拍超时、除启动外
#   零 refill、进度停在「过屏障」与「块执行完」之间）。单 hart 版本（fence.i + jr）不会挂，
#   所以这里用 4 hart 同时执行 fence.i + jr 来复现。
#
#     hart h: SMPEN → sig[h*2]=1 → fence.i → jr → sig[h*2+1]=2
#     hart0 等 4 个 done 后写 tohost=1
#   判据：跑到 tohost=1；若超时且 signature 里只有 1 没有 2 ⇒ fence.i 挂死。
#
# @spec-ref: plan/gc28_perf_plan.md §3.1.2（红线缺陷）

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ DONE,     0x80001180
    .equ TOHOST,   0x80001000
    .equ MSMPR,    0x7f3
    .equ NHART,    2                   # 参与本用例的 hart 数（MUST ≥2 才复现）

_start:
    csrr    s0, mhartid
    li      t0, NHART
    bltu    s0, t0, 1f
    j       9f
1:
    csrrsi  zero, MSMPR, 1             # SMPEN（与 cap 一致）

    li      t0, SIG_BASE
    slli    t1, s0, 4                  # 每个 hart 2 个 8 B 槽
    add     t0, t0, t1
    li      t1, 1
    sd      t1, 0(t0)                  # 阶段标记 0

    fence.i                            # <-- 被测指令
    la      t2, after_jump
    jr      t2
after_jump:
    li      t0, SIG_BASE
    slli    t1, s0, 4
    add     t0, t0, t1
    li      t1, 2
    sd      t1, 8(t0)                  # 阶段标记 1

    li      t0, DONE
    slli    t1, s0, 3
    add     t0, t0, t1
    li      t1, 1
    sd      t1, 0(t0)
    bnez    s0, 9f
    li      t0, DONE
    li      t5, 0                      # 已到齐的 hart 数
2:  ld      t1, 0(t0)
    add     t5, t5, t1
    addi    t0, t0, 8
    li      t6, NHART
    blt     t5, t6, 2b
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
9:  j       9b
