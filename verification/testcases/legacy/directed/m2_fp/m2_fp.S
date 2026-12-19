#=============================================================================
# m2_fp.S —— OPENPIF M2 浮点接入定向用例（F + Zfh；core ↔ openpif_fpu）
#
# 目的（M2 gate：core 流水线接入 FPU 后功能正确、与 ISS 逐条一致）：
#   1) mstatus.FS：FS=Off 时浮点指令（含浮点 load/store）→ 非法指令（cause 2，
#      mtval = 该指令编码）；FS=Initial 时执行浮点指令后退休置 Dirty（SD=1）；
#   2) flw/fsw 往返：FPR 经 LSU 存取后低 32 位不变，且装入值按 NaN-box 装箱
#      （装箱后的高 32 位在 lockstep 的 wdata 上可观测）；
#   3) p5 FALU：fadd.s / fsub.s；p6 FMAU：fmul.s / fmadd.s；p7 FDSU：fdiv.s
#      （多拍单元的结果必须与写回 ptag 对上，不串写其它 FPR）；
#   4) IEEE 标志：1.0/0.0 → DZ、fcvt.w.s 的非精确 → NX；fflags 退休点提交、
#      csrw fflags 清零后再累积；
#   5) 动态舍入：csrw frm=RTZ 后 rm=dyn 的 fcvt.w.s(2.9) 取 2（不是 RNE 的 3）；
#   6) 浮点→整型（fcvt.w.s、fmv.x.w）与整型→浮点（fmv.w.x）的符号扩展/
#      装箱方向；feq/flt/fle 结果 0/1、fclass 位图；
#   7) Zfh（半精度）通路：flh / fadd.h / fsh 往返。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS）
#
# signature 期望（由 ISS 生成 expected.txt，逐字比对）：
#   w0  FS=Initial 执行浮点指令后的 mstatus（FS=Dirty、SD=1）  —— R3S1 §19.1.2.1
#   w1  FS=Off 浮点指令的 mcause（2）                          —— exceptions §1.3
#   w2  上条的 mtval（指令编码，0x0000_00D3 = fadd.s f1,f0,f0）—— §2.5
#   w3  flw → fsw 往返的 32 bit（0x4049_0FDB）                 —— isa §2.1
#   w4  fadd.s 1.0+2.0（0x4040_0000）                          —— F §11
#   w5  fsub.s 5.0-1.5（0x4060_0000）
#   w6  fmul.s 2.5*4.0（0x4120_0000）                          —— p6 FMAU
#   w7  fdiv.s 7.0/2.0（0x4060_0000）                          —— p7 FDSU
#   w8  fdiv.s 1.0/0.0（0x7F80_0000 = +inf）
#   w9  上条后的 fflags（DZ = 0x08）                           —— mas_backend §3.5
#   w10 fcvt.w.s(1.5, RNE)（2，NX）                            —— F §11.6
#   w11 上条后的 fflags（DZ|NX = 0x09）
#   w12 fcvt.w.s(2.9, rm=dyn, frm=RTZ)（2）                    —— 动态舍入
#   w13 fmadd.s 2.0*3.0+1.0（0x40E0_0000）                     —— p6 FMAU
#   w14 fadd.h 1.0h+2.0h（0x4200）                             —— Zfh
#   w15 打包 (fclass<<24)|(cmp<<16)|(fflags<<8)|(FS<<4)|trap#   —— 汇总
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc（`$RISCV_PREFIX` 或 PATH 中的 `riscv64-unknown-elf-gcc`）+ 本仓 ISS）：
#   cd verification/testcases/directed/m2_fp && ./build.sh
#
# @spec-ref: spec/ip/isa.md#2.1（浮点指令表）
# @spec-ref: spec/ip/csr.md#2.1（fcsr/fflags/frm）、#3.2（mstatus.FS）
# @spec-ref: spec/ip/exceptions.md#1.3（cause 2）、#2.5（mtval）
# @spec-ref: spec/design/mas_backend.md#3（openpif_fpu）、#3.3（装箱）、#3.5（fflags）
# @spec-ref: spec/design/mas_frontend.md#7.4（448 bit uop / ptag / 三发射口）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0               # MODE=0（direct）：所有 trap 进 m_trap
    li      s0, 0                   # 陷阱计数（handler 递增）

    # ---------------------------------------------------------------------
    # 1) FS=Off（复位值）：浮点指令非法 → cause 2，mtval = 指令编码
    # ---------------------------------------------------------------------
    fadd.s  f1, f0, f0              # FS=00 → illegal（不写 f1、不改 fflags）
    csrr    s1, mcause
    csrr    s2, mtval

    # ---------------------------------------------------------------------
    # 2) FS: Initial(01) → 执行浮点指令后退休置 Dirty(11)，SD=1
    #    顺带把 f0 写成**正确 NaN-box**的 +0.0：RISC-V 规定非 NaN-box 的
    #    FLEN 值读作规范 NaN，而 openpif_fpu 的输入侧不做 unbox（偏差已记录），
    #    定向用例一律只使用正确装箱的 FPR。
    # ---------------------------------------------------------------------
    li      t0, 0x2000              # mstatus.FS = 01
    csrs    mstatus, t0
    li      t0, 0
    fmv.w.x f0, t0                  # f0 = +0.0（退休 → FS=Dirty）
    csrr    s3, mstatus

    li      t0, 0x6000              # FS = 11（后续浮点指令全部合法）
    csrs    mstatus, t0

    # ---------------------------------------------------------------------
    # 3) 常数 → FPR（FMV.W.X：整型源取 GPR，写 FPR 时由 FPU 装箱）
    # ---------------------------------------------------------------------
    li      t0, 0x3F800000
    fmv.w.x f1, t0                  # 1.0
    li      t0, 0x40000000
    fmv.w.x f2, t0                  # 2.0
    li      t0, 0x40A00000
    fmv.w.x f3, t0                  # 5.0
    li      t0, 0x3FC00000
    fmv.w.x f4, t0                  # 1.5
    li      t0, 0x40200000
    fmv.w.x f5, t0                  # 2.5
    li      t0, 0x40800000
    fmv.w.x f6, t0                  # 4.0
    li      t0, 0x40E00000
    fmv.w.x f7, t0                  # 7.0
    li      t0, 0x40400000
    fmv.w.x f8, t0                  # 3.0
    li      t0, 0x40333333
    fmv.w.x f9, t0                  # 2.9（RTZ→2 / RNE→3 的分界点）

    # ---------------------------------------------------------------------
    # 4) flw / fsw 往返（LSU 通路 + 装箱）
    # ---------------------------------------------------------------------
    la      a0, fdata
    la      a1, fscratch
    flw     f10, 0(a0)              # 0x40490FDB（π）
    fsw     f10, 0(a1)
    lw      t1, 0(a1)
    sd      t1, 24(tp)              # w3

    # ---------------------------------------------------------------------
    # 5) 四则（p5 fadd/fsub、p6 fmul、p7 fdiv）+ DZ
    # ---------------------------------------------------------------------
    fadd.s  f11, f1, f2             # 3.0
    fmv.x.w t2, f11
    sd      t2, 32(tp)              # w4

    fsub.s  f12, f3, f4             # 3.5
    fmv.x.w t2, f12
    sd      t2, 40(tp)              # w5

    fmul.s  f13, f5, f6             # 10.0
    fmv.x.w t2, f13
    sd      t2, 48(tp)              # w6

    fdiv.s  f14, f7, f2             # 3.5
    fmv.x.w t2, f14
    sd      t2, 56(tp)              # w7

    fdiv.s  f15, f1, f0             # +inf，置 DZ
    fmv.x.w t2, f15
    sd      t2, 64(tp)              # w8
    csrr    t3, fflags
    sd      t3, 72(tp)              # w9 = DZ

    # ---------------------------------------------------------------------
    # 6) fcvt.w.s + fflags（NX）
    # ---------------------------------------------------------------------
    fcvt.w.s t4, f4, rne            # 1.5 → 2（NX）
    sd      t4, 80(tp)              # w10
    csrr    t3, fflags
    sd      t3, 88(tp)              # w11 = DZ|NX

    # ---------------------------------------------------------------------
    # 7) 整型 → 浮点（I2F 通路：源取 GPR）与动态舍入
    #    w12 = (fcvt.s.w(-3) 位型 << 32) | fcvt.w.s(2.9, rm=dyn, frm=RTZ)
    # ---------------------------------------------------------------------
    li      t0, -3
    fcvt.s.w f24, t0, rne           # -3.0（0xC040_0000，写入 FPR 并装箱）
    fmv.x.w t6, f24                 # 符号扩展到 0xFFFF_FFFF_C040_0000
    slli    t6, t6, 32              # 只保留低 32 位到高半

    li      t0, 1                   # frm = RTZ
    csrw    frm, t0
    fcvt.w.s t5, f9, dyn            # 2.9 → 2（RNE 会得 3）
    csrw    frm, zero               # 还原 RNE
    or      t5, t5, t6
    sd      t5, 96(tp)              # w12

    # ---------------------------------------------------------------------
    # 8) FMA（p6）：2.0*3.0+1.0
    # ---------------------------------------------------------------------
    fmadd.s f16, f2, f8, f1
    fmv.x.w t2, f16
    sd      t2, 104(tp)             # w13

    # ---------------------------------------------------------------------
    # 9) Zfh 半精度：flh / fadd.h / fsh
    # ---------------------------------------------------------------------
    la      a2, hdata
    la      a3, hscratch
    flh     f20, 0(a2)              # 1.0h（0x3C00）
    flh     f21, 2(a2)              # 2.0h（0x4000）
    fadd.h  f22, f20, f21           # 3.0h（0x4200）
    fsh     f22, 0(a3)
    lhu     t6, 0(a3)
    sd      t6, 112(tp)             # w14

    # ---------------------------------------------------------------------
    # 10) 比较 / 分类 / NV，并打包汇总
    # ---------------------------------------------------------------------
    feq.s   a4, f1, f2              # 0
    flt.s   a5, f1, f2              # 1
    fle.s   a6, f2, f1              # 0
    slli    a4, a4, 2
    slli    a5, a5, 1
    or      a4, a4, a5
    or      a4, a4, a6              # cmp = 0b010

    fclass.s a5, f0                 # +0.0 → bit4 = 0x10

    csrw    fflags, zero            # 清零后只累积 0/0 的 NV
    fdiv.s  f23, f0, f0             # 0/0 → qNaN + NV
    csrr    a6, fflags              # 0x10

    csrr    a7, mstatus
    srli    a7, a7, 13
    andi    a7, a7, 3               # FS 字段（应为 3）

    slli    a5, a5, 24              # (fclass << 24)
    slli    a4, a4, 16              # (cmp << 16)
    or      a5, a5, a4
    slli    a6, a6, 8               # (fflags << 8)
    or      a5, a5, a6
    slli    a7, a7, 4               # (FS << 4)
    or      a5, a5, a7
    or      a5, a5, s0              # | trap 计数
    sd      a5, 120(tp)             # w15

    # ---------------------------------------------------------------------
    # 11) 前段结果统一落 signature（w0..w2 依赖 trap 现场）
    # ---------------------------------------------------------------------
    sd      s3, 0(tp)               # w0 = mstatus（FS=Dirty/SD）
    sd      s1, 8(tp)               # w1 = mcause
    sd      s2, 16(tp)              # w2 = mtval

    # ---- 完成：tohost ← 1 ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
1:  j       1b

# ---------------------------------------------------------------------------
# M 态 trap handler（direct）：记录现场（在 s1/s2，主流程随后读取）、
# 跳过故障指令、计数后返回。
# ---------------------------------------------------------------------------
m_trap:
    csrr    s1, mcause
    csrr    s2, mtval
    csrr    t0, mepc
    addi    s0, s0, 1
    addi    t0, t0, 4
    csrw    mepc, t0
    mret

#=============================================================================
# 数据：浮点常数表与可写 scratch
#=============================================================================
    .section .data
    .align  3
fdata:
    .word   0x40490FDB              # π（flw 源）
    .word   0x00000000
    .align  1
hdata:
    .hword  0x3C00                  # 1.0h
    .hword  0x4000                  # 2.0h
    .align  3
fscratch:
    .word   0x00000000
    .word   0x00000000
hscratch:
    .hword  0x0000
    .hword  0x0000
