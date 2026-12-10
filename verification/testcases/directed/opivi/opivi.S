# =============================================================================
# opivi.S — OPIVI 立即数形（vadd/vrsub/vand/vor/vxor/vms*/vrgather `.vi`）核级定向用例
#
# 目的：证明 7 族 `.vi` 编码的 b 操作数是 **imm5**（按 SEW 符号扩展广播），
#   而不是 insn[19:15] 所指的 VR（旧实现把 imm5 当 vs1 寄存器号读 ⇒ 值错）。
#   每族一例 + 掩码形：
#     C1 vadd.vi   C2 vrsub.vi  C3 vand.vi  C4 vor.vi  C5 vxor.vi
#     C6 vmsne.vi（掩码形，vm=0/vma=mu ⇒ 掩掉位保留）
#     C7 vrgather.vi（常量下标 = imm5）
#     C8 vadd.vi 掩码形（vm=0/vma=mu ⇒ 掩掉元素保持旧值）
#     C9 vmv.v.i（回归：既有立即数 merge 形）
#
# 判据：所有目的元素逐值等于期望；任何非预期陷阱 ⇒ tohost = 0xDEAD00EE。
# 通过 ⇒ tohost = 1。
#
# @spec-ref RVV 1.0 §11.1（OPIVI 整数立即数）、§16.3（掩码 merge）
# =============================================================================
    .section .text
    .globl _start

    .equ TOHOST,   0x80001000
    .equ SRC,      0x80002000
    .equ DST,      0x80002100
    .equ STACK,    0x80002F00

    .macro FAILCODE code
    li      t0, TOHOST
    li      t1, 0xDEAD0000 + \code
    sw      t1, 0(t0)
9:  j       9b
    .endm

    # 逐 e32 元素比较：lw dst+off 与期望立即数
    .macro CK off, expect, target
    lw      t2, \off(a2)
    li      t3, \expect
    bne     t2, t3, \target
    .endm

_start:
    la      t0, m_handler
    csrw    mtvec, t0
    li      sp, STACK

    # ---- 源 = {1,2,3,4}（e32,m1,vl=4）---------------------------------
    li      a0, SRC
    li      t1, 1
    sw      t1, 0(a0)
    li      t1, 2
    sw      t1, 4(a0)
    li      t1, 3
    sw      t1, 8(a0)
    li      t1, 4
    sw      t1, 12(a0)

    vsetvli x0, x0, e32, m1, ta, ma
    li      a2, DST
    vle32.v v2, (a0)

    # ---- C1 vadd.vi 3 ⇒ {4,5,6,7} -------------------------------------
    vadd.vi v3, v2, 3
    vse32.v v3, (a2)
    CK 0,   4, fail_11
    CK 4,   5, fail_11
    CK 8,   6, fail_11
    CK 12,  7, fail_11

    # ---- C2 vrsub.vi -3 ⇒ imm - vs2 = {-4,-5,-6,-7} -------------------
    vrsub.vi v3, v2, -3
    vse32.v v3, (a2)
    CK 0,   -4, fail_12
    CK 4,   -5, fail_12
    CK 8,   -6, fail_12
    CK 12,  -7, fail_12

    # ---- C3 vand.vi 5 ⇒ {1,0,1,4} -------------------------------------
    vand.vi v3, v2, 5
    vse32.v v3, (a2)
    CK 0,   1, fail_13
    CK 4,   0, fail_13
    CK 8,   1, fail_13
    CK 12,  4, fail_13

    # ---- C4 vor.vi 5 ⇒ {5,7,7,5} --------------------------------------
    vor.vi v3, v2, 5
    vse32.v v3, (a2)
    CK 0,   5, fail_14
    CK 4,   7, fail_14
    CK 8,   7, fail_14
    CK 12,  5, fail_14

    # ---- C5 vxor.vi 5 ⇒ {4,7,6,1} -------------------------------------
    vxor.vi v3, v2, 5
    vse32.v v3, (a2)
    CK 0,   4, fail_15
    CK 4,   7, fail_15
    CK 8,   6, fail_15
    CK 12,  1, fail_15

    # ---- C6 vmsne.vi 掩码形：v2={4,9,3,9}、v0 旧=5（位 0/2）-----------
    #   mu ⇒ 掩掉位保留 0 ⇒ v0 = {bit0=1(4≠3), bit1=0, bit2=0(3==3), bit3=0}
    li      t1, 4
    sw      t1, 0(a0)
    li      t1, 9
    sw      t1, 4(a0)
    li      t1, 3
    sw      t1, 8(a0)
    li      t1, 9
    sw      t1, 12(a0)
    vsetvli x0, x0, e32, m1, tu, mu
    vle32.v v2, (a0)
    li      t1, 5
    vmv.v.x v0, t1
    vmsne.vi v0, v2, 3, v0.t
    vse32.v v0, (a2)
    lw      t2, 0(a2)
    li      t3, 1
    bne     t2, t3, fail_16

    # ---- C7 vrgather.vi 2 ⇒ 每元素 = vs2[2] = 3（常量下标）------------
    li      t1, 1
    sw      t1, 0(a0)
    li      t1, 2
    sw      t1, 4(a0)
    li      t1, 3
    sw      t1, 8(a0)
    li      t1, 4
    sw      t1, 12(a0)
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v2, (a0)
    vrgather.vi v3, v2, 2
    vse32.v v3, (a2)
    CK 0,   3, fail_17
    CK 4,   3, fail_17
    CK 8,   3, fail_17
    CK 12,  3, fail_17

    # ---- C8 vadd.vi 掩码形（mu）：v3 旧值保留在被掩元素 -----------------
    vsetvli x0, x0, e32, m1, tu, mu
    li      t1, 0xAAAA
    vmv.v.x v3, t1
    li      t1, 5
    vmv.v.x v0, t1
    vadd.vi v3, v2, 3, v0.t
    vse32.v v3, (a2)
    CK 0,   4,           fail_18
    CK 4,   0xAAAA,      fail_18
    CK 8,   6,           fail_18
    CK 12,  0xAAAA,      fail_18

    # ---- C9 vmv.v.i 7（回归）------------------------------------------
    vsetvli x0, x0, e32, m1, ta, ma
    vmv.v.i v3, 7
    vse32.v v3, (a2)
    CK 0,   7, fail_19
    CK 4,   7, fail_19
    CK 8,   7, fail_19
    CK 12,  7, fail_19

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
fail_16: FAILCODE 0x16
fail_17: FAILCODE 0x17
fail_18: FAILCODE 0x18
fail_19: FAILCODE 0x19
fail_unexp: FAILCODE 0xEE

    .align 2                # mtvec BASE 必须 4 B 对齐、mode=00（direct）
m_handler:
    j       fail_unexp
