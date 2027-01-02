# =============================================================================
# m3_fp_zfa.S —— Zfa 的 FLI / FROUND 覆盖用例（openpif_fpu 881 / 885-892）
#
# 为什么单独一个用例：**ISS 没有 Zfa 执行器**（`models/iss/internal/cpu/exec_rv64f.go`
# 文件头：Zfa 不在本波次；未注册的指令让 ISS 以 `unimplemented: fli.s` 致命退出），
# 所以这两组指令无法用 ISS 生成 golden。本用例的 expected.txt 按**规范**手工推导，
# 独立参照物是外部参考语料里的两份模型（均未随仓分发）：
#   - Sail 模型 `zfa_insts.sail`（FLI 常量表 / FROUND 语义）
#   - Spike `fli_s.h`、`fli_h.h`（同一张表的第二份实现）
# 因此本用例**不跑 ISS、也不进 lockstep**（README §3 说明）；判定只有
# `RESULT ... PASS` + signature 与手工 golden 逐字相等。
#
# 编码来源：本机工具链 binutils 2.35 不认 Zfa 助记符（`fli.s`/`fround.s` 报
# unrecognized opcode），故一律写成 `.word` 等值编码；编码由
# 「funct5=11110(+rs2=1) / funct5=01000(+rs2=4|5)」字段拼接得到，并与
# xpack binutils 2.43（`-march=rv64if_zfh_zfa`）逐条比对过字节一致。
#
# 覆盖点与期望（signature 32×32 bit，tp = 0x80002000）：
#   w0..w6   FLI.S idx 0/9/12/16/20/26/28   → -1.0 / 0.3125 / 0.5 / 1.0 / 2.0 / 128.0 / 2^15
#   w7..w13  FLI.H idx 0/6/12/16/20/26/28   → -1.0h / 2^-4 / 0.5h / 1.0h / 2.0h / 128.0h / 2^15
#   w14      fround.s(2.7, rne)             → 3.0（非 passthru 档：flt2i→i2flt）
#   w15      fround.s(-2.7, rne)            → -3.0
#   w16      fround.s(2^30, rne)            → 2^30（passthru 档：exp ≥ 150）
#   w17      fround.h(2.5h, rne)            → 2.0h（ties-to-even）
#   w18      froundnx.s(2.7, rtz)           → 2.0
#   w19      froundnx.h(-2.5h, rne)         → -2.0h
#   w20      fround 组后的 fflags           → 0（FROUND 不置 NX，只有 FROUNDNX 置）
#   w21      froundnx 组后的 fflags         → NX = 0x01
#   w22      fround.s(sNaN) 后的 fflags     → NV = 0x10
#   w23      陷阱次数                       → 0
#   w24      fli.s 30                       → +inf（0x7F800000）
#   w25      fli.s 31                       → 规范 qNaN（0x7FC00000）
#   w26      fli.h 31                       → 规范 qNaN（低 16 位 0x7E00，零扩展）
#   w27      fround.s(sNaN) 的 FPR          → 规范 qNaN（0x7FC00000）
#   w28..w31 恒 0（定长占位）
#
# idx 30/31 与 sNaN 结果位型是**规范边界值**（Sail `zfa_insts.sail:104-113`、
# Spike `fli_s.h`/`fli_h.h` 末两项；F 规范 §11.3「NaN 输入 → 规范 NaN + NV」）。
#
# 编译：`./build.sh --hex-only`（ISS 不实现 Zfa，golden 为手工 expected.txt）
#
# @spec-ref RISC-V Zfa 1.0（FLI 常量表、FROUND/FROUNDNX 语义）
# 外部参照：Sail 模型 `zfa_insts.sail`（外部参考语料，未随仓分发）
# @spec-ref spec/design/mas_backend.md §3.5（fflags：只有 FROUNDNX 置 NX）
# @spec-ref spec/ip/exceptions.md §1.3（非法指令）
# =============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0
    li      s11, 0                  # 陷阱计数（本用例期望 0：Zfa 指令全合法）

    li      t0, 0x6000
    csrs    mstatus, t0             # mstatus.FS = Dirty

    # ---------------------------------------------------------------------
    # FLI.S（funct5=11110, rs2=1 → 0xF010_0000 基数）
    # ---------------------------------------------------------------------
    .word   0xf01000d3              # fli.s f1, 0    → -1.0
    .word   0xf0148153              # fli.s f2, 9    → 0.3125
    .word   0xf01601d3              # fli.s f3, 12   → 0.5
    .word   0xf0180253              # fli.s f4, 16   → 1.0
    .word   0xf01a02d3              # fli.s f5, 20   → 2.0
    .word   0xf01d0353              # fli.s f6, 26   → 128.0
    .word   0xf01e03d3              # fli.s f7, 28   → 32768.0（2^15）

    # ---------------------------------------------------------------------
    # FLI.H（fmt=10 → 0xF410_0000 基数）
    # ---------------------------------------------------------------------
    .word   0xf4100453              # fli.h f8, 0    → -1.0h
    .word   0xf41304d3              # fli.h f9, 6    → 2^-4
    .word   0xf4160553              # fli.h f10, 12  → 0.5h
    .word   0xf41805d3              # fli.h f11, 16  → 1.0h
    .word   0xf41a0653              # fli.h f12, 20  → 2.0h
    .word   0xf41d06d3              # fli.h f13, 26  → 128.0h
    .word   0xf41e0753              # fli.h f14, 28  → 2^15

    # ---------------------------------------------------------------------
    # FLI 的规范边界下标（idx 30/31）
    # ---------------------------------------------------------------------
    .word   0xf01f0b53              # fli.s f22, 30  → +inf
    .word   0xf01f8bd3              # fli.s f23, 31  → 规范 qNaN
    .word   0xf41f8c53              # fli.h f24, 31  → 规范 qNaN（0x7E00）

    # ---------------------------------------------------------------------
    # FROUND（funct5=01000, rs2=4；FROUNDNX rs2=5）
    # ---------------------------------------------------------------------
    li      t0, 0x402CCCCD
    fmv.w.x f15, t0                 # 2.7
    li      t0, 0xC02CCCCD
    fmv.w.x f16, t0                 # -2.7
    li      t0, 0x4E800000
    fmv.w.x f17, t0                 # 2^30（已整数 → passthru 档）
    la      a0, h_twofive
    flh     f18, 0(a0)              # 2.5h

    csrw    fflags, zero
    .word   0x404787d3              # fround.s f15, f15, rne   → 3.0
    .word   0x40480853              # fround.s f16, f16, rne   → -3.0
    .word   0x404888d3              # fround.s f17, f17, rne   → 2^30
    .word   0x44490953              # fround.h f18, f18, rne   → 2.0h
    csrr    s1, fflags              # 期望 0

    li      t0, 0x402CCCCD
    fmv.w.x f19, t0                 # 2.7
    la      a1, h_negtwofive
    flh     f20, 0(a1)              # -2.5h

    csrw    fflags, zero
    .word   0x405999d3              # froundnx.s f19, f19, rtz → 2.0
    .word   0x445a0a53              # froundnx.h f20, f20, rne → -2.0h
    csrr    s2, fflags              # 期望 NX = 0x01

    la      a0, w_snan
    flw     f21, 0(a0)              # signaling NaN
    csrw    fflags, zero
    .word   0x404a8ad3              # fround.s f21, f21, rne   → NV（结果位型不作断言）
    csrr    s3, fflags              # 期望 NV = 0x10

    # ---------------------------------------------------------------------
    # signature
    # ---------------------------------------------------------------------
    fmv.x.w t2, f1
    sw      t2, 0(tp)               # w0
    fmv.x.w t2, f2
    sw      t2, 4(tp)               # w1
    fmv.x.w t2, f3
    sw      t2, 8(tp)               # w2
    fmv.x.w t2, f4
    sw      t2, 12(tp)              # w3
    fmv.x.w t2, f5
    sw      t2, 16(tp)              # w4
    fmv.x.w t2, f6
    sw      t2, 20(tp)              # w5
    fmv.x.w t2, f7
    sw      t2, 24(tp)              # w6

    fmv.x.h t2, f8
    slli    t2, t2, 48
    srli    t2, t2, 48              # fmv.x.h 是符号扩展：半精度结果统一零扩展
    sw      t2, 28(tp)              # w7
    fmv.x.h t2, f9
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 32(tp)              # w8
    fmv.x.h t2, f10
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 36(tp)              # w9
    fmv.x.h t2, f11
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 40(tp)              # w10
    fmv.x.h t2, f12
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 44(tp)              # w11
    fmv.x.h t2, f13
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 48(tp)              # w12
    fmv.x.h t2, f14
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 52(tp)              # w13

    fmv.x.w t2, f15
    sw      t2, 56(tp)              # w14
    fmv.x.w t2, f16
    sw      t2, 60(tp)              # w15
    fmv.x.w t2, f17
    sw      t2, 64(tp)              # w16
    fmv.x.h t2, f18
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 68(tp)              # w17
    fmv.x.w t2, f19
    sw      t2, 72(tp)              # w18
    fmv.x.h t2, f20
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 76(tp)              # w19

    sw      s1, 80(tp)              # w20
    sw      s2, 84(tp)              # w21
    sw      s3, 88(tp)              # w22
    sw      s11, 92(tp)             # w23：陷阱次数（期望 0）
    fmv.x.w t2, f22
    sw      t2, 96(tp)              # w24：fli.s 30 → 0x7F800000
    fmv.x.w t2, f23
    sw      t2, 100(tp)             # w25：fli.s 31 → 0x7FC00000
    fmv.x.h t2, f24
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 104(tp)             # w26：fli.h 31 → 0x00007E00
    fmv.x.w t2, f21                 # fround.s(sNaN) 的 FPR 位型
    sw      t2, 108(tp)             # w27：sNaN → 规范 qNaN 0x7FC00000
    sw      zero, 112(tp)           # w28..w31 占位
    sw      zero, 116(tp)
    sw      zero, 120(tp)
    sw      zero, 124(tp)

    # ---- PASS ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# ---------------------------------------------------------------------------
# M 态 trap handler（direct）：记录 cause/tval，跳过故障指令后返回。
# ---------------------------------------------------------------------------
    .balign 4
m_trap:
    csrr    s7, mcause
    csrr    s6, mtval
    csrr    t0, mepc
    addi    s11, s11, 1
    addi    t0, t0, 4
    csrw    mepc, t0
    mret

# ===========================================================================
# 数据
# ===========================================================================
    .section .data
    .align  3
w_snan:
    .word   0x7F800001              # signaling NaN（payload 非 0）
    .align  1
h_twofive:
    .hword  0x4100                  # 2.5h
h_negtwofive:
    .hword  0xC100                  # -2.5h
