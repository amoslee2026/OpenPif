// dual.S — SoC 场景 2：N_CORES=2，两核各自 rvba 启动 + 不同 hartid
//
// 两个入口由 TB 的 pad_core(x)_rvba 选择：
//   核 0 → 0x8000_0000（_start0）写 0xA0 + mhartid = 0xA0
//   核 1 → 0x8000_2000（_start1）写 0xB0 + mhartid = 0xB1
// 随后各自写 tohost=1（PASS 计数）。TB 看到 0xA0 后才释放核 1 的复位。
//
// tohost 0x8000_1000（sysmap seg0 = IO/uncached）；两核写同址，靠值区分。
    .option norvc

    .section .text0, "ax", @progbits
    .globl _start0
_start0:
    la      sp, _stack_top0
    csrr    t0, mhartid
    li      t1, 0xA0
    add     t1, t1, t0
    li      t2, 0x80001000
    sw      t1, 0(t2)
    li      t3, 1
    sw      t3, 0(t2)
1:  j       1b

    .section .text1, "ax", @progbits
    .globl _start1
_start1:
    la      sp, _stack_top1
    csrr    t0, mhartid
    li      t1, 0xB0
    add     t1, t1, t0
    li      t2, 0x80001000
    sw      t1, 0(t2)
    li      t3, 1
    sw      t3, 0(t2)
1:  j       1b
