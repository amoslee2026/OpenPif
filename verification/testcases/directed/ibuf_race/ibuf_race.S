/* ibuf_race.S — I-198 定向相位压力用例（trap 重定向 → 16 位 c.j 的 handler 首指令 → mret）
 *
 * 复现的“形态”与官方 sleep 例的失败签名逐项对齐：
 *   * mtvec 指向 **0x8000_00fc**（= 官方失败 pc），该地址上的第一条指令是**16 位 c.j**
 *     （官方 ELF 该处 = 0xa805），紧跟两条 16 位 c.nop（官方 0x8000_00fe = 0001）；
 *     ⇒ 重定向目标落在 32 B 取指行的最后一拍（行内偏移 0x1c），跨行边界只有 4 字节，
 *        这正是 I-198 里“16 位指令被按 32 位译码”会暴露的组边界形态。
 *   * handler 本体就在 c.j 的落点（0x8000_0102 起），做 csrr/mret；官方也是
 *     `j __synchronous_exception` 直接跳到紧随其后的处理体。
 *   * 主循环用 ecall（M 态，mcause=11）制造**同步 trap 重定向**，每轮 K 次。
 *
 * 相位旋钮（全部是编译期常量，一个 binary 覆盖一个 (IDLE_N, ECALL_K) 组合，
 * 同 binary 重复跑 ⇒ 只有仿真的相位（+mem_latency）在变）：
 *   IDLE_N    每轮 trap 前的空转拍数（0..7）
 *   ECALL_K   每轮 ecall 次数（1..4）
 *   ITERS     轮数
 *   BUF_BASE  数据走查窗口（默认 0x8010_0000，64 KiB，DRAM cacheable）
 *
 * 相位敏感性来自两处真实访存：
 *   1) 每轮一次 **NC 读**（fromhost 0x8000_1008，IO/uncached）⇒ 每次都要走到 AXI，
 *      延迟 = TB 的 +mem_latency（1..4）；
 *   2) 每轮一次 DRAM 读改写（窗口内顺序走查、128 B 步长）⇒ L1D/L2 命中的时序。
 *   两者都把 ecall 的退休相位和 mem_latency 绑在一起。
 *
 * 判据（写 tohost，0x8000_1000 为 IO/uncached 页）：
 *   1                                     = PASS（N 轮 ecall 全部正确 mret 回来）
 *   0x5000_0000_0000_0000 | mcause<<32 | mepc
 *                                         = FAIL：handler 收到非 ecall 的异常
 *                                           （I-198 签名 = mcause 2 / mepc 0x8000_00fc）
 *   6                                     = FAIL：trap 次数超限（活锁/无法推进）
 */
#ifndef IDLE_N
#define IDLE_N 0
#endif
#ifndef ECALL_K
#define ECALL_K 1
#endif
#ifndef ITERS
#define ITERS 64
#endif
/* FENCE_I=1：每轮 trap 前执行 fence.i。本核的 fence.i 是 L1I tag 的 128×8 逐 lane
 * 清零（openpif_l1i_inval，约 1024 拍停取指），handler 的取指行每轮都要从 L2 重新填
 * ⇒ 直接压 I-198 根因方向里的「L1I 行与 fence.i/invalidate 并发」。 */
#ifndef FENCE_I
#define FENCE_I 0
#endif
/* SMC=1：每轮把 handler 所在的取指行「读回再原样写回」（内容不变），在 L1D 里弄脏
 * 该行，逼近官方用例「重写向量表 → fence.i → trap 取指」的 D/I 相位。 */
#ifndef SMC
#define SMC 0
#endif
/* TB_OFFICIAL=1：用官方 verification/tb/vendor 的判据收尾（退休流里的 __exit/__fail magic），
 * 而不是 tohost。这样同一份用例可以在**官方 TB**（与 sleep 例同一套内存模型/延迟旋钮
 * `+latency=N`）里跑相位矩阵。magic 值见 verification/tb/vendor/tb_vendor_core.sv:31-32。 */
#ifndef TB_OFFICIAL
#define TB_OFFICIAL 0
#endif
#ifndef PLIC_CLEAR_FIRST
#define PLIC_CLEAR_FIRST 0
#endif
#ifndef PLIC_GAP
#define PLIC_GAP 0
#endif
#ifndef PLIC_GAP2
#define PLIC_GAP2 0
#endif
#ifndef LINE_TOUCH_A
#define LINE_TOUCH_A 0x80000080
#endif
#ifndef LINE_TOUCH_B
#define LINE_TOUCH_B 0x800000f0
#endif
/* SMC_FAR=1：把"弄脏"目标挪到**不含 trap 向量**的行（0x8000_0040/0x0080），
 * 用作对照：若仍红 ⇒ 失败与"改坏向量行内容"无关，是取指/失效相位本身。 */
#ifndef SMC_FAR
#define SMC_FAR 0
#endif
/* TOUCH_LOAD=1：只对 trap 向量行做一次数据读（不写），用于把"脏行/回写"与
 * "纯读"两种触发条件分开。 */
