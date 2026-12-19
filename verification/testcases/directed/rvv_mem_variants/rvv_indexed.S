# =============================================================================
# rvv_indexed.S — RVV indexed（gather/scatter）核级定向用例
#
# 判据（RVV 1.0 §7.4）：EA = base + 零扩展的 vs2 元素（字节偏移）；编码 width =
#   索引宽度、数据宽度 = SEW（e32）。有序/无序两种形式在结果上必须一致。
#   I1  vluxei32.v：4 个乱序偏移 → gather 4 个 e32
#   I2  vloxei32.v：ordered load 结果与无序一致
#   I3  vsuxei32.v：scatter 写回到偏移指定的位置（回读校验）
#   I3b vsoxei32.v：ordered scatter 结果与无序一致
#   I4  同址偏移（偏移全相同）：允许的退化情形
#   I5  越界：偏移 0x100 把元素 2 指到 Device 页（0x8000_1000）⇒ access fault
#       cause 5、mtval = 该元素 EA、vstart = 2
#
# 失败/中辍写 tohost = 0xDEAD_nnnn（本核未接线时表现为 cause 2 ⇒ 0xDEAD00EE）。
# @spec-ref RVV 1.0 §7.4（indexed，offset 零扩展）、§5.4（fault/vstart）
# =============================================================================
    .section .text
    .globl _start

    .equ TOHOST,   0x80001000
    .equ IDX,      0x80002200        # 偏移向量（e32）
    .equ DATA,     0x80002300        # gather 源
    .equ DST,      0x80002400        # gather 目的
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

    # ---- 数据准备：DATA + {0x00,0x10,0x20,0x40} ------------------------
    li      a1, DATA
    li      t1, 0xD0
    sw      t1, 0(a1)
    li      t1, 0xD1
    sw      t1, 0x10(a1)
    li      t1, 0xD2
    sw      t1, 0x20(a1)
    li      t1, 0xD3
    sw      t1, 0x40(a1)

    # ---- 偏移向量：{0x40, 0x00, 0x20, 0x10} ----------------------------
    li      a0, IDX
    li      t1, 0x40
    sw      t1, 0(a0)
    li      t1, 0x00
    sw      t1, 4(a0)
    li      t1, 0x20
    sw      t1, 8(a0)
    li      t1, 0x10
    sw      t1, 12(a0)

    vsetvli x0, x0, e32, m1, ta, ma   # vl = 4，SEW = e32
    vle32.v v1, (a0)                  # v1 = 偏移向量

    # ---- I1 vluxei32（unordered）--------------------------------------
    vluxei32.v v0, (a1), v1
    li      a2, DST
    vse32.v v0, (a2)
    lw      t2, 0(a2)
    li      t3, 0xD3
    bne     t2, t3, fail_21           # 偏移 0x40
    lw      t2, 4(a2)
    li      t3, 0xD0
    bne     t2, t3, fail_21           # 偏移 0x00
    lw      t2, 8(a2)
    li      t3, 0xD2
    bne     t2, t3, fail_21           # 偏移 0x20
    lw      t2, 12(a2)
    li      t3, 0xD1
    bne     t2, t3, fail_21           # 偏移 0x10

    # ---- I2 vloxei32（ordered load，结果必须与无序一致）----------------
    li      a2, DST + 32
    vloxei32.v v2, (a1), v1
    vse32.v v2, (a2)
    lw      t2, 0(a2)
    li      t3, 0xD3
    bne     t2, t3, fail_22
    lw      t2, 12(a2)
    li      t3, 0xD1
    bne     t2, t3, fail_22

    # ---- I3 vsuxei32：scatter 到偏移位置，标量回读 ---------------------
    li      a3, DATA
    li      t1, 0xA1
    sw      t1, 0(a3)
    sw      t1, 0x10(a3)
    sw      t1, 0x20(a3)
    sw      t1, 0x40(a3)
    # v3 = {0xB3,0xB0,0xB2,0xB1}（与偏移向量同序 ⇒ scatter 后偏移 j 处得 0xB*）
    li      a0, DST + 64
    li      t1, 0xB3
    sw      t1, 0(a0)
    li      t1, 0xB0
    sw      t1, 4(a0)
    li      t1, 0xB2
    sw      t1, 8(a0)
    li      t1, 0xB1
    sw      t1, 12(a0)
    vle32.v v3, (a0)
    vsuxei32.v v3, (a1), v1           # DATA + {0x40,0x00,0x20,0x10} ← {0xB3,0xB0,0xB2,0xB1}
    lw      t2, 0x40(a1)
    li      t3, 0xB3
    bne     t2, t3, fail_23
    lw      t2, 0x00(a1)
    li      t3, 0xB0
    bne     t2, t3, fail_23
    lw      t2, 0x20(a1)
    li      t3, 0xB2
    bne     t2, t3, fail_23
    lw      t2, 0x10(a1)
    li      t3, 0xB1
    bne     t2, t3, fail_23

    # ---- I3b vsoxei32：ordered scatter，与无序同结果 --------------------
    li      t1, 0xA1
    sw      t1, 0x00(a1)
    sw      t1, 0x10(a1)
    sw      t1, 0x20(a1)
    sw      t1, 0x40(a1)
    vsoxei32.v v3, (a1), v1
    lw      t2, 0x40(a1)
    li      t3, 0xB3
    bne     t2, t3, fail_23b
    lw      t2, 0x00(a1)
    li      t3, 0xB0
    bne     t2, t3, fail_23b
    lw      t2, 0x20(a1)
    li      t3, 0xB2
    bne     t2, t3, fail_23b
    lw      t2, 0x10(a1)
    li      t3, 0xB1
    bne     t2, t3, fail_23b

    # ---- I4 偏移全同：4 个元素同址 ------------------------------------
    li      t1, 0x20
    sw      t1, 0(a0)
    sw      t1, 4(a0)
    sw      t1, 8(a0)
    sw      t1, 12(a0)
    vle32.v v1, (a0)
    li      a2, DST + 96
    vluxei32.v v4, (a1), v1
    vse32.v v4, (a2)
    lw      t2, 0(a2)
    li      t3, 0xB2
    bne     t2, t3, fail_24
    lw      t2, 12(a2)
    bne     t2, t3, fail_24

    # ---- I5 越界：偏移 0x100 指到 Device 页 ----------------------------
    #   base = 0x8000_0F00 ⇒ 元素 2 的 EA = 0x8000_1000
    li      a0, IDX + 128
    li      t1, 0x00
    sw      t1, 0(a0)
    li      t1, 0x04
    sw      t1, 4(a0)
    li      t1, 0x100
    sw      t1, 8(a0)
    li      t1, 0x08
    sw      t1, 12(a0)
    li      a1, 0x80000F00
    li      t1, 0x1234
    sw      t1, 0(a1)
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v1, (a0)
    li      s1, 1                      # 期望一次 trap
    li      s2, 0x80001000             # mtval
    li      s3, 5                      # mcause
    li      s4, 2                      # vstart
    vluxei32.v v5, (a1), v1
    ld      t3, 0(sp)
    li      t4, 1
    bne     t3, t4, fail_25

    # ---- 通过 ---------------------------------------------------------
    li      t0, TOHOST
    li      t1, 1
    sw      t1, 0(t0)
1:  j       1b

fail_21: FAILCODE 0x21
fail_22: FAILCODE 0x22
fail_23: FAILCODE 0x23
fail_23b: FAILCODE 0x26
fail_24: FAILCODE 0x24
fail_25: FAILCODE 0x25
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
    csrw    vstart, zero
    csrr    t5, mepc
    addi    t5, t5, 4
    csrw    mepc, t5
    li      s1, 0
    mret
