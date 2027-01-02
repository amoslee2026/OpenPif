# =============================================================================
# rvv_segment.S — RVV segment（vlseg/vsseg，NFIELDS=nf+1）核级定向用例
#
# 判据（RVV 1.0 §7.5）：
#   * 段 k 的字段 f 在 base + k*段间距 + f*EEW；unit-stride 段间距 = NFIELDS*EEW
#   * 字段 f 的段 k 落到寄存器 vd+f 的元素 k
#   * 掩码以**整段**为单位（mask 位 = 段号）
#   * vstart 的单位是**段**；fault 时 vstart = 段号、cause 按方向
#   G1  vlseg2e32.v：v2/v3 分别接 4 段的偶/奇字段
#   G2  vsseg2e32.v：写回零区后与原始 8 字逐字相等（往返）
#   G3  vlseg3e32.v：3 字段 → v4/v5/v6
#   G4  掩码 segment：位 1 = 0 ⇒ 段 1 两个字段都不读（v2/v3[1] 保持旧值）
#   G5  越界：段 2 落进 Device 页 ⇒ access fault cause 5、mtval = 段 2 字段 0、
#       vstart = 2
#
# @spec-ref RVV 1.0 §7.5（segment/NFIELDS/vstart 粒度）、§5.4
# =============================================================================
    .section .text
    .globl _start

    .equ TOHOST,   0x80001000
    .equ SEG8,     0x80002400        # 8 字（NFIELDS=2, vl=4）
    .equ SEG9,     0x80002500        # 9 字（NFIELDS=3, vl=3）
    .equ DSTA,     0x80002600
    .equ DSTB,     0x80002640
    .equ DSTC,     0x80002680
    .equ RT,       0x80002700        # 往返区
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

    # ---- 8 字（元素下标 = 段号*2 + 字段）------------------------------
    li      a0, SEG8
    li      t1, 0x10
    sw      t1, 0(a0)                # seg0.f0
    li      t1, 0x11
    sw      t1, 4(a0)                # seg0.f1
    li      t1, 0x12
    sw      t1, 8(a0)                # seg1.f0
    li      t1, 0x13
    sw      t1, 12(a0)               # seg1.f1
    li      t1, 0x14
    sw      t1, 16(a0)               # seg2.f0
    li      t1, 0x15
    sw      t1, 20(a0)               # seg2.f1
    li      t1, 0x16
    sw      t1, 24(a0)               # seg3.f0
    li      t1, 0x17
    sw      t1, 28(a0)               # seg3.f1

    vsetvli x0, x0, e32, m1, ta, ma  # vl = 4 = 段数
    # ---- G1 vlseg2e32 --------------------------------------------------
    vlseg2e32.v v2, (a0)             # v2 = {0x10,0x12,0x14,0x16}，v3 = {0x11,...}
    li      a1, DSTA
    vse32.v v2, (a1)
    li      a1, DSTB
    vse32.v v3, (a1)
    li      a1, DSTA
    lw      t2, 0(a1)
    li      t3, 0x10
    bne     t2, t3, fail_31
    lw      t2, 12(a1)
    li      t3, 0x16
    bne     t2, t3, fail_31
    li      a1, DSTB
    lw      t2, 0(a1)
    li      t3, 0x11
    bne     t2, t3, fail_31
    lw      t2, 12(a1)
    li      t3, 0x17
    bne     t2, t3, fail_31

    # ---- G2 vsseg2e32 往返 --------------------------------------------
    li      a1, RT
    sw      zero, 0(a1)
    sw      zero, 4(a1)
    sw      zero, 8(a1)
    sw      zero, 12(a1)
    sw      zero, 16(a1)
    sw      zero, 20(a1)
    sw      zero, 24(a1)
    sw      zero, 28(a1)
    vsseg2e32.v v2, (a1)
    li      a0, SEG8
    lw      t2, 0(a1)
    lw      t3, 0(a0)
    bne     t2, t3, fail_32
    lw      t2, 4(a1)
    lw      t3, 4(a0)
    bne     t2, t3, fail_32
    lw      t2, 28(a1)
    lw      t3, 28(a0)
    bne     t2, t3, fail_32

    # ---- G3 vlseg3e32（9 字，vl=3）------------------------------------
    li      a0, SEG9
    li      t1, 0x20
    sw      t1, 0(a0)
    li      t1, 0x21
    sw      t1, 4(a0)
    li      t1, 0x22
    sw      t1, 8(a0)
    li      t1, 0x23
    sw      t1, 12(a0)
    li      t1, 0x24
    sw      t1, 16(a0)
    li      t1, 0x25
    sw      t1, 20(a0)
    li      t1, 0x26
    sw      t1, 24(a0)
    li      t1, 0x27
    sw      t1, 28(a0)
    li      t1, 0x28
    sw      t1, 32(a0)
    vsetvli x0, x0, e32, m1, ta, ma
    li      t0, 3
    vsetvli x0, t0, e32, m1, ta, ma   # vl = 3（AVL=3）
    vlseg3e32.v v4, (a0)              # v4={0x20,0x23,0x26} v5={0x21,0x24,0x27}
                                      # v6={0x22,0x25,0x28}
    li      a1, DSTA
    vse32.v v4, (a1)
    li      a1, DSTB
    vse32.v v5, (a1)
    li      a1, DSTC
    vse32.v v6, (a1)
    li      a1, DSTC
    lw      t2, 8(a1)
    li      t3, 0x28
    bne     t2, t3, fail_33
    li      a1, DSTB
    lw      t2, 4(a1)
    li      t3, 0x24
    bne     t2, t3, fail_33

    # ---- G4 掩码 segment：段 1 关断 -----------------------------------
    li      a0, SEG8
    vsetvli x0, x0, e32, m1, ta, ma
    li      t1, 0x5A5A
    vmv.v.x v2, t1                    # v2/v3 预置旧值
    vmv.v.x v3, t1
    li      t1, 0xD                    # 1101b：段 0/2/3 有效，段 1 关断
    vmv.v.x v0, t1
    vlseg2e32.v v2, (a0), v0.t        # 只取段 0/2/3
    li      a1, DSTA
    vse32.v v2, (a1)
    li      a1, DSTB
    vse32.v v3, (a1)
    li      a1, DSTA
    lw      t2, 4(a1)                 # 段 1 关断 ⇒ v2[1] = 0x5A5A
    li      t3, 0x5A5A
    bne     t2, t3, fail_34
    lw      t2, 8(a1)                 # 段 2 有效 ⇒ 0x14
    li      t3, 0x14
    bne     t2, t3, fail_34
    li      a1, DSTB
    lw      t2, 4(a1)                 # 段 1 关断 ⇒ v3[1] = 0x5A5A
    li      t3, 0x5A5A
    bne     t2, t3, fail_34
    lw      t2, 12(a1)                # 段 3 有效 ⇒ 0x17
    li      t3, 0x17
    bne     t2, t3, fail_34

    # ---- G5 越界：段 2 落进 Device 页 ---------------------------------
    #   base = 0x8000_0FF0，段间距 8 ⇒ 段 2 的字段 0 在 0x8000_1000
    li      a0, 0x80000FF0
    li      t1, 0x31
    sw      t1, 0(a0)
    li      t1, 0x32
    sw      t1, 4(a0)
    li      t1, 0x33
    sw      t1, 8(a0)
    li      t1, 0x34
    sw      t1, 12(a0)
    vsetvli x0, x0, e32, m1, ta, ma
    li      s1, 1
    li      s2, 0x80001000
    li      s3, 5
    li      s4, 2
    vlseg2e32.v v6, (a0)
    ld      t3, 0(sp)
    li      t4, 1
    bne     t3, t4, fail_35

    # ---- 通过 ---------------------------------------------------------
    li      t0, TOHOST
    li      t1, 1
    sw      t1, 0(t0)
1:  j       1b

fail_31: FAILCODE 0x31
fail_32: FAILCODE 0x32
fail_33: FAILCODE 0x33
fail_34: FAILCODE 0x34
fail_35: FAILCODE 0x35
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
