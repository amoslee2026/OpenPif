#=============================================================================
# m2_fp_d.S —— OPENPIF M2 RV64D（双精度浮点）定向用例（core ↔ openpif_fpu）
#
# 目的（A-17′，2026-11-13 X-02=2-01 决策：RV64D 必须实现）：
#   1) mstatus.FS 门控对 D 同样生效：FS=Off 时 fadd.d → 非法指令（cause 2，
#      mtval = 该指令编码）；随后执行 D 指令退休置 FS=Dirty；
#   2) D 四则 + 开方 + 融合乘加（p5 FALU / p6 FMAU / p7 FDSU 的 D 实例）；
#   3) FCVT：S→D（宽化精确）、D→S（窄化舍入 + NX）、W→D、D→W（rtz）；
#   4) fld/fsd 64 bit 往返（D 不装箱）、fmv.x.d ↔ fmv.d.x 逐位往返（NaN 载荷）；
#   5) S/D 混用的装箱口径：D 值被 S 指令读作非装箱 S → 规范 qNaN；
#      装箱 S 值被 D 指令读作 binary64 位型（0xFFFF_FFFF_3F80_0000 → qNaN）；
#   6) fflags：√2 的非精确位 NX（D 与 F 共用 fflags 提交路径）。
#
# 内存映射（与 verification/tb/harness/openpif_sim_main.cpp 一致）：
#   0x8000_0000  程序 / 数据 RAM（1 MiB）
#   0x80002000  signature 区（16 × 64 bit = 128 B）
#   0x80001000  tohost（写 1 = PASS）
#
# signature 期望（由 ISS 生成 expected.txt，逐字比对）：
#   w0  FS=Initial 执行 fmv.d.x 后的 mstatus（FS=Dirty、SD=1）
#   w1  FS=Off 时 fadd.d 的 mcause（2）
#   w2  上条的 mtval（0x0200_00D3 = fadd.d f1,f0,f0）
#   w3  fadd.d 1.5+2.25   = 3.75（0x400E_0000_0000_0000）
#   w4  fsub.d 5.0-1.5    = 3.5 （0x400C_0000_0000_0000）
#   w5  fmul.d 2.5*4.0    = 10.0（0x4024_0000_0000_0000）
#   w6  fmv.d.x → fmv.x.d 往返（NaN 载荷 0x7FF8_0000_0000_0001 逐位保留）
#   w7  fsqrt.d 2.0 = 0x3FF6_A09E_667F_3BCD
#   w8  fmadd.d 2*3+1     = 7.0 （0x401C_0000_0000_0000）
#   w9  fnmsub.d -(2*3)+1 = -5.0（0xC014_0000_0000_0000）
#   w10 fcvt.d.s(1.5f)    = 1.5d（0x3FF8_0000_0000_0000）
#   w11 (fcvt.w.d(2.9,rtz)=2)<<32 | fcvt.s.d(1.5d)=1.5f 位型（0x3FC0_0000）
#   w12 fcvt.d.w(-3)      = -3.0d（0xC008_0000_0000_0000）
#   w13 fld → fsd 往返（π = 0x4009_21FB_5444_2D18）
#   w14 (fadd.s 读 D 值 → 规范 qNaN 位型 0x7FC0_0000)<<32 |
#       fadd.d 读装箱 S 值的 qNaN 高 32 位（0x7FF8_0000）
#   w15 打包 (fclass<<24)|(cmp<<16)|(fflags<<8)|(FS<<4)|trap#
#       fclass(-inf)=1、cmp=(feq<<2)|(flt<<1)|fle=3、0/0 后 fflags=0x10(NV)、
#       FS=3、trap=1（仅 FS=Off 那一次；fdiv.d 与 fsub.d 等值自检不通过会再加 1）
#
# 编译 / 生成 hex 与 golden（需 RISC-V gcc + 本仓 ISS）：
#   cd verification/testcases/directed/m2_fp_d && ./build.sh
#
# @spec-ref: spec/ip/isa.md#2.1（浮点指令表，含 D）
# @spec-ref: spec/design/mas_backend.md#3（openpif_fpu）、#3.3（装箱）、#3.5（fflags）
# @spec-ref: spec/design/assumptions.md#A-17′（D 已实现）
#=============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0               # MODE=0（direct）
    li      s0, 0                   # 自检失败/陷阱计数

    # ---------------------------------------------------------------------
    # 1) FS=Off（复位值）：fadd.d 非法 → cause 2，mtval = 指令编码
    # ---------------------------------------------------------------------
    fadd.d  f1, f0, f0              # FS=00 → illegal（不写 f1、不改 fflags）
    csrr    s1, mcause
    csrr    s2, mtval

    # ---------------------------------------------------------------------
    # 2) FS=Initial → 一条 D 指令退休后 FS=Dirty、SD=1
    # ---------------------------------------------------------------------
    li      t0, 0x2000              # FS = 01
    csrs    mstatus, t0
    li      t0, 0
    fmv.d.x f0, t0                  # f0 = +0.0d（退休 → Dirty）
    csrr    s3, mstatus

    li      t0, 0x6000              # FS = 11
    csrs    mstatus, t0

    # ---------------------------------------------------------------------
    # 3) D 常数（全部经 FMV.D.X：同时覆盖「整型→FPR 原生 64 bit 写」）
    # ---------------------------------------------------------------------
    li      t0, 0x3FF8000000000000
    fmv.d.x f1, t0                  # 1.5
    li      t0, 0x4002000000000000
    fmv.d.x f2, t0                  # 2.25
    li      t0, 0x4014000000000000
    fmv.d.x f3, t0                  # 5.0
    li      t0, 0x4004000000000000
    fmv.d.x f5, t0                  # 2.5
    li      t0, 0x4010000000000000
    fmv.d.x f6, t0                  # 4.0
    li      t0, 0x401C000000000000
    fmv.d.x f7, t0                  # 7.0
    li      t0, 0x4000000000000000
    fmv.d.x f8, t0                  # 2.0
    li      t0, 0x4008000000000000
    fmv.d.x f9, t0                  # 3.0
    li      t0, 0x3FF0000000000000
    fmv.d.x f10, t0                 # 1.0

    # ---------------------------------------------------------------------
    # 4) 四则 + 开方 + 融合乘加
    # ---------------------------------------------------------------------
    fadd.d  f11, f1, f2             # 3.75
    fmv.x.d t1, f11
    sd      t1, 24(tp)              # w3

    fsub.d  f12, f3, f1             # 3.5
    fmv.x.d t1, f12
    sd      t1, 32(tp)              # w4

    fmul.d  f13, f5, f6             # 10.0
    fmv.x.d t1, f13
    sd      t1, 40(tp)              # w5

    # w6：FMV.D.X → FMV.X.D 逐位往返（NaN 载荷必须保留）
    li      t0, 0x7FF8000000000001
    fmv.d.x f24, t0
    fmv.x.d t1, f24
    sd      t1, 48(tp)              # w6

    # w7：√2（非精确 → NX；同时自检 fflags）
    fsqrt.d f15, f8
    fmv.x.d t1, f15
    sd      t1, 56(tp)              # w7
    csrr    t2, fflags
    li      t3, 0x1                 # 只应有 NX
    beq     t2, t3, 1f
    addi    s0, s0, 1
