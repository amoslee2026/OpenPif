# =============================================================================
# m3_fp_cov.S —— openpif_fpu 覆盖补齐（VCS URG line 口径）定向用例
#
# 目标：把 `rtl/fpu/openpif_fpu.sv` 在 D-24 口径下**可达但未测**的行打满。清单来自
# `logs/cov/vcs/uncovered.tsv`（快照 6e33e6f4421174d7，行号对 fpu 文件未漂移）：
#
#   行      机制                                          本用例的触发点
#   328-330 FDSU 收到非法 uop（保留 rm）→ 直接产异常结果   A 组：fdiv.s/fsqrt.s 的 rm=101/110
#   332-333 SQRT 被接收（FDS 进入 DSU_SQRT）               B 组：fsqrt.s
#   338     SQRT 迭代计数递减                             B 组：同上（8 拍）
#   631     FCVT.H.S 的 sh==0 档 —— **构造不可达**（sh 恒 ≥ 13，见 README §1 / W-FPU-2）
#   660     FCVT.H.S 溢出的 RDN 档（正数 → 最大有限值）    H 组：fcvt.h.s(1e30, rdn)
#   758-759 FSGNJ.H / N / X                              C 组
#   775     FMIN/FMAX 的 sNaN → NV                        D 组
#   808     FEQ 的 sNaN → NV                              E 组
#   810     FLT/FLE 的任一 NaN → NV                       E 组
#   842-847 FCVT.L/LU.S（wide 有/无符号 + 范围检查）      F 组
#   850-851 FCVT.WU.S（32 bit 无符号档）                  F 组
#   862-863 FCVT.H.W / FCVT.H.WU（I2F 半精度通路）        G 组
#   935-936 FMUL.H                                        B 组
#   944-945 FMADD.H                                       B 组
#   973-974 FDIV.H                                        B 组
#   981-982 FSQRT.H                                       B 组
#
# 不在本用例内的两行见 README §3：153（`fpu_port_ok` 的 default，端口实参恒为
# 局部常量 0/1/2）与 881+885-892（FLI/FROUND，ISS 无 Zfa 执行器 → golden 改由
# `m3_fp_zfa` 按 spike 表手工推导）。
#
# signature（32×32 bit，tp = 0x80002000，`sw` 逐字写）：
#   w0  陷阱次数（A 组两条保留 rm）        w1  最后一次 mcause（2）
#   w2  最后一次 mtval                     w3  fsqrt.s(4.0) = 2.0
#   w4  fsqrt.h(4.0h) = 2.0h               w5  fdiv.h(3.0h/2.0h) = 1.5h
#   w6  fmul.h(2.0h*2.0h) = 4.0h           w7  fmadd.h(2*3+2) = 8.0h
#   w8  fsgnj.h(2.0h, -2.0h) = -2.0h       w9  fsgnjn.h = 2.0h
#   w10 fsgnjx.h = -2.0h                   w11 fmin.s(sNaN, 1.0) = 1.0
#   w12 fmax.s(sNaN, 2.0) = 2.0            w13 D 组后的 fflags（NV）
#   w14 feq.s(sNaN, sNaN) = 0              w15 E1 组后的 fflags（NV）
#   w16 flt.s(qNaN, 1.0) = 0               w17 fle.s(1.0, qNaN) = 0
#   w18 E2 组后的 fflags（NV）             w19:20 fcvt.l.s(-1.1, rtz) = -1（64 bit）
#   w21 fcvt.lu.s(1.1, rtz) = 1            w22 fcvt.wu.s(1.1, rtz) = 1
#   w23 fcvt.h.w(3) = 3.0h                 w24 fcvt.h.wu(300) = 300.0h
#   w25 fcvt.h.s(0.75, rne) = 0.75h        w26 fcvt.h.s(1e30, rdn) = 0x7BFF（最大有限）
#                                     （w25 只校验常规舍入路径；sh==0 档是死分支，见 W-FPU-2）
#   w27 结尾的 fflags                      w28..w31 恒 0（占位，保持 signature 定长）
#
# 编译 / 生成 golden（ISS）：
#   cd verification/testcases/directed/m3_fp_cov && ./build.sh
#
# @spec-ref RISC-V Unprivileged ISA F §11、Zfh 1.0 §"Half-Precision Floating-Point"
# @spec-ref spec/ip/isa.md §2.1（浮点指令表）
# @spec-ref spec/ip/csr.md §2.1（fcsr/fflags）、§3.2（mstatus.FS）
# @spec-ref spec/ip/exceptions.md §1.3（cause 2：非法指令，保留 rm）
# @spec-ref spec/design/mas_backend.md §3（openpif_fpu）、§3.5（fflags 累积）
# =============================================================================

    .equ SIG_BASE, 0x80002000
    .equ TOHOST,   0x80001000

    .section .text
    .globl _start

