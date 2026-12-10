# =============================================================================
# m4_vset.S —— S1（状态/配置层）核级定向用例
#
# 目的（fpu_vector.md §5.1 / rvv.md §2，S1 里程碑）：
#   在 ENABLE_RVV=1 构建上证明 vsetvli/vsetivli/vsetvl 可执行且
#   vl/vtype/vlenb/vstart/vxrm/vxsat/misa.V 全部正确；
#   数据类 V 指令（vadd.vv）的期望随阶段翻转：S1=非法陷阱；S2（第 9 口落地）
#   =正常执行、无陷阱。本文件当前为 S2 口径（见 T13）。
#
# 判据：所有期望都是独立手算常量；任一失配 → err 码非 0 / tohost 非 1。
# 预期陷阱 = 0（S2 口径；S1 构建上 T13 的 vadd.vv 非法，由两向判别覆盖）。
#
# 内存映射（与 verification/tb/harness 一致，见 m5_rvv/link.ld）：
#   0x80002000 signature（16×64 bit）   0x80001000 tohost（写 1 = PASS）
#
# signature 布局（w = 64 bit）：
#   w0 陷阱次数（1）   w1 err 码（0）    w2 misa.V 位（1）  w3 vl（AVL=13）
#   w4 vl（x0→VLMAX=4） w5 vl（AVL=100→4） w6 vl（e64 AVL=3→2） w7 vl（e8m8 AVL=300→128）
#   w8 vl（vsetivli 5） w9 vill 后 vl=0   w10 vl（vsetvl=3） w11 vtype 读回（0x10）
#   w12 vlenb（16）    w13 rd=x0 后 vl（7） w14 vstart 清零证明（0） w15 vxrm/vxsat 回读
#
# 汇编：-march=rv64gcv_zicsr -mabi=lp64d -nostdlib
# @spec-ref spec/design/microarch/fpu_vector.md §5.1
# @spec-ref spec/design/microarch/rvv.md §2
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    # T13 的数据类编码：vadd.vv v1, v2, v3（vm=1, vs2=2, rs1=3, rd=1）
    .equ ILL_INSN, 0x022180D7

