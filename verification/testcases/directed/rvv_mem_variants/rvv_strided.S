# =============================================================================
# rvv_strided.S — RVV strided 访存（vlse/vsse）核级定向用例
#
# 判据（RVV 1.0 §7.3）：`vlse32.v v0,(a0),a1` 取 addr = base + k*stride 的 4 个
#   e32 元素；`vsse32.v` 对称写回。本用例：
#   S1  正步长 8：4 个元素跨 32 B，元素之间的空隙是别的数据（不许被当成连续）
#   S2  零步长：4 次访问同一地址（规范允许，§7.3 注）
#   S3  负步长 -8：base 取高地址，元素向低地址走（64 bit 模运算）
#   S4  掩码 strided：v0 位 0/2 有效 ⇒ 只访问 2 个元素，未被掩码的元素保持旧值
#       （vma=ma ⇒ agnostic；本核实现为 undisturbed，只查被写元素）
#   S5  越界：步长把第 3 个元素推到 Device 页（0x8000_1000）⇒ 访问异常 cause 5，
#       mtval = 该元素地址、vstart = 2、mepc 指向本条指令
#
# 任何非预期陷阱都写 tohost = 0xDEAD_nnnn（nnnn = mcause）以便分诊。
# @spec-ref RVV 1.0 §7.3（strided）、§5.4（fault/vstart）、§7.8（aligned/stride 任意）
# =============================================================================
    .section .text
    .globl _start

    .equ TOHOST,   0x80001000
    .equ SRC,      0x80002000        # strided 源（步长 8）
    .equ DST,      0x80002100        # 连续目的缓冲
    .equ STACK,    0x80002F00        # 本用例栈顶（陷阱计数用）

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
    li      s1, 0                    # 允许的 trap 次数（S5 前置 1）
    sd      zero, 0(sp)              # trap 计数

    # ---- S1 正步长 e32：src + k*8 -------------------------------------
    li      a0, SRC
    li      t1, 0x1111
    sw      t1, 0(a0)                # [0]
    li      t1, 0xEEEE
    sw      t1, 4(a0)                # 空隙（不得被读到）
    li      t1, 0x2222
    sw      t1, 8(a0)                # [1]
    li      t1, 0x7777
    sw      t1, 12(a0)
    li      t1, 0x3333
    sw      t1, 16(a0)               # [2]
    li      t1, 0x8888
    sw      t1, 20(a0)
    li      t1, 0x4444
    sw      t1, 24(a0)               # [3]

    vsetvli x0, x0, e32, m1, ta, ma  # vl = VLMAX = 4
    li      a1, 8
    vlse32.v v0, (a0), a1
    li      a2, DST
    vse32.v v0, (a2)
    lw      t2, 0(a2)
    li      t3, 0x1111
    bne     t2, t3, fail_11
    lw      t2, 4(a2)
    li      t3, 0x2222
    bne     t2, t3, fail_11
    lw      t2, 8(a2)
    li      t3, 0x3333
    bne     t2, t3, fail_11
    lw      t2, 12(a2)
    li      t3, 0x4444
    bne     t2, t3, fail_11

    # ---- S2 零步长：4 次同址 ------------------------------------------
    li      a1, 0
    vlse32.v v1, (a0), a1
    vse32.v v1, (a2)
    lw      t2, 0(a2)
    li      t3, 0x1111
    bne     t2, t3, fail_12
    lw      t2, 12(a2)
    bne     t2, t3, fail_12

    # ---- S3 负步长：从高地址向低地址 ----------------------------------
    li      a0, SRC + 24
    li      a1, -8
    vlse32.v v2, (a0), a1            # [0]=0x4444 [1]=0x3333 [2]=0x2222 [3]=0x1111
    vse32.v v2, (a2)
    lw      t2, 0(a2)
    li      t3, 0x4444
    bne     t2, t3, fail_13
    lw      t2, 12(a2)
    li      t3, 0x1111
    bne     t2, t3, fail_13

    # ---- S4 掩码 strided：v0 = 5 ⇒ 位 0/2 有效 ------------------------
    li      a0, SRC
    li      a1, 8
    vsetvli x0, x0, e32, m1, ta, ma
    li      t1, 5
    vmv.v.x v0, t1                   # 每个元素的 bit0/bit2 置位 ⇒ 掩码位 0/2
    li      a2, DST + 16
    li      t1, 0xAAAA
    sw      t1, 0(a2)
    sw      t1, 4(a2)
    sw      t1, 8(a2)
    sw      t1, 12(a2)
    vlse32.v v3, (a0), a1, v0.t      # 只取 k=0,2（0x1111/0x3333）
    vse32.v v3, (a2), v0.t           # 只写回 k=0,2
    lw      t2, 0(a2)
    li      t3, 0x1111
    bne     t2, t3, fail_14
    lw      t2, 8(a2)
    li      t3, 0x3333
    bne     t2, t3, fail_14
    lw      t2, 4(a2)                # 掩码关断元素保持旧值
    li      t3, 0xAAAA
    bne     t2, t3, fail_14

    # ---- S5 越界：第 3 个元素落进 Device 页 ---------------------------
    #   base = 0x8000_0FF8, stride = 4 ⇒ 元素 2/3 在 0x8000_1000（Device）
    li      a0, 0x80000FF8
    li      t1, 0x5555
    sw      t1, 0(a0)
    li      t1, 0x6666
    sw      t1, 4(a0)
    li      a1, 4
    li      s1, 1                     # 期望一次 trap
    li      s2, 0x80001000            # 期望 mtval
    li      s3, 5                     # 期望 mcause = access fault
    li      s4, 2                     # 期望 vstart = 2
    vsetvli x0, x0, e32, m1, ta, ma
    vlse32.v v4, (a0), a1
    ld      t3, 0(sp)                 # trap 计数
    li      t4, 1
    bne     t3, t4, fail_15

    # ---- 通过 ---------------------------------------------------------
    li      t0, TOHOST
    li      t1, 1
    sw      t1, 0(t0)
1:  j       1b

fail_11: FAILCODE 0x11
fail_12: FAILCODE 0x12
fail_13: FAILCODE 0x13
fail_14: FAILCODE 0x14
fail_15: FAILCODE 0x15
fail_unexp: FAILCODE 0xEE

# ---- 陷阱入口：只接受 S5 的那一次 access fault --------------------------
    .align 2                # mtvec 的 BASE 必须 4 B 对齐、mode=00（direct）
m_handler:
    csrr    t5, mcause
    csrr    t6, mtval
    ld      t3, 0(sp)
    addi    t3, t3, 1
    sd      t3, 0(sp)                 # trap 计数++
    beqz    s1, fail_unexp            # 本段之前不应有 trap
    bne     t5, s3, fail_unexp        # mcause 必须 = 5
    bne     t6, s2, fail_unexp        # mtval 必须 = 越界元素地址
    csrr    t5, vstart
    bne     t5, s4, fail_unexp        # vstart 必须 = 2（fault 元素号）
    csrw    vstart, zero              # 重入点清零
    csrr    t5, mepc
    addi    t5, t5, 4                 # 跳过这条向量指令
    csrw    mepc, t5
    li      s1, 0                     # 只接受一次
    mret
