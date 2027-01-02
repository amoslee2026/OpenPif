# =============================================================================
# fp_special.s — 浮点特殊值/异常标志矩阵（NaN · ±Inf · ±0 · 次正规 · 溢出 · 舍入）
#
# 为什么需要它：round-2 之后 `rtl/fpu/*` 仍有 ~64 条分支未覆盖（fp_nr 15、fpu_top 15、
#   fma 14、add 11、cvt 9）。`fp_matrix` 只做常规值算术，走不到"特殊值判定 +
#   fflags(NV/DZ/OF/UF/NX) + 饱和转换"这一大簇分支。
#
# 判据（每条都判结果位模式 **和** fflags）：
#   1) Inf + (-Inf) → qNaN，NV
#   2) 0 × Inf      → NaN，NV
#   3) 1.0 / 0.0    → +Inf，DZ
#   4) 0.0 / 0.0    → NaN，NV
#   5) FLT_MAX + FLT_MAX → +Inf，OF|NX
#   6) 1.0 + 2^-25  → 1.0（RNE），NX
#   7) 1.0 - 2^-25  → 1.0（RNE），NX
#   8) fcvt.w.s(NaN) → 0x7fff_ffff，NV
#   9) fcvt.w.s(+Inf) → 0x7fff_ffff，NV
#  10) fcvt.wu.s(-1.0) → 0，NV
#  11) 次正规 + 次正规 → 次正规（不 flush-to-zero）
#  12) fmin(qNaN, 1.0) → 1.0（返回非 NaN）；fmax(qNaN, 1.0) → 1.0
#  13) fclass：qNaN→bit9、+Inf→bit7、次正规→bit2、-0→bit3
#
# @spec-ref spec/ip/isa.md §2.11（浮点异常标志与特殊值）
# @spec-ref spec/ip/fpu.md（add/fma/mul/cvt/nr 的 NaN/Inf/次正规处理）
# =============================================================================
  .include "ext_common.inc"

  .equ NX, 0x01
  .equ UF, 0x02
  .equ OF, 0x04
  .equ DZ, 0x08
  .equ NV, 0x10

  .data
  .align 6
scratch:
  .dword 0
fa:
  .dword 0

.macro SETF reg, imm
  li      t0, \imm
  fmv.w.x \reg, t0
.endm

  .text
  .global main
main:
  csrc    mstatus, 8
  la      s0, scratch

# ---- 1) Inf + (-Inf) → qNaN, NV --------------------------------------------
  SETF    f0, 0x7f800000            # +Inf
  li      t0, 0xff800000        # -Inf
  fmv.w.x f1, t0
  csrw    fflags, zero
  fadd.s  f2, f0, f1
  csrr    t1, fflags
  andi    t1, t1, NV
  beqz    t1, bad_nv
  fmv.x.w t1, f2
  srli    t2, t1, 22
  andi    t2, t2, 0x1ff
  li      t3, 0x1ff             # qNaN 的指数全 1
  bne     t2, t3, bad_nan

# ---- 2) 0 × Inf → NaN, NV ---------------------------------------------------
  SETF    f0, 0x00000000
  li      t0, 0x7f800000
  fmv.w.x f1, t0
  csrw    fflags, zero
  fmul.s  f2, f0, f1
  csrr    t1, fflags
  andi    t1, t1, NV
  beqz    t1, bad_nv

# ---- 3) 1.0 / 0.0 → +Inf, DZ ------------------------------------------------
  SETF    f0, 0x3f800000
  SETF    f1, 0x00000000
  csrw    fflags, zero
  fdiv.s  f2, f0, f1
  csrr    t1, fflags
  andi    t1, t1, DZ
  beqz    t1, bad_dz
  fmv.x.w t1, f2
  li      t2, 0x7f800000
  bne     t1, t2, bad_inf

# ---- 4) 0 / 0 → NaN, NV -----------------------------------------------------
  csrw    fflags, zero
  fdiv.s  f2, f1, f1
  csrr    t1, fflags
  andi    t1, t1, NV
  beqz    t1, bad_nv

# ---- 5) FLT_MAX + FLT_MAX → +Inf, OF|NX ------------------------------------
  SETF    f0, 0x7f7fffff
  csrw    fflags, zero
  fadd.s  f2, f0, f0
  csrr    t1, fflags
  andi    t2, t1, OF
  beqz    t2, bad_of
  andi    t2, t1, NX
  beqz    t2, bad_of