1:

    # w8/w9：FMA（单次舍入）
    fmadd.d f16, f8, f9, f10        # 2*3+1 = 7.0
    fmv.x.d t1, f16
    sd      t1, 64(tp)              # w8

    fnmsub.d f17, f8, f9, f10       # -(2*3)+1 = -5.0
    fmv.x.d t1, f17
    sd      t1, 72(tp)              # w9

    # w4 与 fdiv.d(7/2) 应逐位相等：不相等则 s0 自增（w15 可见）
    fdiv.d  f14, f7, f8             # 3.5
    fmv.x.d t1, f14
    fmv.x.d t2, f12
    beq     t1, t2, 2f
    addi    s0, s0, 1
2:

    # ---------------------------------------------------------------------
    # 5) FCVT：S→D、D→S、W→D、D→W
    # ---------------------------------------------------------------------
    li      t0, 0x3FC00000          # 1.5f
    fmv.w.x f18, t0                 # 装箱写入
    fcvt.d.s f19, f18               # 1.5d（宽化精确）
    fmv.x.d t1, f19
    sd      t1, 80(tp)              # w10

    fcvt.s.d f20, f19               # 1.5d → 1.5f（装箱）
    fmv.x.w t1, f20                 # 低 32 位 = 0x3FC00000
    li      t0, 0x4007333333333333  # 2.9d
    fmv.d.x f21, t0
    fcvt.w.d t2, f21, rtz           # 2（NX，累计到 fflags）
    slli    t2, t2, 32
    or      t1, t1, t2
    sd      t1, 88(tp)              # w11

    li      t0, -3
    fcvt.d.w f22, t0                # -3.0d
    fmv.x.d t1, f22
    sd      t1, 96(tp)              # w12

    # ---------------------------------------------------------------------
    # 6) FLD/FSD 64 bit 往返（D 不装箱）+ 4 条压缩浮点访存（A-17b）
    #    压缩 FP 访存的 rd'/rs1'/rs2' 只能落在 x8..x15 / f8..f15，因此用
    #    a0(x10)/a1(x11)/a2(x12) 作基址、fa2(f12)/fa3(f13) 作数据寄存器
    #    （这三个 FPR 在本用例后续不再使用）。.2byte 直接给已验证的 16 bit
    #    编码（-march 不含 c，避免改变整体指令选择）：
    #      0x2510 = c.fld   fa2, 8(a0)     uimm[7:6]=h[6:5]、uimm[5:3]=h[12:10]
    #      0xA610 = c.fsd   fa2, 8(a2)     （数据寄存器在 rs2' 槽位 h[4:2]）
    #      0x26A2 = c.fldsp fa3, 8(sp)     uimm[5]=h[12]、uimm[4:3]=h[6:5]、
    #                                      uimm[8:6]=h[4:2]
    #      0xA436 = c.fsdsp fa3, 8(sp)     uimm[5:3]=h[12:10]、uimm[8:6]=h[9:7]
    #    w13 取压缩链路的最终写回值（任一环出错都会体现在 signature 上）。
    # ---------------------------------------------------------------------
    la      a0, ddata
    la      a1, dscratch
    fld     f23, 0(a0)              # π（0x400921FB54442D18）
    fsd     f23, 0(a1)              # 普通 64 bit 通路（dscratch+0）
    # 本用例是裸机 _start（无 crt0，sp 复位后未定义），C.FLDSP/C.FSDSP 必须
    # 有合法的 sp：临时指向 RAM 高段（1 MiB 模型的 512 KiB 处，未被镜像占用）。
    li      sp, 0x80080000
    addi    sp, sp, -16
    addi    a2, sp, 0
    .2byte  0x2510                  # c.fld   fa2, 8(a0)   ← ddata+8 的 π 副本
    .2byte  0xA610                  # c.fsd   fa2, 8(a2)   → sp+8
    .2byte  0x26A2                  # c.fldsp fa3, 8(sp)   ← fa3 = π
    .2byte  0xA436                  # c.fsdsp fa3, 8(sp)   → sp+8
    ld      t1, 8(sp)               # 压缩链路写回值
    addi    sp, sp, 16
    sd      t1, 104(tp)             # w13（必须仍为 π）

    # ---------------------------------------------------------------------
    # 7) S/D 混用的装箱口径
    #    (a) S 指令读 D 值：高 32 位不是全 1 → 该操作数按规范 qNaN（不置 NV）
    #    (b) D 指令读装箱 S 值：0xFFFF_FFFF_3F80_0000 按 binary64 位型解释
    #        → 指数字段全 1、尾数非零 → qNaN；两 qNaN 相加 → 规范 qNaN
    # ---------------------------------------------------------------------
    fadd.s  f27, f19, f19           # f19 = 1.5d，非装箱 S
    fmv.x.w t1, f27                 # 0x000000007FC00000（规范 qNaN）
    slli    t1, t1, 32

    fadd.d  f29, f18, f18           # f18 = 装箱 1.5f
    fmv.x.d t2, f29                 # 0x7FF8000000000000 → 取高 32 位
    srli    t2, t2, 32              # 0x7FF80000
    or      t1, t1, t2
    sd      t1, 112(tp)             # w14

    # ---------------------------------------------------------------------
    # 8) 比较 / 分类 / 标志 / FS / 陷阱数 汇总
    # ---------------------------------------------------------------------
    feq.d   a4, f10, f8             # 0
    flt.d   a5, f10, f8             # 1
    fle.d   a6, f10, f8             # 1
    slli    a4, a4, 2
    slli    a5, a5, 1
    or      a4, a4, a5
    or      a4, a4, a6              # cmp = 0b011 = 3

    li      t0, 0xFFF0000000000000
    fmv.d.x f25, t0                 # -inf
    fclass.d a3, f25                # bit0 = 1

    csrw    fflags, zero            # 清零后只累积 0/0 的 NV
    fdiv.d  f26, f0, f0             # 0/0 → qNaN + NV
    csrr    a6, fflags              # 0x10

    csrr    a7, mstatus
    srli    a7, a7, 13
    andi    a7, a7, 3               # FS（应为 3）

    slli    a3, a3, 24              # (fclass << 24)
    slli    a4, a4, 16              # (cmp << 16)
    or      a3, a3, a4
    slli    a6, a6, 8               # (fflags << 8)
    or      a3, a3, a6
    slli    a7, a7, 4               # (FS << 4)
    or      a3, a3, a7
    or      a3, a3, s0              # | 陷阱/自检计数
    sd      a3, 120(tp)             # w15

    # ---------------------------------------------------------------------
    # 9) w0..w2（依赖 trap 现场）
    # ---------------------------------------------------------------------
    sd      s3, 0(tp)               # w0 = mstatus
    sd      s1, 8(tp)               # w1 = mcause
    sd      s2, 16(tp)              # w2 = mtval

    # ---- 完成：tohost ← 1 ----
    li      t0, TOHOST
    li      t1, 1
    sd      t1, 0(t0)
3:  j       3b

# ---------------------------------------------------------------------------
# M 态 trap handler（direct）：记录现场、跳过故障指令、计数后返回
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
# 数据：D 常数与可写 scratch
#=============================================================================
    .section .data
    .align  4                       # 16 B 对齐：ddata+8 的地址 ≡ 8 (mod 16)
ddata:
    .dword  0x400921FB54442D18      # π（binary64）
    .dword  0x400921FB54442D18      # π 副本（C.FLD 的非零 uimm=8 读出）
dscratch:                           # 16 B 对齐：dscratch+8 供 C.FSDSP 写
    .dword  0x0000000000000000
    .dword  0x0000000000000000
