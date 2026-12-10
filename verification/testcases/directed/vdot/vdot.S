# =============================================================================
# vdot.S — XTheadVdot（G2：14 条 `th.vmaqa*`）核级定向用例
#
# 语义口径 = 厂商 QEMU V2.8.1（target/riscv/vector_helper.c `do_vext_vv_x`/
#   `do_vext_vx_x` + trans_rvv.c.inc `opivv_x_check`）：
#   - vtype 必须 SEW=e32、LMUL∈{mf2,m1,m2,m4,m8}（本用例用 m1/m2）；
#   - 操作数恒 8 bit（4 个/32 bit lane）：lane i += Σ_j a[4i+j]×b[4i+j]；
#   - .vx 的 a = 32 bit 打包标量的 byte j（不是单字节广播）；
#   - v0[4i+j] 逐乘积掩码；i≥vl 的 lane 不动（tail undisturbed）。
#
# 覆盖：
#   V1-V7   7 条非掩码编码（vv 3 + vx 4），高位置 1 数据区分符号语义
#   V8-V14  同 7 条掩码编码（v0=0x66 每 byte ⇒ 每 lane 只累 j=1,2）
#   V15     vl=2 ⇒ lane2/3 tail 不动
#   V16     e32,m2 ⇒ 8 lane（两片）逐片结果
#
# 注入方式：`.word` 原始编码（Xuantie V2.8.1 汇编器不认 xtheadvdot 助记符）。
# 通过 ⇒ tohost=1；失败 ⇒ 0xDEAD0000+检查号。
# @spec-ref spec/ip/isa.md §2.16 / plan/ongoing/isa-gaps.md G2
# =============================================================================
    .section .text
    .globl _start

    .equ TOHOST, 0x80001000
    .equ SRC1,   0x80003000          # 16 B：01..10
    .equ SRC2,   0x80003020          # 16 B：全 0x02
    .equ MASKV,  0x80003040          # 16 B：全 0x66
    .equ INIT,   0x80003060          # 4 × S32：100/200/300/400
    .equ HIGH1,  0x80003080          # 16 B：全 0xFF（signed -1 / unsigned 255）
    .equ HIGH2,  0x800030A0          # 16 B：全 0x02
    .equ SRC1B,  0x80003200          # 32 B：01..20
    .equ SRC2B,  0x80003240          # 32 B：全 0x02
    .equ INIT2,  0x80003280          # 8 × S32：0
    .equ DST,    0x80003100          # 结果（32 B）
    .equ STACK,  0x80004000

    # 14 条编码（vd=v4；vv 用 vs1=v1/vs2=v2；vx 用 rs1=a0/vs2=v2）
    .equ VMAQA_VV_U,   0x8220e20b
    .equ VMAQAU_VV_U,  0x8a20e20b
    .equ VMAQASU_VV_U, 0x9220e20b
    .equ VMAQA_VX_U,   0x8625620b
    .equ VMAQAU_VX_U,  0x8e25620b
    .equ VMAQASU_VX_U, 0x9625620b
    .equ VMAQAUS_VX_U, 0x9e25620b
    .equ VMAQA_VV_M,   0x8020e20b
    .equ VMAQAU_VV_M,  0x8820e20b
    .equ VMAQASU_VV_M, 0x9020e20b
    .equ VMAQA_VX_M,   0x8425620b
    .equ VMAQAU_VX_M,  0x8c25620b
    .equ VMAQASU_VX_M, 0x9425620b
    .equ VMAQAUS_VX_M, 0x9c25620b
    # e32,m2：vmaqa.vv v8, v5, v10
    .equ VMAQA_VV_U_M2, 0x82a2e40b

    .macro CK off, val, code
        lw      t4, \off(t3)
        li      t5, \val
        beq     t4, t5, 99f
        li      t1, 0xDEAD0000 + \code
        j       fail_done
99:
    .endm

