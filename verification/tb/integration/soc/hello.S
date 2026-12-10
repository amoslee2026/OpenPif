// hello.S — SoC 场景 0：无中断 boot（hello_world 类）
//
// 流程：
//   1) 读 mhartid（应为 0）并写入 tohost 0x1234（boot 证据）；
//   2) 跑 1..10 求和（=55）自检，成功写 tohost=1（PASS），否则 0xDEAD。
//
// 地址：tohost 0x8000_1000（sysmap seg0 = IO/uncached）。
    .section .text.init, "ax"
    .globl _start
    .align 2
_start:
    la      sp, _stack_top

    csrr    t0, mhartid
    li      t1, 0x1234
    add     t1, t1, t0              # hart0 ⇒ 0x1234
    li      t2, 0x80001000
    sw      t1, 0(t2)               # boot 证据

    li      t3, 10
    li      t4, 0
1:  add     t4, t4, t3
    addi    t3, t3, -1
    bnez    t3, 1b
    li      t5, 55
    bne     t4, t5, fail

    li      t1, 1
    sw      t1, 0(t2)               # PASS
    j       done

fail:
    li      t1, 0xDEAD
    sw      t1, 0(t2)

done:
    j       done
