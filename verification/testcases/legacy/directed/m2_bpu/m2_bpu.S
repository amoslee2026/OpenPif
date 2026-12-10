# m2_bpu —— BPU（BTB/BHT/RAS/循环预测）功能与收益用例
#   交替 taken/not-taken 条件分支 + 后向循环分支 + 函数调用/返回（RAS）。
    .section .text
    .globl _start
_start:
    li      s0, 0x80002000
    li      t0, 0
    li      t1, 40
    li      t4, 0
LOOP1:
    addi    t0, t0, 1
    andi    t2, t0, 1
    beqz    t2, ODD
    addi    t3, t0, 2
    j       JOIN
ODD:
    addi    t3, t0, 1
JOIN:
    add     t4, t4, t3
    jal     ra, SUBR
    addi    t1, t1, -1
    bnez    t1, LOOP1
    sd      t0, 0(s0)
    sd      t4, 8(s0)
    sd      s2, 16(s0)
    li      t0, 0x80001000
    li      t1, 1
    sd      t1, 0(t0)
HANG:
    j       HANG
SUBR:
    addi    s2, s2, 3
    ret
    .equ CHECKSUM, 0x0000000000000000
