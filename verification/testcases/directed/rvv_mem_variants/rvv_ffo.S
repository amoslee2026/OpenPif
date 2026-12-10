# =============================================================================
# rvv_ffo.S — RVV fault-only-first（lumop=0b10000）核级定向用例
#
# 判据（RVV 1.0 §7.5「Unit-stride Fault-Only-First Loads」）：
#   * 只有 **元素 0** 的同步异常才陷入（vl 不变）；
#   * 元素 k>0 的异常不陷入，`vl` 截断为 k（本核另给 vstart=k）；
#   * FFO 是 unit-stride load 的**独立编码**（lumop=0b10000，inst[24:20]=0x10），
#     不是 nf=1（nf=1 是 2 字段 segment）——这一点是本用例的编码锚点：
#     `vle32ff.v` 的机器码必须是 0x03050007 形态，`vlseg2e32.v` 是 0x22056007 形态。
#   F1  元素 2 越界（Device 页）⇒ vl=2、不陷入，v5[0..1] 正确
#   F2  元素 3 越界 ⇒ vl=3、不陷入
#   F3  元素 0 越界 ⇒ 陷入 cause 5、vl 不变（=4）、vstart=0
#   F4  普通 vle32 同址 ⇒ 同样陷入（FFO 语义不得扩散到非 FFO 指令）
#
# @spec-ref RVV 1.0 §7.5（FOF）、§7.2（lumop 编码）、§5.4
# =============================================================================
    .section .text
    .globl _start

    .equ TOHOST,   0x80001000
    .equ FFOSRC,   0x80000FF0        # 0xFF0..0xFFF：Device 页前的最后 16 B
    .equ DST,      0x80002800
    .equ STACK,    0x80002F00

    .macro FAILCODE code
    li      t0, TOHOST
    li      t1, 0xDEAD0000 + \code
    sw      t1, 0(t0)
9:  j       9b
    .endm

_start:
    la      t0, m_handler
    csrw    mtvec, t0
    li      sp, STACK
    li      s1, 0
    sd      zero, 0(sp)

    # ---- 源数据：0xFF0..0xFFF = 0x7000..0x7003 ------------------------
    li      a0, FFOSRC
    li      t1, 0x7000
    sw      t1, 0(a0)
    li      t1, 0x7001
    sw      t1, 4(a0)
    li      t1, 0x7002
    sw      t1, 8(a0)
    li      t1, 0x7003
    sw      t1, 12(a0)

    # ---- F1：base=0xFF8 ⇒ 元素 0/1 有效，元素 2 在 Device 页 ----------
    li      a0, FFOSRC + 8
    vsetvli x0, x0, e32, m1, ta, ma   # vl = 4
    vle32ff.v v5, (a0)                # 元素 2 越界 ⇒ vl 截断为 2，不陷入
    csrr    t2, vl
    li      t3, 2
    bne     t2, t3, fail_41
    li      a1, DST
    vse32.v v5, (a1)                  # 存 vl 个元素（=2）
    lw      t2, 0(a1)
    li      t3, 0x7002
    bne     t2, t3, fail_41
    lw      t2, 4(a1)
    li      t3, 0x7003
    bne     t2, t3, fail_41

    # ---- F2：base=0xFF4 ⇒ 元素 3 越界 ⇒ vl=3 --------------------------
    li      a0, FFOSRC + 4
    vsetvli x0, x0, e32, m1, ta, ma
    vle32ff.v v6, (a0)
    csrr    t2, vl
    li      t3, 3
    bne     t2, t3, fail_42
    li      a1, DST
    vse32.v v6, (a1)
    lw      t2, 8(a1)
    li      t3, 0x7003
    bne     t2, t3, fail_42

    # ---- F3：元素 0 越界 ⇒ 陷入（cause 5、vl 不变、vstart=0）----------
    li      a0, 0x80001000            # Device 页首页
    li      s1, 1
    li      s2, 0x80001000
    li      s3, 5
    li      s4, 0
    vsetvli x0, x0, e32, m1, ta, ma   # vl = 4
    vle32ff.v v7, (a0)
    csrr    t2, vl                    # 不走 trap 路径 ⇒ 这条不可达；保留结构对称
    li      t3, 4
    bne     t2, t3, fail_43

    # ---- F4：非 FFO 的 vle32 同址 ⇒ 也陷入 ----------------------------
    li      s1, 1
    li      s2, 0x80001000
    li      s3, 5
    li      s4, 0
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v8, (a0)
    ld      t3, 0(sp)
    li      t4, 2
    bne     t3, t4, fail_44

    # ---- 通过 ---------------------------------------------------------
    li      t0, TOHOST
    li      t1, 1
    sw      t1, 0(t0)
1:  j       1b

fail_41: FAILCODE 0x41
fail_42: FAILCODE 0x42
fail_43: FAILCODE 0x43
fail_44: FAILCODE 0x44
fail_unexp: FAILCODE 0xEE

    .align 2                # mtvec 的 BASE 必须 4 B 对齐、mode=00（direct）
m_handler:
    csrr    t5, mcause
    csrr    t6, mtval
    ld      t3, 0(sp)
    addi    t3, t3, 1
    sd      t3, 0(sp)
    beqz    s1, fail_unexp
    bne     t5, s3, fail_unexp
    bne     t6, s2, fail_unexp
    csrr    t5, vstart
    bne     t5, s4, fail_unexp
    # F3 要求 vl 保持 4（元素 0 陷入时不得截断）
    csrr    t5, vl
    li      t4, 4
    bne     t5, t4, fail_unexp
    csrw    vstart, zero
    csrr    t5, mepc
    addi    t5, t5, 4
    csrw    mepc, t5
    li      s1, 0
    mret
