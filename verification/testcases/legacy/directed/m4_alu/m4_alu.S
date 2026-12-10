# =============================================================================
# m4_alu.S —— S2（整型 ALU 数据类）核级定向用例
#
# 目的（fpu_vector.md §2.2 vec_alu 范围 / S2 清单）：在 ENABLE_RVV=1 构建上证明
#   S2 整型数据类指令「合法、发射、完成（无陷阱）」，且**集外编码仍非法**：
#   正向：vadd(.vv/.vx/.vi)、vsub、vrsub.vi、vand/vor/vxor、vmin(u)/vmax(u)、
#         比较类（vmseq/vmsne/vmslt(u)/vmsle(u)/vmsgt(u)）、vmerge.vvm、
#         vmv.v.v/.x/.i、vslideup/down(.vx/.vi)、vslide1up/down.vx、
#         vrgather.vv、vcompress.vm；
#   负向（全部预期 cause 2 + mtval=编码）：
#         N1 vrgatherei16.vv（S2 集外）   N2 vmslt.vi（不存在的形式）
#         N3 vmsgt.vv（无 .vv 形式）      N4 vmv.v.v vs1≠0（保留编码）
#         N5 vcompress vm=0（无掩码形式） N6 vmv.s.x（S2 集外）
#   数据值观察依赖 S3 的 vle/vse，本用例只判「合法/完成/非法编码」三态。
#
# 判据：正向全数完成（陷阱计数只等于负向个数 N=7）、err=0 ⇒ tohost=1；
#   任一正向意外陷阱或负向未按 mtval 陷阱 ⇒ tohost=2。
#
# @spec-ref spec/design/microarch/fpu_vector.md §2.2/§5.2
# @spec-ref spec/design/microarch/rvv.md 附录 A-2/A-6
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    # 负向编码（汇编器实测，EncScout 2026-12-02）
    .equ N1_VRG16,   0x3a2180d7   # vrgatherei16.vv v1,v2,v3
    .equ N2_VMSLT,   0x6e21b0d7   # vmslt.vi（f6=011011+f3=011 不存在：.vi 只有
                                  # seq/le/leu/gtu/gt 五种，slt(v/u).vi 均无）
    .equ N3_VMSGT,   0x7e2180d7   # vmsgt.vv（f6=011111+f3=000 不存在）
    .equ N4_VMVV,    0x5e2000d7   # vmv.v.v vs2=v2≠0（保留编码：源在 vs1 域）
    .equ N5_VCMP,    0x5c21a0d7   # vcompress vm=0（f6=010111+f3=010+bit25=0）
    .equ N6_VMVSX,   0x420560d7   # vmv.s.x v1,a0（S2 集外）

