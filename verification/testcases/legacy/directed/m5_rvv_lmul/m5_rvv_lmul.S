# =============================================================================
# m5_rvv_lmul.S —— VF-F02 核级验证（LMUL>1 跨寄存器组）：常驻定向用例例**
#
# 只用于 W9-T1 的本地取证，不进交付集（交付前删除；门禁允许集不含 verification/testcases/）。
# 期望值全部是**独立手算常量**，失配即 fail；signature 再与 ISS golden 对拍。
#
#   T1  e32/m2 vl=8：vle32 → vadd.vv → vse32，跨 v2|v3 与 v4|v5 两片（和 = 72）
#   T2  e32/m2 vl=8 掩码（v0 掩码组 = v0|v1，逐片）：只有元素 0/2/4/6 被写（和 = 32）
#   T3  e64/m2 vl=4：vmv.v.x 0x11 → vadd.vx +0x11 → vse64（4×0x22 和 = 0x88）
#   T4  e8/m8  vl=128：vmv.v.i 3 → vadd.vx +16 → vse8（128×19 和 = 2432）
#   T5  e32/m2 vl=6：vredsum.vs（初值 v2[0]=1，元素和 21 → 22）——累加器跨片
#
# 内存映射（同 verification/tb/harness/openpif_sim_main.cpp）：
#   0x8000_0000 程序/数据   0x80002000 signature(16×8B)
#   0x80001000 tohost      0x8000_3000 SRC(8×4B)
#   0x8000_3100 DST(8×4B)   0x8000_3200 DST2(8×4B)
#   0x8000_3400 DSTB(4×8B)  0x8000_3500 DSTC(128×1B)
#
# @spec-ref RISC-V Vector Extension 1.0 §4.3/§6/§7/§11/§12
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ SRC,      0x80003000
    .equ DST,      0x80003100
    .equ DST2,     0x80003200
    .equ DSTB,     0x80003400
    .equ DSTC,     0x80003500

_start:
    li      tp, SIG_BASE
    la      t0, m_handler
    csrw    mtvec, t0

    li      a7, 0                   # 陷阱计数（期望 0）
    li      a6, 0                   # err 码（期望 0）
    li      s0, 0
    li      s1, 0
    li      s2, 0
    li      s3, 0
    li      s4, 0

    # ---- SRC[0..7] = 1..8 ----
    li      t0, SRC
    li      t1, 1
    sw      t1, 0(t0)
    li      t1, 2
    sw      t1, 4(t0)
    li      t1, 3
    sw      t1, 8(t0)
    li      t1, 4
    sw      t1, 12(t0)
    li      t1, 5
    sw      t1, 16(t0)
    li      t1, 6
    sw      t1, 20(t0)
    li      t1, 7
    sw      t1, 24(t0)
    li      t1, 8
    sw      t1, 28(t0)

    # =====================================================================
    # T1 e32/m2 vl=8：跨 v2|v3（源）与 v4|v5（目的）
    # =====================================================================
    vsetvli t0, x0, e32, m2, ta, ma       # VLMAX = 128/32*2 = 8 → vl=8
    li      t1, 8
    bne     t0, t1, fail
    li      a3, SRC
    vle32.v v2, (a3)                      # v2 = 1..4、v3 = 5..8
    vadd.vv v4, v2, v2                    # v4 = 2,4,6,8、v5 = 10,12,14,16
    li      a1, DST
    vse32.v v4, (a1)
    # 标量读回求和（源与目的都跨两片：读回 8 个字）
    li      t0, DST
    lw      t1, 0(t0)
    add     s0, s0, t1
    lw      t1, 4(t0)
    add     s0, s0, t1
    lw      t1, 8(t0)
    add     s0, s0, t1
    lw      t1, 12(t0)
    add     s0, s0, t1
    lw      t1, 16(t0)
    add     s0, s0, t1
    lw      t1, 20(t0)
    add     s0, s0, t1
    lw      t1, 24(t0)
    add     s0, s0, t1
    lw      t1, 28(t0)
    add     s0, s0, t1
    li      t2, 72                        # 2+4+6+8+10+12+14+16
    bne     s0, t2, fail

    # =====================================================================
    # T2 e32/m2 vl=8 掩码：v0 掩码组 = v0|v1（逐片），只写元素 0/2/4/6
    # =====================================================================
    li      t0, 0x55                      # 每字节 0b0101_0101：bit0/2/4/6 开（扁平掩码）
    vsetvli x0, x0, e8, m2, ta, ma        # vl=32：v0|v1 各 16 字节都写 0x05
    vmv.v.x v0, t0
    vsetvli x0, x0, e32, m2, ta, mu       # vl=8；mask-undisturbed
    vmv.v.i v4, 0                         # v4|v5 清 0
    vadd.vv v4, v2, v2, v0.t              # 元素 0/2/4/6 → 2,6,10,14
    li      a1, DST2
    vse32.v v4, (a1)
    li      t0, DST2
    lw      t1, 0(t0)
    add     s1, s1, t1
    lw      t1, 8(t0)
    add     s1, s1, t1
    lw      t1, 16(t0)
    add     s1, s1, t1
    lw      t1, 24(t0)
    add     s1, s1, t1
    li      t2, 32                        # 2+6+10+14
    bne     s1, t2, fail

    # =====================================================================
    # T3 e64/m2 vl=4：v10|v11 → v12|v13，每元素 0x11 + 0x11 = 0x22
    # =====================================================================
    li      t0, 0x11
    vsetvli x0, x0, e64, m2, ta, ma       # VLMAX = 2*2 = 4
    vmv.v.x v10, t0
    vadd.vx v12, v10, t0
    li      a1, DSTB
    vse64.v v12, (a1)
    li      t0, DSTB
    ld      t1, 0(t0)
    add     s2, s2, t1
    ld      t1, 8(t0)
    add     s2, s2, t1
    ld      t1, 16(t0)
    add     s2, s2, t1
    ld      t1, 24(t0)
    add     s2, s2, t1
    li      t2, 0x88                      # 4 × 0x22
    bne     s2, t2, fail

    # =====================================================================
    # T4 e8/m8 vl=128：v8..v15 = 3 → v16..v23 = 19，写 128 字节
    # =====================================================================
    li      t0, 3
    vsetvli t4, x0, e8, m8, ta, ma        # VLMAX = 16*8 = 128
    li      t1, 128
    bne     t4, t1, fail
    vmv.v.i v8, 3
    li      t0, 16
    vadd.vx v16, v8, t0
    li      a1, DSTC
    vse8.v v16, (a1)
    # 字节求和（128 × 19 = 2432）
    li      t0, DSTC
    li      t2, 0                         # 计数
    li      t3, 128
