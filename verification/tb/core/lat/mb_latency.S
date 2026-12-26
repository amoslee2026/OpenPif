/* mb_latency.S — 流水延迟微基准（bare-metal RV64，非压缩指令）
 *
 * 目的：给 verification/tb/core/openpif_core_dut_rtl.sv 的 +qy_lat 探针制造可辨识的事件序列。
 * 每一相都落在固定 PC 区间（符号见 nm），离线脚本按符号切分：
 *
 *   phase_chain   ld t0,0(a0) ; add a0,t0,zero  —— 指针追逐式依赖链（load→use）
 *   phase_indep   8 条互不相关的 hot load        —— 背靠背 load / L1D hit
 *   hot_loop      160 条串行依赖 addi（640 B）  —— L1I hit（体 >128 uop，不进 loopbuf）
 *   evict*        同一 L1D set 的 8 行           —— 把 A 行逐出 L1D
 *   reload_A                                    —— L1D miss / L2 hit
 *   br_loop       LFSR 条件远跳                  —— 分支误预测重定向
 *
 * 热循环体用串行依赖（addi t0,t0,1）而不是 nop：nop 体让前端全速冲进 ROB/FTQ，
 * 会在本 RTL 上暴露一个与本次测量无关的停摆（ROB 头 uop 未发射且未完成）。
 * 依赖链把后端节流到 1 条/拍，取指窗口与 CoreMark 同量级。
 *
 * 结束：写 tohost（0x80001000，sysmap 复位即 IO/uncached）后自旋。
 */
    .option norvc
/* 一轮逐出的一行：地址 = base + t5（t5 恒 0，但依赖上一次 reload 的数据，
 * 保证本轮 8 笔 fill 都排在该行 refill 之后，8 路轮转必然覆盖 A 所在 way）。
 * 数据累加进 t4（恒 0），供随后的 add a0,a0,t4 强制等最后一次 fill 数据。 */
.macro EV1 base
    li      t3, \base
    add     t3, t3, t5
    ld      t2, 0(t3)
    add     t4, t4, t2
.endm
    .section .text._start, "ax"
    .globl _start
_start:
    li      a0, 0x80010000          /* BUF：内容 = 自身地址（自指针） */
    ld      t1, 0(a0)               /* 预热 A 行 */
    li      t0, 0

/* ---- phase_chain：load → use 依赖链 ------------------------------------- */
    li      s10, 16
1:
    .rept 16
    ld      t0, 0(a0)               /* load: t0 = [a0] */
    add     a0, t0, zero            /* 消费者用 load 结果做下一次的基址 */
    .endr
    addi    s10, s10, -1
    bnez    s10, 1b
phase_chain_end:

/* ---- phase_indep：互不相关的连续 hot load -------------------------------- */
    li      s10, 16
2:
    .rept 4
    ld      s0, 0(a0)
    ld      s1, 8(a0)
    ld      s2, 16(a0)
    ld      s3, 24(a0)
    ld      s4, 32(a0)
    ld      s5, 40(a0)
    ld      s6, 48(a0)
    ld      s7, 56(a0)
    .endr
    addi    s10, s10, -1
    bnez    s10, 2b
phase_indep_end:

/* ---- MUL 依赖链（附带测量，不属于票面 1..5，但同一次仿真顺手拿到）------- */
    li      t1, 1
    li      s10, 16
mul_loop:
    .rept 8
    mul     t0, t0, t1
    .endr
    addi    s10, s10, -1
    bnez    s10, mul_loop
mul_phase_end:

/* ---- 进入 L1I 热循环（体在 0x80002000，出口顺序落到 cont_l1d）---------- */
    li      s11, 8
    j       hot_loop

/* ---- hot_loop：160 条串行依赖 + 计数/回边（10 个 64 B 组）-------------- */
    .org    0x2000
hot_loop:
    .rept 160
    addi    t0, t0, 1
    .endr
    addi    s11, s11, -1
    bnez    s11, hot_loop

/* ---- L1D miss / L2 hit（循环正常退出后顺序到这里）---------------------- */
/* 逐出 A 行：L1D 128 set、index=PA[12:6] ⇒ 同 set 的行步长 8 KiB。
 * 每轮 8 条新行（k*0x2000）填满该 set 的 8 路；数据累加进 t4（恒 0）再并入
 * a0，强制 reload_A 的发射等到最后一笔 fill 的数据回来。 */
cont_l1d:
    ld      t4, 0(a0)               /* A 行此时仍 hot（作为 warm 参照） */
    li      t4, 0
    li      t5, 0
    EV1     0x80020000
    EV1     0x80022000
    EV1     0x80024000
    EV1     0x80026000
    EV1     0x80028000
    EV1     0x8002a000
    EV1     0x8002c000
    EV1     0x8002e000
    add     a0, a0, t4
reload_A0:
    ld      t6, 0(a0)               /* L1D miss（A 已逐出）/ L2 hit */
    xor     t5, t6, t6              /* t5 = 0，但依赖本次 reload 的数据 */
    EV1     0x80030000
    EV1     0x80032000
    EV1     0x80034000
    EV1     0x80036000
    EV1     0x80038000
    EV1     0x8003a000
    EV1     0x8003c000
    EV1     0x8003e000
    add     a0, a0, t4
reload_A1:
    ld      t6, 0(a0)
    xor     t5, t6, t6
    EV1     0x80040000
    EV1     0x80042000
    EV1     0x80044000
    EV1     0x80046000
    EV1     0x80048000
    EV1     0x8004a000
    EV1     0x8004c000
    EV1     0x8004e000
    add     a0, a0, t4
reload_A2:
    ld      t6, 0(a0)               /* L1D miss（A 已逐出）/ L2 hit */
phase_l1d_end:

/* ---- 分支误预测：LFSR 驱动条件远跳 -------------------------------------- */
    li      s0, 0x243F6A8885A308D3
    li      s1, 128
    li      s2, 0
br_loop:
    slli    t0, s0, 13
    xor     s0, s0, t0
    srli    t0, s0, 7
    xor     s0, s0, t0
    slli    t0, s0, 17
    xor     s0, s0, t0
    andi    t0, s0, 1
    beqz    t0, taken_stub          /* 不可预测条件；taken 路径在 0x80003000 */
br_fallthrough:
    addi    s1, s1, -1
    bnez    s1, br_loop
    j       finish
phase_br_end:

/* ---- 结束：写 tohost 后自旋 --------------------------------------------- */
finish:
    li      t0, 0x80001000
    li      t1, 1
    sd      t1, 0(t0)
9:  j       9b

/* ---- taken_stub：误预测目标（远跳，强制前端整段重填）-------------------- */
    .org    0x3000
taken_stub:
    addi    s2, s2, 1
    j       br_fallthrough

/* ---- 数据：自指针 BUF（0x80010000）-------------------------------------- */
    .section .data, "aw"
    .align  6
    .globl  buf_a
buf_a:
    .quad   0x80010000
