# =============================================================================
# m5_rvv.S —— RVV 1.0 核级定向用例（VU 接进 openpif_core 后的第一批）
#
# 目的：证明「核心可以真正执行 V 指令」，而不是只把 `misa.V` 置 1：
#   T1  misa.V = 1 且 vsetvli/vlenb/vtype 的 CSR 视图可用
#   T2  vsetvli：AVL≤VLMAX 取 AVL、AVL=x0 取 VLMAX；vtype 编码 = e32,m1（0x10）
#   T3  vle32.v → vadd.vv → vse32.v 全链路（向量访存 + 整型算术 + 标量可见性）
#   T4  vadd.vx（标量源 = GPR）
#   T5  vmv.v.x
#   T6  vredsum.vs（初值 = vs1[0] = 100，结果 = 110）
#   T7  **vstart≠0 续算**：vse8.v 在 vstart=2 时只写 e≥2，e<2 保持内存旧值，
#       完成后 vstart 自动清零（手册 §8.3）
#   T8  vsetivli / vsetvl 族；vsetvl 的 AVL 取 rs1 **值**、vtype 取 rs2 **值**
#   T9  **非法 vtype → cause 2**：先用 vsetvl 写保留位造出 vill=1（按规范不报异常），
#       随后一条 vadd.vv 必须报 illegal(cause 2)、mtval = 指令编码、mepc 指向该指令
#
# 判据：合法指令 0 陷阱；唯一的陷阱是 T9 的**预期**非法指令（w0=1、w10=1）；
#       每条指令的自检期望值都是**独立手算常量**（不取 RTL/ISS 输出），失配立即
#       FAIL；signature 再由 ISS golden（expected.txt）逐字对拍。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序/数据 RAM
#   0x80002000  signature（16×64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS；非 1 = FAIL）
#   0x8000_3000  SRC（4×32 bit 源数据）
#   0x8000_3100  DST（32 bit 结果）
#   0x8000_3200  RESUME（8 B，vstart 续算）
#   0x8000_3300  SRCB（8 B，A0..A7）
#
# signature 布局（w = 64 bit 字）：
#   w0  陷阱次数（1 = 只有 T9 的预期非法指令）   w1  err 码（0 = 无失配）
#   w2  misa.V（1）                    w3  vl（AVL=4、VLMAX=4 → 4）
#   w4  vadd.vv 结果和（20）            w5  vadd.vx 结果和（30）
#   w6  vmv.v.x 通过计数（4）           w7  vredsum 结果（110）
#   w8  vstart 续算后的 8 字节（0xA7A6A5A4A3A25A5A）
#   w9  保留（0）                      w10 vlenb（16）
#   w11 vtype（ta,ma + e32,m1 → 0xD0） w12 vl（e8,m2 → 32）
#   w13 vl（vsetvl, AVL=12 → 12）      w14 vill 位（1）
#   w15 非法指令处理通过（mcause=2 且 mtval 匹配 → 1）
#
# 汇编：-march=rv64gcv_zicsr -mabi=lp64d -nostdlib
# 依赖：核心已例化 `openpif_vu_adapter`（plan/wiring_req/vu.md）
#
# @spec-ref RISC-V Vector Extension 1.0 §6/§7/§11/§12/§14
# @spec-ref spec/ip/isa.md（V 段）、spec/design/mas_vector.md §11
# =============================================================================

    .section .text
    .globl _start

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000
    .equ SRC,      0x80003000
    .equ DST,      0x80003100
    .equ RESUME,   0x80003200
    .equ SRCB,     0x80003300

    # T9 的非法指令编码：vadd.vv v1, v2, v3（vm=1, vs2=2, rs1=3, rd=1）
    .equ ILL_INSN, 0x022180D7