#ifndef TOUCH_LOAD
#define TOUCH_LOAD 0
#endif
#ifndef BUF_BASE
#define BUF_BASE 0x80100000
#endif
#ifndef BUF_END
#define BUF_END 0x80110000        /* 64 KiB 走查窗口 */
#endif

    .equ TOHOST,   0x80001000     /* sysmap 段 0：IO/uncached */
    .equ FROMHOST, 0x80001008
#ifndef TIMER_P
#define TIMER_P 0                 /* >0：异步路径（APB timer1 → PLIC 源 18 → MEIP）*/
#endif
#if TIMER_P > 0
    .equ TRAP_LIMIT, ITERS * 3 + 64
#else
    .equ TRAP_LIMIT, ITERS * ECALL_K + 32
#endif

/* 入口存根：ELF 首个 PT_LOAD 落在 0x8000_0000（verification/tb/core 以它当装载基址）*/
    .section .text.entry, "ax", @progbits
    .globl  _boot
_boot:
    j       _start

/* ---- trap 向量：0x8000_00fc（见 link.ld 的固定放置）----------------------
 * 首指令必须是 16 位 c.j —— 这就是 I-198 里被按 32 位译码的那条形态。
 */
    .section .text.trap, "ax", @progbits
    .globl  trap_vector
    .type   trap_vector, @function
trap_vector:
    c.j     .Ltrap_body           /* 16 位，位于 0x8000_00fc */
    c.nop                         /* 16 位，0x8000_00fe */
    c.nop                         /* 16 位，0x8000_0100 */
.Ltrap_body:
    addi    t6, t6, 1             /* trap 计数（t6 专属，主循环不碰） */
    csrr    t0, mcause
#if TIMER_P > 0
    /* 异步路径（I-198 的真实形态：外部中断 cause=0xb）*/
    blt     t0, x0, .Lasync
#endif
#ifndef MCAUSE_OK
#define MCAUSE_OK 11
#endif
    li      t1, MCAUSE_OK         /* 11 = ecall from M-mode；自检对照用 12 强制走 FAIL */
    bne     t0, t1, .Lfail
    csrr    t0, mepc
    addi    t0, t0, 4             /* ecall 是 32 位，返回下一条 */
    csrw    mepc, t0
    li      t1, TRAP_LIMIT
    bltu    t6, t1, .Lmret
    li      t0, 6                 /* 超限：活锁/无法推进 */
    j       .Lreport
.Lmret:
    mret

#if TIMER_P > 0
.Lasync:
    /* 诊断旋钮（只影响测试自身，不是 DUT 改动）：
     *   PLIC_CLEAR_FIRST=1 先清定时器电平再 claim；
     *   PLIC_GAP=N         claim 与清电平之间插 N 条 addi（拉开两笔背靠背 NC 访问的间距）。*/
#if PLIC_CLEAR_FIRST
    li      t2, 0x1001100c
    lw      t0, 0(t2)
#endif
    /* PLIC claim（M context @0xb020_0004）*/
    li      t2, 0xb0200004
    lw      t1, 0(t2)
#if PLIC_CLEAR_FIRST
    ;
#else
    /* 定时器状态清除（读 0x1001_100c 有副作用）→ 电平拉低 */
    .rept PLIC_GAP
    addi    x0, x0, 0
    .endr
    li      t2, 0x1001100c
    lw      t0, 0(t2)
#endif
    .rept PLIC_GAP2
    addi    x0, x0, 0
    .endr
    /* complete */
    li      t2, 0xb0200004
    sw      t1, 0(t2)
    li      t1, TRAP_LIMIT
    bltu    t6, t1, .Lmret
    li      t0, 6
    j       .Lreport
#endif

.Lfail:
    /* tohost = 0x5<<60 | mcause<<32 | mepc —— 失败签名直接进 result.json */
    csrr    t1, mepc
    slli    t0, t0, 32
    or      t0, t0, t1
    li      t2, 5
    slli    t2, t2, 60
    or      t0, t0, t2
.Lreport:
    li      t2, TOHOST
    sd      t0, 0(t2)
#if TB_OFFICIAL
    li      x3, 0x2382348720      /* 官方 __fail magic */
    add     x4, x0, x3
#endif
1:  j       1b

#if LINE_CHECK
.Lbadline:
    li      t0, 7                 /* 数据侧自检失败（向量行被改坏）*/
    j       .Lreport
#endif

/* ---- 主程序 -------------------------------------------------------------*/
    .section .text.init, "ax", @progbits
    .globl  _start
    .type   _start, @function
_start:
    la      t0, trap_vector
    csrw    mtvec, t0

    li      t0, 0x1800            /* mstatus.MPP = M（mret 回 M 态）*/
    csrs    mstatus, t0

    li      t6, 0                 /* trap 计数 */
    li      s0, BUF_BASE          /* DRAM 走查指针 */
    li      s1, BUF_END
    li      s2, FROMHOST          /* NC 读地址 */
    li      s3, ITERS
    li      s5, ITERS            /* 异步循环界：handler 不碰 s5（t0-t2 会被 handler 覆盖）*/
    li      a1, 0

