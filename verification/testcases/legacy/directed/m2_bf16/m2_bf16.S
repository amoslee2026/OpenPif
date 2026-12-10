#=============================================================================
# m2_bf16.S —— FXCR.BP16（bit31）选中 16 bit bfloat16 解释时的浮点语义
#
# 背景（mas_backend.md §3.2.1 D-MAS-BE-23 / assumptions.md#A-145）：
#   OpenPif 的 FXCR bit31 = BP16：置 1 后 16 bit 操作数按 bfloat16 解释
#   （exp 8 / frac 7 / bias 127，位型 = fp32 高 16 位），置 0 为 IEEE binary16。
#   判别准则（与厂商 official `ISA_FP` 的 BP16 段逐条对应）：
#     - bf16 规范 qNaN = 0x7FC0（half 是 0x7E00）；
#     - 0x7FA0 在 bf16 下是 sNaN（quiet 位 = frac[6] = 0）→ 置 NV；half 下是 qNaN；
#     - 0x7FF8 在 bf16 下是 qNaN → 不置 NV；
#     - fcvt.h.s 取 fp32 高 16 位：0x7E000000 → 0x7E00（half 会溢出成 0x7C00+OF）。
#
# 覆盖点：
#   w0  FXCR 复位值（BP16=0）读回                  0
#   w1  `csrs 0x800, 0x8000_0000` 后读回            0x0000_0000_8000_0000
#   w2  bf16 fadd.h(0x7FA0 sNaN, 0x0030)           0x7FC0
#   w3  同上 fflags                                0x10（NV）
#   w4  bf16 fadd.h(1.0, 1.0)                      0x4000（half 解释会得 0x43C0）
#   w5  bf16 fcvt.h.s(0x7E00_0000)                 0x7E00
#   w6  bf16 fmax.h(0x7FA0 sNaN, -0.0)             0x8000
#   w7  同上 fflags                                0x10（NV）
#   w8  `csrw 0x800, 0` 后读回（关 BP16）           0
#   w9  half fadd.h(0x7FA0 qNaN, 0x0030)           0x7E00（IEEE Zfh 规范 NaN）
#   w10 同上 fflags                                0（half 下 0x7FA0 是 qNaN）
#   w11 FS 字段 + 陷阱计数                         0x30
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区
#   0x80001000  tohost（写 1 = PASS）
#
# 编译 / 生成 hex 与 golden：cd verification/testcases/directed/m2_bf16 && ./build.sh
#
# @spec-ref: spec/design/mas_backend.md#321（D-MAS-BE-23）
# @spec-ref: spec/design/assumptions.md#A-145
# @spec-ref: spec/ip/isa.md#2.1（浮点指令表 / NaN-boxing）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0               # MODE=0（direct）
    li      s0, 0                   # 陷阱计数

    # FS = Dirty(11)
    li      t0, 0x6000
    csrs    mstatus, t0

    # ---------------------------------------------------------------------
    # w0/w1：FXCR.BP16 的复位值与置位后的读回
    # ---------------------------------------------------------------------
    csrr    t1, 0x800
    sd      t1, 0(tp)               # w0 = 0

    li      t0, 0x80000000          # BP16 = bit31
    csrw    0x800, t0
    csrr    t1, 0x800
    sd      t1, 8(tp)               # w1 = 0x0000_0000_8000_0000

    # ---------------------------------------------------------------------
    # 装箱常数（fmv.w.x 写 64 位：高 32 位补 1，与 flh 的装箱一致）
    #   f20 = 0xFFFF_FFFF_FFFF_7FA0（bf16 的 sNaN）
    #   f21 = 0xFFFF_FFFF_FFFF_0030（bf16 的小正规数）
    #   f22 = 0xFFFF_FFFF_FFFF_3F80（bf16 的 1.0）
    #   f23 = 0xFFFF_FFFF_7E00_0000（装箱 single 0x7E000000）
    #   f24 = 0xFFFF_FFFF_FFFF_8000（bf16 的 -0.0）
    # ---------------------------------------------------------------------
    li      t0, 0xFFFF7FA0
    fmv.w.x f20, t0
    li      t0, 0xFFFF0030
    fmv.w.x f21, t0
    li      t0, 0xFFFF3F80
    fmv.w.x f22, t0
    li      t0, 0x7E000000
    fmv.w.x f23, t0
    li      t0, 0xFFFF8000
    fmv.w.x f24, t0

    la      a1, scratch

    # ---- w2/w3：sNaN + 小正规数 → 规范 qNaN 0x7FC0 + NV ----
    csrw    fflags, zero
    fadd.h  f10, f20, f21
    fsh     f10, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 16(tp)              # w2 = 0x7FC0
    csrr    t3, fflags
    sd      t3, 24(tp)              # w3 = 0x10

    # ---- w4：bf16 的 1.0 + 1.0 = 2.0 ----
    csrw    fflags, zero
    fadd.h  f11, f22, f22
    fsh     f11, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 32(tp)              # w4 = 0x4000

    # ---- w5：fcvt.h.s(0x7E000000) = 0x7E00（bf16 取高 16 位，无溢出）----
    csrw    fflags, zero
    fcvt.h.s f12, f23
    fsh     f12, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 40(tp)              # w5 = 0x7E00

    # ---- w6/w7：fmax.h(sNaN, -0.0) → -0.0 + NV ----
    csrw    fflags, zero
    fmax.h  f13, f20, f24
    fsh     f13, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 48(tp)              # w6 = 0x8000
    csrr    t3, fflags
    sd      t3, 56(tp)              # w7 = 0x10

    # ---------------------------------------------------------------------
    # w8..w10：关掉 BP16 后回到 half 口径
    #   同一个 0x7FA0 在 half 下是 qNaN → 结果 0x7E00、不置 NV
    # ---------------------------------------------------------------------
    csrw    fflags, zero            # 让 w8 不依赖「FXCR 写是否顺带清标志」这一细节
    csrw    0x800, zero
    csrr    t1, 0x800
    sd      t1, 64(tp)              # w8 = 0
    csrw    fflags, zero
    fadd.h  f14, f20, f21
    fsh     f14, 0(a1)
    lhu     t2, 0(a1)
    sd      t2, 72(tp)              # w9 = 0x7E00
    csrr    t3, fflags
    sd      t3, 80(tp)              # w10 = 0

    # ---- w11：FS=3、陷阱计数=0 ----
    csrr    a3, mstatus
    srli    a3, a3, 13
    andi    a3, a3, 3
    slli    a3, a3, 4
    or      a3, a3, s0
    sd      a3, 88(tp)              # w11 = 0x30

    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

m_trap:
    csrr    t0, mepc
    addi    s0, s0, 1
    addi    t0, t0, 4
    csrw    mepc, t0
    mret

    .section .data
    .align  3
scratch:
    .dword  0