_start:
    la      t0, trap_handler
    csrw    mtvec, t0
    li      sp, STACK
    li      t0, TOHOST
    li      t3, DST
    li      a1, SRC1
    li      a2, SRC2
    li      a3, MASKV
    li      a4, SRC1B
    li      a5, SRC2B
    li      s0, INIT
    li      s1, INIT2
    li      s2, HIGH1
    li      s3, HIGH2

    # ---- 数据准备 ------------------------------------------------------
    li      t2, 0x04030201
    sw      t2, 0(a1)
    li      t2, 0x08070605
    sw      t2, 4(a1)
    li      t2, 0x0C0B0A09
    sw      t2, 8(a1)
    li      t2, 0x100F0E0D
    sw      t2, 12(a1)
    li      t2, 0x02020202
    sw      t2, 0(a2)
    sw      t2, 4(a2)
    sw      t2, 8(a2)
    sw      t2, 12(a2)
    li      t2, 0x66666666
    sw      t2, 0(a3)
    sw      t2, 4(a3)
    sw      t2, 8(a3)
    sw      t2, 12(a3)
    li      t2, 0xFFFFFFFF
    sw      t2, 0(s2)
    sw      t2, 4(s2)
    sw      t2, 8(s2)
    sw      t2, 12(s2)
    li      t2, 0x02020202
    sw      t2, 0(s3)
    sw      t2, 4(s3)
    sw      t2, 8(s3)
    sw      t2, 12(s3)
    li      t2, 100
    sw      t2, 0(s0)
    li      t2, 200
    sw      t2, 4(s0)
    li      t2, 300
    sw      t2, 8(s0)
    li      t2, 400
    sw      t2, 12(s0)
    # SRC1B：01..20
    li      t2, 0x04030201
    sw      t2, 0(a4)
    li      t2, 0x08070605
    sw      t2, 4(a4)
    li      t2, 0x0C0B0A09
    sw      t2, 8(a4)
    li      t2, 0x100F0E0D
    sw      t2, 12(a4)
    li      t2, 0x14131211
    sw      t2, 16(a4)
    li      t2, 0x18171615
    sw      t2, 20(a4)
    li      t2, 0x1C1B1A19
    sw      t2, 24(a4)
    li      t2, 0x201F1E1D
    sw      t2, 28(a4)
    li      t2, 0x02020202
    sw      t2, 0(a5)
    sw      t2, 4(a5)
    sw      t2, 8(a5)
    sw      t2, 12(a5)
    sw      t2, 16(a5)
    sw      t2, 20(a5)
    sw      t2, 24(a5)
    sw      t2, 28(a5)
    sw      zero, 0(s1)
    sw      zero, 4(s1)
    sw      zero, 8(s1)
    sw      zero, 12(s1)
    sw      zero, 16(s1)
    sw      zero, 20(s1)
    sw      zero, 24(s1)
    sw      zero, 28(s1)

    # =====================================================================
    # V1 vmaqa.vv 高位置 1：0xFF(-1) × 0x02 ⇒ -8 / lane
    # =====================================================================
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v1, (s2)
    vle8.v  v2, (s3)
    vsetvli x0, x0, e32, m1, ta, ma
    vmv.v.i v4, 0
    .word   VMAQA_VV_U
    vse32.v v4, (t3)
    CK 0x00, -8, 0x01
    CK 0x04, -8, 0x01
    CK 0x08, -8, 0x01
    CK 0x0c, -8, 0x01

    # V2 vmaqau.vv：255 × 2 × 4 = 2040
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v1, (s2)
    vle8.v  v2, (s3)
    vsetvli x0, x0, e32, m1, ta, ma
    vmv.v.i v4, 0
    .word   VMAQAU_VV_U
    vse32.v v4, (t3)
    CK 0x00, 2040, 0x02
    CK 0x04, 2040, 0x02
    CK 0x08, 2040, 0x02
    CK 0x0c, 2040, 0x02

    # V3 vmaqasu.vv：signed(-1) × unsigned(2) ⇒ -8
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v1, (s2)
    vle8.v  v2, (s3)
    vsetvli x0, x0, e32, m1, ta, ma
    vmv.v.i v4, 0
    .word   VMAQASU_VV_U
    vse32.v v4, (t3)
    CK 0x00, -8, 0x03
    CK 0x04, -8, 0x03
    CK 0x08, -8, 0x03
    CK 0x0c, -8, 0x03

    # =====================================================================
    # V4-V7 .vx 高位置 1：scalar=0x82828282（byte 0x82 = -126 / 130），
    #        vs2=0xFF（-1 / 255）
    # =====================================================================
    li      a0, 0x82828282
    # V4 vmaqa.vx：(-126)×(-1)×4 = 504
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v2, (s2)
    vsetvli x0, x0, e32, m1, ta, ma
    vmv.v.i v4, 0
    .word   VMAQA_VX_U
    vse32.v v4, (t3)
    CK 0x00, 504, 0x04
    CK 0x04, 504, 0x04
    CK 0x08, 504, 0x04
    CK 0x0c, 504, 0x04

    # V5 vmaqau.vx：130×255×4 = 132600
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v2, (s2)
    vsetvli x0, x0, e32, m1, ta, ma
    vmv.v.i v4, 0
    .word   VMAQAU_VX_U
    vse32.v v4, (t3)
    CK 0x00, 132600, 0x05
    CK 0x04, 132600, 0x05
    CK 0x08, 132600, 0x05
    CK 0x0c, 132600, 0x05

    # V6 vmaqasu.vx：signed(-126) × unsigned(255) ×4 = -128520
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v2, (s2)
    vsetvli x0, x0, e32, m1, ta, ma
    vmv.v.i v4, 0
    .word   VMAQASU_VX_U
    vse32.v v4, (t3)
    CK 0x00, -128520, 0x06
    CK 0x04, -128520, 0x06
    CK 0x08, -128520, 0x06
    CK 0x0c, -128520, 0x06

    # V7 vmaqaus.vx：unsigned(130) × signed(-1) ×4 = -520
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v2, (s2)
    vsetvli x0, x0, e32, m1, ta, ma
    vmv.v.i v4, 0
    .word   VMAQAUS_VX_U
    vse32.v v4, (t3)
    CK 0x00, -520, 0x07
    CK 0x04, -520, 0x07
    CK 0x08, -520, 0x07
    CK 0x0c, -520, 0x07

    # =====================================================================
    # V8-V10 掩码 .vv：vs1=01..10、vs2=0x02、v0=0x66 ⇒ 每 lane 只 j=1,2
    #   部分和 10/26/42/58 + init 100/200/300/400 = 110/226/342/458
    # =====================================================================
    # V8 vmaqa.vv (masked)
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v1, (a1)
    vle8.v  v2, (a2)
    vle8.v  v0, (a3)
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v4, (s0)
    .word   VMAQA_VV_M
    vse32.v v4, (t3)
    CK 0x00, 110, 0x08
    CK 0x04, 226, 0x08
    CK 0x08, 342, 0x08
    CK 0x0c, 458, 0x08

    # V9 vmaqau.vv (masked)
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v1, (a1)
    vle8.v  v2, (a2)
    vle8.v  v0, (a3)
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v4, (s0)
    .word   VMAQAU_VV_M
    vse32.v v4, (t3)
    CK 0x00, 110, 0x09
    CK 0x04, 226, 0x09
    CK 0x08, 342, 0x09
    CK 0x0c, 458, 0x09

    # V10 vmaqasu.vv (masked)
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v1, (a1)
    vle8.v  v2, (a2)
    vle8.v  v0, (a3)
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v4, (s0)
    .word   VMAQASU_VV_M
    vse32.v v4, (t3)
    CK 0x00, 110, 0x0a
    CK 0x04, 226, 0x0a
    CK 0x08, 342, 0x0a
    CK 0x0c, 458, 0x0a

    # =====================================================================
    # V11-V14 掩码 .vx：scalar 打包 0x04030201（byte 1,2,3,4），vs2=01..10
    #   j=1,2 ⇒ lane 部分和 13/33/53/73 + init = 113/233/353/473
    # =====================================================================
    li      a0, 0x04030201
    # V11 vmaqa.vx (masked)
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v2, (a1)
    vle8.v  v0, (a3)
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v4, (s0)
    .word   VMAQA_VX_M
    vse32.v v4, (t3)
    CK 0x00, 113, 0x0b
    CK 0x04, 233, 0x0b
    CK 0x08, 353, 0x0b
    CK 0x0c, 473, 0x0b

    # V12 vmaqau.vx (masked)
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v2, (a1)
    vle8.v  v0, (a3)
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v4, (s0)
    .word   VMAQAU_VX_M
    vse32.v v4, (t3)
    CK 0x00, 113, 0x0c
    CK 0x04, 233, 0x0c
    CK 0x08, 353, 0x0c
    CK 0x0c, 473, 0x0c

    # V13 vmaqasu.vx (masked)
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v2, (a1)
    vle8.v  v0, (a3)
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v4, (s0)
    .word   VMAQASU_VX_M
    vse32.v v4, (t3)
    CK 0x00, 113, 0x0d
    CK 0x04, 233, 0x0d
    CK 0x08, 353, 0x0d
    CK 0x0c, 473, 0x0d

    # V14 vmaqaus.vx (masked)
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v2, (a1)
    vle8.v  v0, (a3)
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v4, (s0)
    .word   VMAQAUS_VX_M
    vse32.v v4, (t3)
    CK 0x00, 113, 0x0e
    CK 0x04, 233, 0x0e
    CK 0x08, 353, 0x0e
    CK 0x0c, 473, 0x0e

    # =====================================================================
    # V15 vl=2 tail：只写 lane0/1；lane2/3 保留 init 300/400
    # =====================================================================
    vsetvli x0, x0, e8, m1, ta, ma
    vle8.v  v1, (a1)
    vle8.v  v2, (a2)
    vsetvli x0, x0, e32, m1, ta, ma
    vle32.v v4, (s0)
    li      a0, 2
    vsetvli x0, a0, e32, m1, ta, ma
    .word   VMAQA_VV_U
    vsetvli x0, x0, e32, m1, ta, ma
    vse32.v v4, (t3)
    CK 0x00, 120, 0x0f
    CK 0x04, 252, 0x0f
    CK 0x08, 300, 0x0f
    CK 0x0c, 400, 0x0f

    # =====================================================================
    # V16 e32,m2：8 lane；vs1=v5(01..20)、vs2=v10(全 2)
    #   lane i = (4i+1..4i+4)×2 ⇒ 20,52,84,...,244
    # =====================================================================
    vsetvli x0, x0, e8, m2, ta, ma
    vle8.v  v5, (a4)
    vle8.v  v10, (a5)
    vsetvli x0, x0, e32, m2, ta, ma
    vle32.v v8, (s1)
    .word   VMAQA_VV_U_M2
    vse32.v v8, (t3)
    CK 0x00, 20,  0x10
    CK 0x04, 52,  0x10
    CK 0x08, 84,  0x10
    CK 0x0c, 116, 0x10
    CK 0x10, 148, 0x10
    CK 0x14, 180, 0x10
    CK 0x18, 212, 0x10
    CK 0x1c, 244, 0x10

    # ---- 通过 ----------------------------------------------------------
    li      t1, 1
    sw      t1, 0(t0)
1:  j       1b

fail_done:
    sw      t1, 0(t0)
2:  j       2b

    .align 2
trap_handler:
    # 本用例不应有陷阱；任何 cause 都判失败（0xDEAD00EE）
    li      t1, 0xDEAD00EE
    j       fail_done