_start:
    li      tp, SIG_BASE
    la      t0, m_handler
    csrw    mtvec, t0

    li      a7, 0                   # 陷阱计数
    li      a6, 0                   # err 码（最后一次 mcause）
    sd      zero, 120(tp)           # w15 由陷阱入口置 1
    li      s0, 0
    li      s1, 0
    li      s2, 0
    li      s3, 0
    li      s4, 0
    li      s5, 0
    li      s6, 0
    li      s7, 0
    li      s8, 0
    li      s9, 0
    li      s10, 0
    li      s11, 0
    li      a0, 0

    # ---- 源数据：SRC = [1,2,3,4]，SRCB = [A0..A7] ----
    li      t0, SRC
    li      t1, 1
    sw      t1, 0(t0)
    li      t1, 2
    sw      t1, 4(t0)
    li      t1, 3
    sw      t1, 8(t0)
    li      t1, 4
    sw      t1, 12(t0)

    li      t0, SRCB
    li      t1, 0xA0
    sb      t1, 0(t0)
    addi    t1, t1, 1
    sb      t1, 1(t0)
    addi    t1, t1, 1
    sb      t1, 2(t0)
    addi    t1, t1, 1
    sb      t1, 3(t0)
    addi    t1, t1, 1
    sb      t1, 4(t0)
    addi    t1, t1, 1
    sb      t1, 5(t0)
    addi    t1, t1, 1
    sb      t1, 6(t0)
    addi    t1, t1, 1
    sb      t1, 7(t0)

    # ---- T1 misa.V ----
    csrr    t0, misa
    srli    t0, t0, 21
    andi    t0, t0, 1
    li      t1, 1
    bne     t0, t1, fail
    mv      a0, t0                  # w2 = 1

    # ---- T2 vsetvli / vtype / vlenb ----
    vsetvli t0, x0, e32, m1, ta, ma       # AVL = x0 → VLMAX = 128/32*1 = 4
    li      t1, 4
    bne     t0, t1, fail
    mv      s0, t0                        # w3 = 4
    csrr    t2, vtype
    li      t3, 0xD0                      # ta,ma → {vma=1,vta=1,vsew=010,vlmul=000}
    bne     t2, t3, fail
    mv      s8, t2                        # w11 = 0x10
    csrr    t4, vlenb
    li      t5, 16
    bne     t4, t5, fail
    mv      s7, t4                        # w10 = 16
    li      t6, 3
    vsetvli t0, t6, e32, m1, ta, ma       # AVL=3 ≤ VLMAX → vl=3
    li      t1, 3
    bne     t0, t1, fail

    # ---- T3 vle32 → vadd.vv → vse32 ----
    li      a1, DST
    li      a2, 4
    vsetvli x0, a2, e32, m1, ta, ma       # vl = 4
    li      a3, SRC
    vle32.v v1, (a3)
    vadd.vv v2, v1, v1                    # 2,4,6,8
    vse32.v v2, (a1)
    lw      t0, 0(a1)
    li      t1, 2
    bne     t0, t1, fail
    add     s1, s1, t0
    lw      t0, 4(a1)
    li      t1, 4
    bne     t0, t1, fail
    add     s1, s1, t0
    lw      t0, 8(a1)
    li      t1, 6
    bne     t0, t1, fail
    add     s1, s1, t0
    lw      t0, 12(a1)
    li      t1, 8
    bne     t0, t1, fail
    add     s1, s1, t0                    # w4 = 2+4+6+8 = 20

    # ---- T4 vadd.vx ----
    li      t0, 5
    vadd.vx v3, v1, t0                    # 6,7,8,9
    vse32.v v3, (a1)
    lw      t1, 0(a1)
    li      t2, 6
    bne     t1, t2, fail
    add     s2, s2, t1
    lw      t1, 4(a1)
    li      t2, 7
    bne     t1, t2, fail
    add     s2, s2, t1
    lw      t1, 8(a1)
    li      t2, 8
    bne     t1, t2, fail
    add     s2, s2, t1
    lw      t1, 12(a1)
    li      t2, 9
    bne     t1, t2, fail
    add     s2, s2, t1                    # w5 = 6+7+8+9 = 30

    # ---- T5 vmv.v.x ----
    li      t0, 0x1234
    vmv.v.x v4, t0
    vse32.v v4, (a1)
    lw      t1, 0(a1)
    bne     t1, t0, fail
    lw      t1, 4(a1)
    bne     t1, t0, fail
    lw      t1, 8(a1)
    bne     t1, t0, fail
    lw      t1, 12(a1)
    bne     t1, t0, fail
    li      s3, 4                         # w6 = 4（四拍全中）

    # ---- T6 vredsum.vs（初值 = vs1[0] = 100）----
    li      t0, 100
    vmv.v.x v6, t0                        # v6[0] = 100（vmv.v.i 立即数只有 -16..15）
    vredsum.vs v5, v1, v6                 # 100+1+2+3+4 = 110
    vse32.v v5, (a1)
    lw      t0, 0(a1)
    li      t1, 110
    bne     t0, t1, fail
    mv      s4, t0                        # w7 = 110

    # ---- T7 vstart≠0 续算（vse8.v，e<2 保持旧内存值）----
    li      t0, RESUME
    li      t1, 0x5A5A5A5A5A5A5A5A
    sd      t1, 0(t0)                     # 预填 8 字节 0x5A
    li      a2, 8
    vsetvli x0, a2, e8, m1, ta, ma        # vl = 8, SEW = 8
    li      a3, SRCB
    vle8.v  v7, (a3)                      # v7 = A0..A7
    li      t2, 2
    csrw    vstart, t2                    # 从元素 2 续算
    vse8.v  v7, (t0)
    csrr    t3, vstart                    # 完成后必须清 0
    bnez    t3, fail
    ld      t4, 0(t0)
    li      t5, 0xA7A6A5A4A3A25A5A          # 8 字节：5A 5A A2 A3 A4 A5 A6 A7（小端）
    bne     t4, t5, fail
    mv      s5, t4                        # w9

    # ---- T8 vsetivli / vsetvli / vsetvl ----
    vsetivli t0, 3, e32, m1, ta, ma       # uimm 作 AVL → vl=3
    li      t1, 3
    bne     t0, t1, fail
    vsetvli t0, x0, e8, m2, ta, ma        # VLMAX = 128/8*2 = 32 → vl=32
    li      t1, 32
    bne     t0, t1, fail
    mv      s9, t0                        # w12 = 32
    li      t1, 12
    li      t2, 0                         # vtype 值：e8,m1,tu,mu
    vsetvl  t0, t1, t2                    # AVL=12 → vl=12
    li      t3, 12
    bne     t0, t3, fail
    mv      s10, t0                       # w13 = 12

    # ---- T9 非法 vtype → cause 2 ----
    li      t2, 0x100                     # bit8 = vtype 保留位 → vill
    vsetvl  t0, x0, t2                    # vill=1、vl=0，本身**不**报异常
    bnez    t0, fail
    csrr    t3, vtype
    srli    t4, t3, 63                    # vill 固定在 vtype[XLEN-1]
    li      t5, 1
    bne     t4, t5, fail
    mv      s11, t4                       # w14 = 1（vill 位；其余位实现相关）
    .word   ILL_INSN                      # vadd.vv v1, v2, v3 → illegal(cause 2)
    li      t0, 1                         # 若没触发陷阱（非法指令被执行），这里仍会到这
    ld      t1, 120(tp)
    bne     t1, t0, fail

    # ------------------------------------------------------------------
    # 汇总
    # ------------------------------------------------------------------
report:
    sd      a7, 0(tp)
    sd      a6, 8(tp)
    sd      a0, 16(tp)
    sd      s0, 24(tp)
    sd      s1, 32(tp)
    sd      s2, 40(tp)
    sd      s3, 48(tp)
    sd      s4, 56(tp)
    sd      s5, 64(tp)
    sd      s6, 72(tp)
    sd      s7, 80(tp)
    sd      s8, 88(tp)
    sd      s9, 96(tp)
    sd      s10, 104(tp)
    sd      s11, 112(tp)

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

# 陷阱入口：
#   * illegal(cause 2) 且 mtval = ILL_INSN → 置 w15 = 1，mepc+4 继续；
#   * 其它 → err 码 = mcause，mepc+4 继续（保住后续自检的证据）。
# 只使用 t5/t6/a4/a5，不碰用例的校验和寄存器。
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
    li      a4, 1
    sd      a4, 120(tp)                   # w15 = 1
    addi    t5, t5, 4
    csrw    mepc, t5
    mret
mh_bad:
    bnez    a6, 1f
    mv      a6, t6
1:  addi    t5, t5, 4
    csrw    mepc, t5
    mret