_start:
    li      tp, SIG_BASE
    la      t0, m_trap
    csrw    mtvec, t0               # MODE=0（direct）
    li      s11, 0                  # 陷阱计数

    li      t0, 0x6000
    csrs    mstatus, t0             # mstatus.FS = Dirty（浮点指令全合法）

    # ---- 单精度常数 ----
    li      t0, 0x40800000
    fmv.w.x f1, t0                  # 4.0
    li      t0, 0x3F800000
    fmv.w.x f2, t0                  # 1.0
    li      t0, 0x40000000
    fmv.w.x f3, t0                  # 2.0
    li      t0, 0xBF8CCCCD
    fmv.w.x f4, t0                  # -1.1
    li      t0, 0x3F8CCCCD
    fmv.w.x f5, t0                  # 1.1
    li      t0, 0x3F400000
    fmv.w.x f6, t0                  # 0.75
    li      t0, 0x7149F2CA
    fmv.w.x f7, t0                  # 1e30
    la      a0, w_snan
    flw     f8, 0(a0)               # signaling NaN（0x7F80_0001）
    la      a0, w_qnan
    flw     f9, 0(a0)               # quiet NaN（0x7FC0_0000）

    # ---- 半精度常数（flh 按 NaN-box 装箱） ----
    la      a0, h_two
    flh     f10, 0(a0)              # 2.0h
    flh     f11, 2(a0)              # 3.0h
    flh     f12, 4(a0)              # 4.0h
    flh     f13, 6(a0)              # -2.0h

    # ---------------------------------------------------------------------
    # A) FDSU 的非法 uop 通路（328-330）：保留舍入模式 101/110
    #    由 FPU 前端（fpu_front）判 exc，FDSU 收到后不占多周期资源，
    #    直接把 dsu_exc_res 放到写回口；core 侧 mepc+4 后继续。
    # ---------------------------------------------------------------------
    csrw    fflags, zero
    .word   0x1a3150d3              # fdiv.s f1, f2, f3, rm=101（保留）
    .word   0x580160d3              # fsqrt.s f1, f2, rm=110（保留）

    # ---------------------------------------------------------------------
    # B) FDSU / FMAU 的执行体
    # ---------------------------------------------------------------------
    fsqrt.s f14, f1                 # 2.0
    fsqrt.h f15, f12                # 2.0h
    fdiv.h  f16, f11, f10           # 3.0h / 2.0h = 1.5h
    fmul.h  f17, f10, f10           # 2.0h * 2.0h = 4.0h
    fmadd.h f18, f10, f11, f10      # 2.0h * 3.0h + 2.0h = 8.0h

    # ---------------------------------------------------------------------
    # C) FSGNJ.H / .N / .X（758-759）
    # ---------------------------------------------------------------------
    fsgnj.h  f19, f10, f13          # sign(b) → -2.0h
    fsgnjn.h f20, f10, f13          # ~sign(b) → 2.0h
    fsgnjx.h f21, f10, f13          # sign(a)^sign(b) → -2.0h

    # ---------------------------------------------------------------------
    # D) FMIN/FMAX 的 sNaN → NV（775）。minimumNumber 语义：另一方返回
    # ---------------------------------------------------------------------
    csrw    fflags, zero
    fmin.s  f22, f8, f2             # sNaN vs 1.0 → 1.0
    fmax.s  f23, f8, f3             # sNaN vs 2.0 → 2.0
    csrr    s1, fflags

    # ---------------------------------------------------------------------
    # E) 比较的 NV 规则（808 / 810）
    #    E1：FEQ 只有 sNaN 置 NV
    #    E2：FLT/FLE 任一 NaN（quiet 或 signaling）置 NV
    # ---------------------------------------------------------------------
    csrw    fflags, zero
    feq.s   a4, f8, f8              # 0
    csrr    s2, fflags

    csrw    fflags, zero
    flt.s   a5, f9, f2              # 0
    fle.s   a6, f2, f9              # 0
    csrr    s3, fflags

    # ---------------------------------------------------------------------
    # F) 浮点 → 整型的四条通道（842-851）
    # ---------------------------------------------------------------------
    fcvt.l.s  t4, f4, rtz           # -1.1 → -1（wide 有符号，847）
    fcvt.lu.s t5, f5, rtz           # 1.1  → 1（wide 无符号，842-843）
    fcvt.wu.s t6, f5, rtz           # 1.1  → 1（32 bit 无符号，850-851）

    # ---------------------------------------------------------------------
    # G) 整型 → 半精度（862-863）
    # ---------------------------------------------------------------------
    li      t0, 3
    fcvt.h.w  f24, t0               # 3.0h
    li      t0, 300
    fcvt.h.wu f25, t0               # 300.0h

    # ---------------------------------------------------------------------
    # H) 单精度 → 半精度（660；631 是死分支）
    # ---------------------------------------------------------------------
    fcvt.h.s f26, f6, rne           # 0.75 → 0.75h（S2H 常规档：eh=-1 → sh=13）
    fcvt.h.s f27, f7, rdn           # 1e30 → 溢出，RDN 取正数侧最大有限值
    csrr    s4, fflags

    # ---------------------------------------------------------------------
    # signature
    # ---------------------------------------------------------------------
    sw      s11, 0(tp)              # w0 陷阱次数
    sw      s7, 4(tp)               # w1 最后一次 mcause
    sw      s6, 8(tp)               # w2 最后一次 mtval

    fmv.x.w t2, f14
    sw      t2, 12(tp)              # w3
    fmv.x.h t2, f15
    slli    t2, t2, 48
    srli    t2, t2, 48              # 半精度结果零扩展（fmv.x.h 是符号扩展）
    sw      t2, 16(tp)              # w4
    fmv.x.h t2, f16
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 20(tp)              # w5
    fmv.x.h t2, f17
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 24(tp)              # w6
    fmv.x.h t2, f18
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 28(tp)              # w7
    fmv.x.h t2, f19
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 32(tp)              # w8
    fmv.x.h t2, f20
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 36(tp)              # w9
    fmv.x.h t2, f21
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 40(tp)              # w10
    fmv.x.w t2, f22
    sw      t2, 44(tp)              # w11
    fmv.x.w t2, f23
    sw      t2, 48(tp)              # w12
    sw      s1, 52(tp)              # w13
    sw      a4, 56(tp)              # w14
    sw      s2, 60(tp)              # w15
    sw      a5, 64(tp)              # w16
    sw      a6, 68(tp)              # w17
    sw      s3, 72(tp)              # w18
    sw      t4, 76(tp)              # w19 = fcvt.l.s 低 32
    srli    t3, t4, 32
    sw      t3, 80(tp)              # w20 = fcvt.l.s 高 32
    sw      t5, 84(tp)              # w21
    sw      t6, 88(tp)              # w22
    fmv.x.h t2, f24
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 92(tp)              # w23
    fmv.x.h t2, f25
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 96(tp)              # w24
    fmv.x.h t2, f26
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 100(tp)             # w25
    fmv.x.h t2, f27
    slli    t2, t2, 48
    srli    t2, t2, 48
    sw      t2, 104(tp)             # w26
    sw      s4, 108(tp)             # w27
    sw      zero, 112(tp)           # w28..w31 占位（保持 128 B signature 定长）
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
w_qnan:
    .word   0x7FC00000              # canonical quiet NaN
    .align  1
h_two:
    .hword  0x4000                  # 2.0h
h_three:
    .hword  0x4200                  # 3.0h
h_four:
    .hword  0x4400                  # 4.0h
h_neg2:
    .hword  0xC000                  # -2.0h
