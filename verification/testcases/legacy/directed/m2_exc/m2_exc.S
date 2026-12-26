# m2_exc —— G-ISSUE-3（精确异常）判据用例
#   ① store 落到签名区之前的内存；② 紧跟一条非法指令；③ 非法指令之后一条会写
#   GPR + 写 CSR 的指令（不得生效）；④ 异常返回后校验 store 可见、③无副作用。
#   要求：drain_wait >= 1、signature MATCH、lockstep MATCH。
    .section .text
    .globl _start
_start:
    li      s0, 0x80002000
    la      t0, trap_handler
    csrw    mtvec, t0
    li      s2, 0
    csrw    mscratch, x0
    li      a0, 0x80000800
    li      a1, 0x11223344
    sd      a1, 0(a0)
    .word   0xFFFFFFFF          # 非法 32 位指令（cause 2）
    li      s2, 0x7f          # 单字立即数（便于 handler 精确跳过 2 条）
    csrw    mscratch, s2
after:
    ld      a2, 0(a0)
    sd      a2, 0(s0)
    sd      s2, 8(s0)
    csrr    a3, mscratch
    sd      a3, 16(s0)
    li      t0, 0x80001000
    li      t1, 1
    sd      t1, 0(t0)
HANG:  j       HANG

    .align 2
trap_handler:
    csrr    t0, mepc
    addi    t0, t0, 8
    csrw    mepc, t0
    csrr    t1, mcause
    sd      t1, 24(s0)
    mret
    .equ CHECKSUM, 0x0000000000000000
