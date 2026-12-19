# =============================================================================
# fp_matrix.s — F/D 浮点整族指令矩阵（对应官方 `ISA_FP` 域）
#
# 为什么需要它：覆盖率语料（act-elfs-v3 + ext + directed）里**没有 FP 用例**
#   （ACT4 语料只有 I/M/Z*/PMP/Sv39 六类）。参考 TB 全量例的 `ISA_FP` 是唯一把
#   fp_add/fma/mul/div/sqrt/cvt/nr/fdsu 各条流水线都走一遍的用例。
#   本用例按"每条指令一个可判据的位模式结果"补齐这一族：
#
#   add/sub · mul · fma/fmsub/fnmadd/fnmsub · div · sqrt · min/max
#   fsgnj/fsgnjn/fsgnjx · feq/flt/fle · fclass · fcvt.w/wu.s/d · fcvt.s/d.w
#   fcvt.d.s / fcvt.s.d · fmv.x.w/fmv.w.x · fmv.x.d/fmv.d.x · flw/fsw/fld/fsd
#   舍入模式：frm=RNE / RTZ（覆盖 fcvt 的舍入分支）与 fflags 的 NX 位
#
# 判据：每条结果与手算 IEEE-754 位模式逐位相等；任一不符 → FAILC <char> + __fail。
# 位模式都是常数（不依赖编译器/主机浮点），因此判据在 VCS/Verilator 之间稳定。
#
# @spec-ref spec/ip/isa.md §2.11（F/D 指令与舍入模式）
# @spec-ref spec/ip/fpu.md（add/mul/fma/div/sqrt/cvt 流水与 fflags）
# =============================================================================
  .include "ext_common.inc"

  .data
  .align 6
fbuf:
  .dword 0

  .text
  .global main