_start:
    li      tp, SIG_BASE
    la      t0, m_handler
    csrw    mtvec, t0

    li      a7, 0                   # 陷阱计数
    li      a6, 0                   # err 码
    li      s1, 0                   # w15 累加器（vxrm/vxsat 回读位包）

    # ---- T1: vsetvli AVL=13, e32,m1（VLMAX=4）→ 13≥2*VLMAX ⇒ vl=4（RVV §6.3 规则 3）----
    li      a1, 13
    vsetvli a0, a1, e32, m1, ta, ma
    li      t1, 4
    bne     a0, t1, fail
    sd      a0, 24(tp)              # w3 = 4

    # ---- T2: rs1=x0 → AVL=VLMAX=4 ----
    vsetvli a0, x0, e32, m1, ta, ma
    li      t1, 4
    bne     a0, t1, fail
    sd      a0, 32(tp)              # w4 = 4

    # ---- T3: AVL=100 ≥ 2*VLMAX → vl=VLMAX=4 ----
    li      a1, 100
    vsetvli a0, a1, e32, m1, ta, ma
    li      t1, 4
    bne     a0, t1, fail
    sd      a0, 40(tp)              # w5 = 4

    # ---- T4: e64,m1 → VLMAX=2；AVL=3 → vl=2 ----
    li      a1, 3
    vsetvli a0, a1, e64, m1, ta, ma
    li      t1, 2
    bne     a0, t1, fail
    sd      a0, 48(tp)              # w6 = 2

    # ---- T5: e8,m8 → VLMAX=128；AVL=300 → vl=128 ----
    li      a1, 300
    vsetvli a0, a1, e8, m8, ta, ma
    li      t1, 128
    bne     a0, t1, fail
    sd      a0, 56(tp)              # w7 = 128

    # ---- T6: vsetivli zimm AVL=5, e16,m1 → VLMAX=8 → vl=5 ----
    vsetivli a0, 5, e16, m1, ta, ma
    li      t1, 5
    bne     a0, t1, fail
    sd      a0, 64(tp)              # w8 = 5

    # ---- T7: 非法 vtype（e32,mf8 → VLMAX=0 → vill）→ vl=0、不陷入 ----
    li      a1, 9
    vsetvli a0, a1, e32, mf8, ta, ma
    bnez    a0, fail
    sd      a0, 72(tp)              # w9 = 0

    # ---- T8: vsetvl：vtype 取 rs2=0x10（e32,m1,ta=0,ma=0）、AVL=rs1=3 ----
    li      a1, 3
    li      a2, 0x10
    vsetvl  a0, a1, a2
    li      t1, 3
    bne     a0, t1, fail
    sd      a0, 80(tp)              # w10 = 3

    # ---- T9: vtype CSR 读回 = 0x10 ----
    csrrs   t2, 0xC21, x0
    li      t1, 0x10
    bne     t2, t1, fail
    sd      t2, 88(tp)              # w11 = 0x10

    # ---- T10: vlenb = 16 ----
    csrrs   t2, 0xC22, x0
    li      t1, 16
    bne     t2, t1, fail
    sd      t2, 96(tp)              # w12 = 16

    # ---- T11: rd=x0 的 vset 仍更新状态（selectVL(7,4)=4 经 CSR 证明）----
    li      a1, 7
    vsetvli x0, a1, e32, m1, ta, ma
    csrrs   t2, 0xC20, x0
    li      t1, 4
    bne     t2, t1, fail
    sd      t2, 104(tp)             # w13 = 4

    # ---- T12: vstart/vxrm/vxsat 写读 + vset 清 vstart ----
    li      t2, 5
    csrw    0x008, t2               # vstart = 5
    csrrs   t3, 0x008, x0
    li      t1, 5
    bne     t3, t1, fail
    li      t2, 2
    csrw    0x00A, t2               # vxrm = 2
    csrrs   t3, 0x00A, x0
    li      t1, 2
    bne     t3, t1, fail
    slli    t4, t3, 8
    li      t2, 1
    csrw    0x009, t2               # vxsat = 1
    csrrs   t3, 0x009, x0
    li      t1, 1
    bne     t3, t1, fail
    or      s1, t4, t3              # s1 = {vxrm[7:8], vxsat[0]}
    li      a1, 2
    vsetvli a0, a1, e8, m1, ta, ma  # vset 清 vstart
    csrrs   t3, 0x008, x0
    bnez    t3, fail
    sd      s1, 112(tp)             # w14 = vxrm/vxsat 包

    # ---- T13: 数据类 V 指令（S2 起合法）：vadd.vv 正常执行、无陷阱 ----
    #   S1 构建上此编码非法（cause 2、mtval=ILL_INSN）——S2 第 9 口落地后
    #   在 +define 构建上必须正常完成（陷阱计数保持 0，见 report）。
    .word   ILL_INSN
    nop

    # ---- T14: misa.V 位（bit21）=1（仅 ENABLE_RVV=1 构建成立）----
    csrrs   t2, 0x301, x0           # misa
    slli    t2, t2, 42              # bit21 → bit63
    bgez    t2, fail                # bit21=1 ⇒ 移位后为负
    li      t3, 1
    sd      t3, 16(tp)              # w2 = 1

    j       report

fail:
    bnez    a6, 9f
    li      a6, 1
9:  j       report

# 陷阱入口：illegal(cause 2) 且 mtval=ILL_INSN → 陷阱计数+1、mepc+4 继续；
#   其它 → err 码 = mcause，mepc+4 继续。
    .balign 4
m_handler:
    csrr    t5, mepc
    csrr    t6, mcause
    addi    a7, a7, 1
    li      a4, 2
    bne     t6, a4, mh_bad
    csrr    a4, mtval
    li      a5, ILL_INSN
    bne     a4, a5, mh_bad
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
    # 陷阱次数与 err 码
    sd      a7, 0(tp)               # w0 = 0（S2：vadd 已合法，无预期陷阱）
    sd      a6, 8(tp)               # w1 = 0
    # tohost：err=0 且陷阱=0 才 PASS（S2 语义翻转：T13 不再陷阱）
    bnez    a6, 1f
    bnez    a7, 1f
    li      t1, 1
    la      t0, tohost
    sd      t1, 0(t0)
    j       3f
1:  la      t0, tohost
    li      t1, 2
    sd      t1, 0(t0)
3:  j       3b