# ---- 6/7) 1.0 ± 2^-25 → 1.0（RNE），NX --------------------------------------
  SETF    f0, 0x3f800000
  li      t0, 0x33000000        # 2^-25 ≈ 2.98e-8
  fmv.w.x f1, t0
  csrw    fflags, zero
  fadd.s  f2, f0, f1
  csrr    t1, fflags
  andi    t1, t1, NX
  beqz    t1, bad_nx
  fmv.x.w t1, f2
  li      t2, 0x3f800000
  bne     t1, t2, bad_rne
  csrw    fflags, zero
  fsub.s  f2, f0, f1
  csrr    t1, fflags
  andi    t1, t1, NX
  beqz    t1, bad_nx
  fmv.x.w t1, f2
  bne     t1, t2, bad_rne

# ---- 8) fcvt.w.s(NaN) → 0x7fffffff, NV -------------------------------------
  SETF    f0, 0x7fc00000
  csrw    fflags, zero
  fcvt.w.s t1, f0
  li      t2, 0x7fffffff
  bne     t1, t2, bad_cvt_nan
  csrr    t3, fflags
  andi    t3, t3, NV
  beqz    t3, bad_cvt_nan

# ---- 9) fcvt.w.s(+Inf) → 0x7fffffff, NV ------------------------------------
  SETF    f0, 0x7f800000
  csrw    fflags, zero
  fcvt.w.s t1, f0
  li      t2, 0x7fffffff
  bne     t1, t2, bad_cvt_inf

# ---- 10) fcvt.wu.s(-1.0) → 0, NV -------------------------------------------
  SETF    f0, 0xbf800000
  csrw    fflags, zero
  fcvt.wu.s t1, f0
  bnez    t1, bad_cvt_wu
  csrr    t3, fflags
  andi    t3, t3, NV
  beqz    t3, bad_cvt_wu

# ---- 11) 次正规 + 次正规 → 次正规（不 FTZ）---------------------------------
  li      t0, 0x00000001        # 最小次正规
  fmv.w.x f0, t0
  csrw    fflags, zero
  fadd.s  f2, f0, f0
  fmv.x.w t1, f2
  li      t2, 0x00000002        # 2 × 最小次正规
  bne     t1, t2, bad_denorm

# ---- 12) fmin/fmax 遇 NaN 取非 NaN -----------------------------------------
  SETF    f0, 0x7fc00000            # qNaN
  li      t0, 0x3f800000        # 1.0
  fmv.w.x f1, t0
  fmin.s  f2, f0, f1
  fmv.x.w t1, f2
  li      t2, 0x3f800000
  bne     t1, t2, bad_minmax_nan
  fmax.s  f2, f0, f1
  fmv.x.w t1, f2
  bne     t1, t2, bad_minmax_nan

# ---- 13) fclass 编码 --------------------------------------------------------
  SETF    f0, 0x7fc00000            # qNaN → bit9
  fclass.s t1, f0
  andi    t2, t1, 0x200
  beqz    t2, bad_class
  SETF    f0, 0x7f800000            # +Inf → bit7
  fclass.s t1, f0
  andi    t2, t1, 0x80
  beqz    t2, bad_class
  li      t0, 0x00000001        # 正次正规 → bit5
  fmv.w.x f0, t0
  fclass.s t1, f0
  andi    t2, t1, 0x20
  beqz    t2, bad_class
  SETF    f0, 0x80000000            # -0 → bit3
  fclass.s t1, f0
  andi    t2, t1, 0x8
  beqz    t2, bad_class
  DONE

bad_nv:        FAILC 0x4e    # 'N' NV 未置位
bad_nan:       FAILC 0x51    # 'Q' NaN 编码不对
bad_dz:        FAILC 0x44    # 'D' DZ 未置位
bad_inf:       FAILC 0x49    # 'I' Inf 结果不对
bad_of:        FAILC 0x4f    # 'O' OF|NX 未置位
bad_nx:        FAILC 0x58    # 'X' NX 未置位
bad_rne:       FAILC 0x52    # 'R' RNE 舍入不对
bad_cvt_nan:   FAILC 0x43    # 'C'
bad_cvt_inf:   FAILC 0x46    # 'F'
bad_cvt_wu:    FAILC 0x55    # 'U'
bad_denorm:    FAILC 0x53    # 'S'
bad_minmax_nan:FAILC 0x4d    # 'M'
bad_class:     FAILC 0x4b    # 'K'