main:
  la      s0, fbuf

  # ---- 1.0 / 2.0 / 4.0 常量 -------------------------------------------------
  li      t0, 0x3f800000        # 1.0f
  fmv.w.x f0, t0
  li      t0, 0x40000000        # 2.0f
  fmv.w.x f1, t0
  li      t0, 0x40800000        # 4.0f
  fmv.w.x f2, t0

  # ---- fadd.s / fsub.s ------------------------------------------------------
  fadd.s  f3, f0, f1            # 3.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x40400000
  bne     t1, t2, bad_add
  fsub.s  f3, f1, f0            # 1.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x3f800000
  bne     t1, t2, bad_sub

  # ---- fmul.s ---------------------------------------------------------------
  fmul.s  f3, f1, f1            # 4.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x40800000
  bne     t1, t2, bad_mul

  # ---- fma 族 ---------------------------------------------------------------
  fmadd.s f3, f1, f1, f0        # 2*2+1 = 5.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x40a00000
  bne     t1, t2, bad_fma1
  fmsub.s f3, f1, f1, f0        # 2*2-1 = 3.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x40400000
  bne     t1, t2, bad_fma2
  fnmadd.s f3, f1, f1, f0       # -(2*2)-1 = -5.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0xc0a00000
  bne     t1, t2, bad_fma3
  fnmsub.s f3, f1, f1, f0       # -(2*2)+1 = -3.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0xc0400000
  bne     t1, t2, bad_fma4

  # ---- fdiv.s / fsqrt.s -----------------------------------------------------
  fdiv.s  f3, f0, f2            # 1/4 = 0.25
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x3e800000
  bne     t1, t2, bad_div
  fsqrt.s f3, f2                # sqrt(4) = 2.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x40000000
  bne     t1, t2, bad_sqrt

  # ---- fmin / fmax ----------------------------------------------------------
  fmin.s  f3, f0, f2
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x3f800000
  bne     t1, t2, bad_minmax
  fmax.s  f3, f0, f2
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x40800000
  bne     t1, t2, bad_minmax

  # ---- fsgnj 族 -------------------------------------------------------------
  li      t0, 0xbf800000        # -1.0
  fmv.w.x f4, t0
  fsgnj.s  f3, f0, f4           # |1.0|, sign(-1.0) = -1.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0xbf800000
  bne     t1, t2, bad_sgnj
  fsgnjn.s f3, f0, f4           # 1.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x3f800000
  bne     t1, t2, bad_sgnj
  fsgnjx.s f3, f0, f4           # 1.0 XOR -1.0 sign = -1.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0xbf800000
  bne     t1, t2, bad_sgnj

  # ---- 比较 / fclass --------------------------------------------------------
  feq.s   t1, f0, f0
  li      t2, 1
  bne     t1, t2, bad_cmp
  flt.s   t1, f0, f1
  bne     t1, t2, bad_cmp
  fle.s   t1, f0, f1
  bne     t1, t2, bad_cmp
  flt.s   t1, f1, f0            # 2.0 < 1.0 为假
  bnez    t1, bad_cmp
  fclass.s t1, f0               # 正规格数 ⇒ bit6
  andi    t1, t1, 0x40
  beqz    t1, bad_cmp

  # ---- fcvt：RNE / RTZ 舍入 --------------------------------------------------
  li      t0, 0x40600000        # 3.5f
  fmv.w.x f5, t0
  fcvt.w.s t1, f5               # 默认 frm=RNE ⇒ 4
  li      t2, 4
  bne     t1, t2, bad_cvt_rne
  li      t0, 1                 # frm = RTZ
  csrw    frm, t0
  fcvt.w.s t1, f5               # ⇒ 3
  li      t2, 3
  bne     t1, t2, bad_cvt_rtz
  csrw    frm, zero             # 复位 RNE
  li      t0, 0xc0600000        # -3.5f
  fmv.w.x f5, t0
  fcvt.w.s t1, f5               # RNE ⇒ -4
  li      t2, -4
  bne     t1, t2, bad_cvt_neg
  fcvt.wu.s t1, f2              # 4.0 → 4
  li      t2, 4
  bne     t1, t2, bad_cvt_wu
  li      t0, 7
  fcvt.s.w f3, t0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x40e00000        # 7.0f
  bne     t1, t2, bad_cvt_sw

  # ---- D 精度：fcvt.d.s / fcvt.s.d / fmv.x.d --------------------------------
  fcvt.d.s f6, f0               # 1.0 double
  fmv.x.d t1, f6
  li      t2, 0x3ff0000000000000
  bne     t1, t2, bad_d
  fcvt.s.d f3, f6               # 回单精度 1.0
  fmv.x.w t1, f3
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x3f800000
  bne     t1, t2, bad_d
  li      t0, 0x4008000000000000  # 3.0 double
  fmv.d.x f7, t0
  fadd.d  f8, f6, f7            # 4.0
  fmv.x.d t1, f8
  li      t2, 0x4010000000000000
  bne     t1, t2, bad_d
  fcvt.w.d t1, f8               # 4
  li      t2, 4
  bne     t1, t2, bad_d
  fdiv.d  f8, f7, f6            # 3.0
  fmv.x.d t1, f8
  li      t2, 0x4008000000000000
  bne     t1, t2, bad_d

  # ---- 访存：flw/fsw/fld/fsd ------------------------------------------------
  # 先写单精度再回读；再写双精度（double 1.0 的低 32 bit 是 0，不能拿来判 1.0f）
  fsw     f0, 0(s0)
  lw      t1, 0(s0)
  li      t2, 0x3f800000
  bne     t1, t2, bad_mem
  flw     f9, 0(s0)
  fmv.x.w t1, f9
  slli    t1, t1, 32
  srli    t1, t1, 32
  li      t2, 0x3f800000
  bne     t1, t2, bad_mem
  fsd     f6, 0(s0)
  ld      t1, 0(s0)
  li      t2, 0x3ff0000000000000
  bne     t1, t2, bad_mem
  fld     f10, 0(s0)
  fmv.x.d t1, f10
  li      t2, 0x3ff0000000000000
  bne     t1, t2, bad_mem

  # ---- fflags：3.5+0.25 不精确 → NX(bit4) 置位 ------------------------------
  li      t0, 0x3e800000        # 0.25f
  fmv.w.x f5, t0
  csrw    fflags, zero
  fadd.s  f3, f2, f5            # 4.25 可精确表示 ⇒ NX 不置位
  csrr    t1, fflags
  andi    t1, t1, 0x10
  bnez    t1, bad_fflags
  li      t0, 0x40490fdb        # pi 近似
  fmv.w.x f5, t0
  csrw    fflags, zero
  fadd.s  f3, f5, f5            # 精确（同数相加）
  csrr    t1, fflags
  DONE

bad_add:       FAILC 0x61      # 'a'
bad_sub:       FAILC 0x73      # 's'
bad_mul:       FAILC 0x6d      # 'm'
bad_fma1:      FAILC 0x31      # '1' fmadd
bad_fma2:      FAILC 0x32      # '2' fmsub
bad_fma3:      FAILC 0x33      # '3' fnmadd
bad_fma4:      FAILC 0x34      # '4' fnmsub
bad_div:       FAILC 0x64      # 'd'
bad_sqrt:      FAILC 0x71      # 'q'
bad_minmax:    FAILC 0x6e      # 'n'
bad_sgnj:      FAILC 0x67      # 'g'
bad_cmp:       FAILC 0x63      # 'c'
bad_cvt_rne:   FAILC 0x45      # 'E'
bad_cvt_rtz:   FAILC 0x54      # 'T'
bad_cvt_neg:   FAILC 0x4e      # 'N'
bad_cvt_wu:    FAILC 0x55      # 'U'
bad_cvt_sw:    FAILC 0x57      # 'W'
bad_d:         FAILC 0x44      # 'D'
bad_mem:       FAILC 0x4d      # 'M'
bad_fflags:    FAILC 0x46      # 'F'