tl_loop:
    lbu     t1, 0(t0)
    add     s3, s3, t1
    addi    t0, t0, 1
    addi    t2, t2, 1
    blt     t2, t3, tl_loop
    li      t4, 2432
    bne     s3, t4, fail

    # =====================================================================
    # T5 e32/m2 vl=6 归约（累加器跨片）：vredsum.vs v20, v2
    #    初值 v2[0]=1 + (1+2+3+4+5+6) = 22
    # =====================================================================
    li      a4, 6
    vsetvli t0, a4, e32, m2, ta, ma       # vl=6（rd 与 AVL 分开，便于断言）
    li      t1, 6
    bne     t0, t1, fail
    vredsum.vs v20, v2, v2
    # 结果读回：vse32 只存组内元素 0（本核不含 vmv.x.s，不引入无关指令）
    li      a1, DSTB
    vse32.v v20, (a1)
    li      t0, DSTB
    lw      a0, 0(t0)                     # a0 = vd[0]（组内元素 0）
    li      t2, 22
    bne     a0, t2, fail
    mv      s4, a0

    # ---------------------------------------------------------------------
    # 汇总
    # ---------------------------------------------------------------------
report:
    sd      a7, 0(tp)                     # w0 陷阱数（期望 0）
    sd      a6, 8(tp)                     # w1 err
    sd      s0, 16(tp)                    # w2 e32/m2 和（72）
    sd      s1, 24(tp)                    # w3 掩码跨片和（32）
    sd      s2, 32(tp)                    # w4 e64/m2 和（0x88）
    sd      s3, 40(tp)                    # w5 e8/m8 字节和（2432）
    sd      s4, 48(tp)                    # w6 归约跨片（22）
    sd      zero, 56(tp)
    sd      zero, 64(tp)
    sd      zero, 72(tp)
    sd      zero, 80(tp)
    sd      zero, 88(tp)
    sd      zero, 96(tp)
    sd      zero, 104(tp)
    sd      zero, 112(tp)
    sd      zero, 120(tp)

    li      t0, TOHOST
    beqz    a6, 2f
    slli    t1, a6, 16
    ori     t1, t1, 1
    sd      t1, 0(t0)
3:  j       3b
2:  li      t1, 1
    sd      t1, 0(t0)
4:  j       4b

fail:
    bnez    a6, 9f
    li      a6, 1
9:  j       report

    .balign 4
m_handler:
    csrr    t5, mepc
    csrr    t6, mcause
    addi    a7, a7, 1
    bnez    a6, 1f
    mv      a6, t6
1:  addi    t5, t5, 4
    csrw    mepc, t5
    mret