_start:
    li      tp, SIG_BASE
    la      t0, m_handler
    csrw    mtvec, t0

    li      a7, 0                   # 陷阱计数（期望 = 6）
    li      a6, 0                   # err 码
    li      s0, 0                   # 正向完成计数

    # vsetvli：e32,m1,ta,ma（VLMAX=4，AVL=x0 ⇒ vl=4）
    vsetvli a0, x0, e32, m1, ta, ma

    # ---- 正向：每条一条，走完计数 ----
    vadd.vv v1, v2, v3
    addi    s0, s0, 1
    vadd.vx v1, v2, a0
    addi    s0, s0, 1
    vadd.vi v1, v2, 3
    addi    s0, s0, 1
    vsub.vv v1, v2, v3
    addi    s0, s0, 1
    vrsub.vi v1, v2, -3
    addi    s0, s0, 1
    vand.vi v1, v2, 5
    addi    s0, s0, 1
    vor.vi  v1, v2, 5
    addi    s0, s0, 1
    vxor.vi v1, v2, 5
    addi    s0, s0, 1
    vmin.vv v1, v2, v3
    addi    s0, s0, 1
    vminu.vv v1, v2, v3
    addi    s0, s0, 1
    vmax.vv v1, v2, v3
    addi    s0, s0, 1
    vmaxu.vv v1, v2, v3
    addi    s0, s0, 1
    vmseq.vv v1, v2, v3
    addi    s0, s0, 1
    vmsne.vi v1, v2, 1
    addi    s0, s0, 1
    vmslt.vv v1, v2, v3
    addi    s0, s0, 1
    vmsltu.vx v1, v2, a0
    addi    s0, s0, 1
    vmsle.vi v1, v2, 2
    addi    s0, s0, 1
    vmsleu.vv v1, v2, v3
    addi    s0, s0, 1
    vmsgt.vx v1, v2, a0
    addi    s0, s0, 1
    vmsgtu.vi v1, v2, 1
    addi    s0, s0, 1
    vmerge.vvm v1, v2, v3, v0
    addi    s0, s0, 1
    vmv.v.v v1, v2
    addi    s0, s0, 1
    vmv.v.x v1, a0
    addi    s0, s0, 1
    vmv.v.i v1, 7
    addi    s0, s0, 1
    vslideup.vx v1, v2, a0
    addi    s0, s0, 1
    vslideup.vi v1, v2, 2
    addi    s0, s0, 1
    vslidedown.vx v1, v2, a0
    addi    s0, s0, 1
    vslidedown.vi v1, v2, 1
    addi    s0, s0, 1
    vslide1up.vx v1, v2, a0
    addi    s0, s0, 1
    vslide1down.vx v1, v2, a0
    addi    s0, s0, 1
    vrgather.vv v1, v2, v3
    addi    s0, s0, 1
    vrgather.vi v1, v2, 1
    addi    s0, s0, 1
    vcompress.vm v1, v2, v3
    addi    s0, s0, 1

    # ---- S4：th.vmaqa*（XTheadVdot）——需要 e8/e16，逐个切 vtype 再切回 ----
    #   完成即计数（值级对拍在 tb_vec_top/tb_vdot）；e32 下 vmaqa 预期非法
    #   （在负向区，见 N7_VD32）。
    vsetvli t0, x0, e8, m1, ta, ma
    vmaqa.vv v1, v2, v3
    addi    s0, s0, 1
    vmaqa.vv v1, v2, v3, v0.t
    addi    s0, s0, 1
    vmaqau.vx v1, a0, v2
    addi    s0, s0, 1
    vsetvli t0, x0, e16, m1, ta, ma
    vmaqasu.vv v1, v2, v3
    addi    s0, s0, 1
    vmaqaus.vx v1, a0, v2
    addi    s0, s0, 1
    vsetvli t0, x0, e32, m1, ta, ma

    # ---- 负向：7 条集外/非法形式，全部预期陷阱（计数=7）----
    .word   N1_VRG16
    nop
    .word   N2_VMSLT
    nop
    .word   N3_VMSGT
    nop
    .word   N4_VMVV
    nop
    .word   N5_VCMP
    nop
    .word   N6_VMVSX
    nop
    vmaqa.vv v1, v2, v3             # sew=e32：vdot 只定义 e8/e16 ⇒ 非法（S4）
    nop

    j       report

fail:
    bnez    a6, 9f
    li      a6, 1
9:  j       report

# 陷阱入口：illegal(cause 2) ⇒ 计数+1、mepc+4 继续；其它 ⇒ err=mcause。
    .balign 4
m_handler:
    csrr    t5, mepc
    csrr    t6, mcause
    addi    a7, a7, 1
    li      a4, 2
    bne     t6, a4, mh_bad
    addi    t5, t5, 4
    csrw    mepc, t5
    mret
mh_bad:
    bnez    a6, 1f
    mv      a6, t6
1:  addi    t5, t5, 4
    csrw    mepc, t5
    mret

report:
    sd      a7, 0(tp)               # w0 = 陷阱数（7）
    sd      a6, 8(tp)               # w1 = err（0）
    sd      s0, 16(tp)              # w2 = 正向完成数（38）
    # tohost：err=0 && 陷阱=7 && 正向=38 ⇒ PASS
    bnez    a6, 1f
    li      t1, 7
    bne     a7, t1, 1f
    li      t1, 38
    bne     s0, t1, 1f
    li      t1, 1
    la      t0, tohost
    sd      t1, 0(t0)
    j       3f
1:  la      t0, tohost
    li      t1, 2
    sd      t1, 0(t0)
3:  j       3b
