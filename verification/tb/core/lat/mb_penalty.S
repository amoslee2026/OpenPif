/* mb_penalty.S — 误预测惩罚（mispredict penalty）定向微基准
 *
 * 目的：给 verification/tb/core/lat/mispred_penalty.py（+qy_lat 探针）与整体拍数口径提供
 *   "误预测密度已知"的对照序列，独立测出**每次误预测的实际拍数**，而不是引用常量。
 *
 * 设计（两段，指令序列逐条相同，只差"分支方向是否可预测"）：
 *   phase_predN  `andi t0,s0,0` → beqz 恒不跳（方向稳定）  = 基线，零误预测
 *   phase_rnd    `andi t0,s0,1` → beqz 由 LFSR 最低位驱动  ≈ 50% 方向错
 * 两段体相同、taken 目标相同（0x80003000，另一个 4 KiB 页），因此
 *   (cycles_rnd - cycles_predN) / mispredicts_rnd = 每次误预测的真实拍数。
 * 误预测次数用 [pmu] 的 mispredicts（或 RX 事件数）实测，不假设 50%。
 *
 * 结束：写 tohost 后自旋。窗口按 nm 符号切。
 */
    .option norvc
    .equ NITER, 2048

    .section .text._start, "ax"
    .globl _start
_start:
    li      s0, 0x243F6A8885A308D3       /* LFSR 种子 */
    li      s1, 0

/* ================= phase_predN：分支恒不跳（基线，零误预测）================ */
    li      s10, NITER
    li      s3, 0
predN_loop:
    slli    t0, s0, 13
    xor     s0, s0, t0
    srli    t0, s0, 7
    xor     s0, s0, t0
    slli    t0, s0, 17
    xor     s0, s0, t0
    andi    t0, s0, 0                    /* 丢掉 LFSR 结果，改为常量 1 */
    li      t0, 1                        /* 恒 1 ⇒ beqz 恒不跳（方向稳定） */
    beqz    t0, predN_stub               /* 永不执行 */
    addi    s1, s1, 1
    addi    s3, s3, 1
    blt     s3, s10, predN_loop
predN_end:

/* ================= phase_rnd：LFSR 驱动的 50% 随机方向 ===================== */
    li      s10, NITER
    li      s3, 0
rnd_loop:
    slli    t0, s0, 13
    xor     s0, s0, t0
    srli    t0, s0, 7
    xor     s0, s0, t0
    slli    t0, s0, 17
    xor     s0, s0, t0
    andi    t0, s0, 1                    /* 不可预测 */
    beqz    t0, rnd_stub
rnd_back:
    addi    s1, s1, 1
    addi    s3, s3, 1
    blt     s3, s10, rnd_loop
rnd_end:

/* ================= 结束 ==================================================== */
    li      t0, 0x80001000
    li      t1, 1
    sd      t1, 0(t0)
finish:
9:  j       9b

/* ================= taken 目标（远跳，换页，强制前端整段重填）============== */
    .org    0x3000
predN_stub:
    addi    s1, s1, 1
    j       predN_loop
rnd_stub:
    addi    s1, s1, 1
    j       rnd_back
