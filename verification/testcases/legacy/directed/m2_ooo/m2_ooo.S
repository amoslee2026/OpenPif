# m2_ooo —— G-ISSUE-2（乱序完成）判据用例
#   冷行 load（L2 未命中）→ 紧跟 32 条与该 load 无依赖的 ALU → 用 load 结果写签名。
#   阈值：ooo_cnt >= 32；反证构建 -DISSUE_OOO_CFG=0 时 ooo = 0。
    .section .text
    .globl _start
_start:
    li      s0, 0x80002000
    li      a0, 0x80080000
    ld      s1, 0(a0)
    li      t0, 0
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    addi    t0, t0, 1
    sd      t0, 0(s0)
    sd      s1, 8(s0)
    li      t0, 0x80001000
    li      t1, 1
    sd      t1, 0(t0)
HANG:  j       HANG
    .equ CHECKSUM, 0x0000000000000000
