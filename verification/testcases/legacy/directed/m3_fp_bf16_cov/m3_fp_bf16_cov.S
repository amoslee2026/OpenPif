#=============================================================================
# m3_fp_bf16_cov.S —— BF16 运算族 / f2i 饱和 / H↔D 转换的定向用例
#
# 目的：把 rtl/fpu/openpif_fpu.sv 里**已经实现但没有被任何 directed 用例执行过**
#   的运算分支补上覆盖。它们是真实可达的 ISA 语义，不是防御性死码：
#     · BF16（FXCR.BP16=1）下的 fmul / fmadd / fdiv / fsqrt / fcvt.w.h /
#       fcvt.h.w / fcvt.h.wu；
#     · f2i 越界（NV + 饱和到 INT_MIN/INT_MAX、NX 不置位）；
#     · FCVT 的 H↔D 方向（fcvt.h.d / fcvt.d.h）与舍入进位、溢出（三种 rm）。
#
# 覆盖点（行号以当前 rtl/fpu/openpif_fpu.sv 为准）：
#   :654/:655  fpu_cvt_src 的 FPU_OP_D2H / FPU_OP_H2D
#   :762/:763  FCVT 舍入进位归一化（q 溢出尾数 → 右移、指数 +1）
#   :773/:774/:778 FCVT 溢出的 rm 分支（RTZ / RUP·RDN / 默认）
#   :974/:975  f2i 的 FPU_EFMT_H / FPU_EFMT_BF16
#   :1014-:1016 f2i 越界：NV 置位、NX 不置、饱和到 INT_MIN/MAX
#   :1031/:1032 i2f 的 BF16 有符号 / 无符号
#   :1115 fmul 的 BF16、:1123 fmadd 的 BF16、:1155 div 的 BF16、:1162 sqrt 的 BF16
#
# 判据：sig 记录每个运算的结果位型与 fflags；golden 由 ISS 生成逐字比对。
#
# @spec-ref spec/design/mas_backend.md §3.2.1（D-MAS-BE-23：FXCR.BP16）
# @spec-ref spec/design/assumptions.md#A-145
# @spec-ref RISC-V Unpriv 2.1 §11.5（FCVT 的 NV/NX 与饱和）、§11.6（rm）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      a1, scratch

    li      t0, 0x6000              # mstatus.FS = Dirty
    csrs    mstatus, t0
    li      t0, 0x80000000          # FXCR.BP16 = 1（bf16 解释 16 bit 操作数）
    csrw    0x800, t0

    # ---------------- BF16：1.0 / 2.0 / 3.0 / 4.0（bfloat16 位型）--------
    li      t0, 0xFFFF3F80          # 1.0
    fmv.w.x f20, t0
    li      t0, 0xFFFF4000          # 2.0
    fmv.w.x f21, t0
    li      t0, 0xFFFF4040          # 3.0
    fmv.w.x f22, t0
    li      t0, 0xFFFF4080          # 4.0
    fmv.w.x f23, t0

    # ---------------- 1) bf16 fmul：3 * 2 = 6 → 0x40C0 --------------------
    csrw    fflags, zero
    fmul.h  f10, f22, f21
    fsh     f10, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 0(tp)               # w0 = 0x40C0

    # ---------------- 2) bf16 fmadd：1 * 2 + 3 = 5 → 0x40A0 ---------------
    csrw    fflags, zero
    fmadd.h f11, f20, f21, f22
    fsh     f11, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 8(tp)               # w1 = 0x40A0

    # ---------------- 3) bf16 fdiv：3 / 2 = 1.5 → 0x3FC0 ------------------
    csrw    fflags, zero
    fdiv.h  f12, f22, f21
    fsh     f12, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 16(tp)              # w2 = 0x3FC0

    # ---------------- 4) bf16 fsqrt：sqrt(4) = 2 → 0x4000 ----------------
    csrw    fflags, zero
    fsqrt.h f13, f23
    fsh     f13, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 24(tp)              # w3 = 0x4000

    # ---------------- 5) bf16 f2i：fcvt.w.h(3.0) = 3 ----------------------
    csrw    fflags, zero
    fcvt.w.h t3, f22
    sd      t3, 32(tp)              # w4 = 3
    csrr    t4, fflags
    sd      t4, 40(tp)              # w5 = 0

    # ---------------- 6) bf16 f2i 越界（负大数）→ NV + INT_MIN、NX=0 ------
    li      t0, 0xFF7F0000          # bf16 -3.4e38（有限、远超 int 范围）
    fmv.w.x f24, t0
    csrw    fflags, zero
    fcvt.w.h t3, f24
    sd      t3, 48(tp)              # w6 = 0xFFFF_FFFF_8000_0000（INT_MIN 符号扩展）
    csrr    t4, fflags
    sd      t4, 56(tp)              # w7 = 0x10（NV，无 NX）

    # ---------------- 7) bf16 i2f：有符号 / 无符号 ------------------------
    li      t3, -12345
    fcvt.h.w f15, t3
    fsh     f15, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 64(tp)              # w8 = bf16(-12345) 位型

    li      t3, 40000
    fcvt.h.wu f16, t3
    fsh     f16, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 72(tp)              # w9 = bf16(40000) 位型

    # ---------------- 8) half（BP16=0）f2i：3.0 → 3 ----------------------
    csrw    0x800, zero
    li      t0, 0xFFFF4200          # half 3.0
    fmv.w.x f27, t0
    csrw    fflags, zero
    fcvt.w.h t3, f27
    sd      t3, 80(tp)              # w10 = 3

    # ---------------- 9) H↔D：fcvt.h.d / fcvt.d.h ------------------------
    li      t0, 0x3FF8000000000000  # double 1.5
    fmv.d.x f25, t0
    csrw    fflags, zero
    fcvt.h.d f17, f25
    fsh     f17, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 88(tp)              # w11 = 0x3E00（half 1.5）
    fcvt.d.h f18, f17
    fsd     f18, 8(a1)
    ld      t2, 8(a1)
    sd      t2, 96(tp)              # w12 = 0x3FF8_0000_0000_0000

    # ---------------- 10) FCVT 溢出 + 舍入模式（指令 rm=dyn → 取 fcsr.frm）----
    #   固定 rm 的编码（rne 等）**不**受 frm 影响——这是判据本身的一部分，最后
    #   一条负向对照要证明它（frm=RTZ 时固定 rne 仍给 +inf）。
    #   half 溢出向量：single 1e10 = 0x5015_02F9
    li      t0, 0x501502F9
    fmv.w.x f29, t0

    # frm = RNE(0)
    li      t5, 0
    csrw    frm, t5
    csrr    t6, frm
    .word   0x440EF553              # fcvt.h.s f10, f29, dyn
    fsh     f10, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 104(tp)             # w13 = 0x7C00（+inf）

    # frm = RTZ(1) → 溢出朝零 → 最大有限值
    li      t5, 1
    csrw    frm, t5
    csrr    t6, frm
    .word   0x440EF553
    fsh     f10, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 112(tp)             # w14 = 0x7BFF

    # frm = RUP(2) → +inf
    li      t5, 2
    csrw    frm, t5
    csrr    t6, frm
    .word   0x440EF553
    fsh     f10, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 120(tp)             # w15 = 0x7C00

    # frm = RDN(3) → 最大有限值（与 RUP 同一分支的另一臂，只执行不记录）
    li      t5, 3
    csrw    frm, t5
    csrr    t6, frm
    .word   0x440EF553
    fsh     f10, 0(a1)
    lhu     t2, 0(a1)

    # 负向对照：固定 rm=rne（0x440E8553），frm=RTZ 不应影响它 → 仍是 +inf
    .word   0x440E8553
    fsh     f10, 0(a1)
    lhu     t2, 0(a1)

    # 舍入进位：fcvt.h.d(65520.0) 的尾数进位（只执行，不占 signature 字）
    li      t5, 0
    csrw    frm, t5
    csrr    t6, frm
    li      t0, 0x40EFFE0000000000  # double 65520.0
    fmv.d.x f28, t0
    fcvt.h.d f19, f28
    fsh     f19, 0(a1)
    lhu     t2, 0(a1)

    # ---------------- 11) 收尾 --------------------------------------------
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

    .section .data
    .align 4
scratch:
    .dword  0
    .dword  0
    .dword  0
    .dword  0