#if TIMER_P > 0
    /* ---- 异步中断源：APB timer1 → PLIC 源 18 → MEIP（与官方 sleep 例同一条）---- */
    li      t0, 0xb0000000        /* PLIC priority[18] */
    li      t1, 0x1f
    sw      t1, 72(t0)            /* 4*18 */
    li      t0, 0xb0002000        /* PLIC M-context enable */
    lw      t1, 0(t0)
    li      t2, 1
    slli    t2, t2, 18
    or      t1, t1, t2
    sw      t1, 0(t0)
    li      t0, 0xb0200000        /* threshold = 0 */
    sw      x0, 0(t0)
    li      t0, 0x10011000        /* timer1: reload = TIMER_P */
    li      t1, TIMER_P
    sw      t1, 0(t0)
    li      t1, 3                 /* ctrl: enable=1, mode(reload)=1, int_mask=0 */
    sw      t1, 8(t0)
    li      t0, 0x800             /* mie.MEIE */
    csrs    mie, t0
    li      t0, 0x8               /* mstatus.MIE */
    csrs    mstatus, t0
#endif

.Lloop:
    /* (1) 可变空转拍：IDLE_N 条 */
    .rept IDLE_N
    addi    x0, x0, 0
    .endr
#if TIMER_P > 0
    /* 异步路径：loop 体保持纯寄存器前进（保证在"中断周期 < 访存延迟"的极端格也能推进；
     * 相位由定时器周期 P × +latency 的交错给出，不再叠一条长延迟访存）*/
    addi    a0, a0, 1
    addi    a1, a1, 1
#else
    /* (2) NC 读（AXI 直达，延迟 = +mem_latency），结果参与数据通路 */
    ld      a2, 0(s2)
    addi    a2, a2, 1
    /* (3) DRAM 读改写走查（128 B 步长 = 每行一次）*/
    ld      a0, 0(s0)
    add     a0, a0, a2
    sd      a0, 0(s0)
    addi    s0, s0, 128
    blt     s0, s1, .Lwrap_done
    li      s0, BUF_BASE
#endif
.Lwrap_done:
#if TOUCH_LOAD
    /* 最小对照：只**读** trap 向量行（结果丢弃），不写 */
    li      a3, 0x800000f8
    ld      a4, 0(a3)
#endif
#if SMC
#if SMC_FAR
    /* 对照：只弄脏**不含** trap 向量（0x8000_00fc，行 0xc0-0xff）的两行 */
    li      a3, 0x80000040
    ld      a4, 0(a3)
    sd      a4, 0(a3)
    li      a3, 0x80000080
    ld      a4, 0(a3)
    sd      a4, 0(a3)
#else
    /* 弄脏 handler 所在取指行：读回 + 原样写回（内容不变，只改 cache 相位）*/
    li      a3, LINE_TOUCH_A
    ld      a4, 0(a3)
    sd      a4, 0(a3)
    li      a3, LINE_TOUCH_B
    ld      a4, 0(a3)
    sd      a4, 0(a3)
#endif
#endif
#if FENCE_I
    /* (4b) L1I 全失效（1024 拍清扫）⇒ trap 目标的取指行必然是冷行 */
    fence.i
#endif
#if LINE_CHECK
    /* 数据侧自检：向量行内容必须仍是 ELF 里的 c.j(0xa019)+c.nop(0x0001)。
     * 通过对 ⇒ L1D/内存没被写坏，红在取指侧；对不上 ⇒ 存储/回写把指令改坏了。 */
#ifndef LINE_EXPECT
#define LINE_EXPECT 0x0001a01900000000
#endif
    li      a3, 0x800000f8
    ld      a4, 0(a3)
    li      a5, LINE_EXPECT
    bne     a4, a5, .Lbadline
#endif
#if LINE_PROBE
    /* 把 0x8000_00f8 的 64 bit 读回值直接写 tohost（verification/tb/core 的 result.json 可读）*/
    li      a3, 0x800000f8
    ld      a4, 0(a3)
    li      a3, TOHOST
    sd      a4, 0(a3)
1:  j       1b
#endif
#if TIMER_P > 0
    /* (5) 异步：等 ITERS 次中断（trap 由 timer→PLIC 驱动）*/
    bltu    t6, s5, .Lloop
    /* 收尾：先关 MIE（挂起的中断不再抢），再停定时器 */
    csrci   mstatus, 0x8
    li      t0, 0x10011000
    li      t1, 2
    sw      t1, 8(t0)
#else
    /* (5) 同步 trap 重定向：ECALL_K 次 */
    .rept ECALL_K
    ecall
    .endr

    addi    s3, s3, -1
    bnez    s3, .Lloop
#endif

    /* PASS */
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
#if TB_OFFICIAL
    li      x3, 0x444333222      /* 官方 __exit magic */
    add     x4, x0, x3
#endif
2:  j       2b

    .size   _start, . - _start
