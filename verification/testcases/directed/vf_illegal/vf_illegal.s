# =============================================================================
# vf_illegal.s — 向量浮点（OPFVV/OPFVF）**未实现即非法**的核级定向用例
#
# 为什么需要它：2026-12-09 之前 decode 把 OPFVV/OPFVF 整族判**合法**，但
#   `openpif_vec_fp` 只是 FALU/MUL/FMA 切片（未接 FPU 的舍入/异常/fflags），
#   实测「合法但不产生结果」——软件拿到静默错值。现改为 `VEC_FP_READY=0`：
#   整族 cause 2 + mtval=编码，且**不得有任何架构副作用**。
#
# 判据：
#   F1  4 条代表编码（vfadd.vv / vfmul.vv / vfmerge.vfm / vfmv.v.f）逐条
#       ⇒ cause 2、mtval = 指令编码、mepc = 该指令本身。
#   F2  非法指令无副作用：陷前 `vmv.v.i v1,7`，四条陷阱之后 `vse32.v v1`
#       读回必须全 7（若退回「合法但不执行」，vfadd.vv 会写坏 v1）。
#   F3  同构建下整数向量仍可执行（vadd.vv 数据正确）——本族改动不波及整数向量。
#   F4  陷阱总数恰为 4（vsetvli / vmv/vse/vadd 都不得 trap）。
#
# 陷阱序列期望（共 4 笔）：cause 全 2，mtval = [F1 的四条编码]。
#
# @spec-ref RVV 1.0 §14（OPFVV/OPFVF）
# @spec-ref spec/ip/isa.md §2.6（向量：向量浮点 not-implemented）
# @spec-ref spec/ip/exceptions.md（cause 2 / mtval=指令编码）
# =============================================================================
  .include "ext_common.inc"

  .data
  .align 6
va:
  .word 1, 2, 3, 4
vb:
  .word 10, 20, 30, 40
vc:
  .zero 32
rec:                              # 每笔陷阱 {mcause, mtval, mepc}
  .zero 128

  .text
  .global main
main:
  csrc    mstatus, 8
  la      t0, m_handler
  csrw    mtvec, t0
  li      s1, 0                   # 陷阱计数

  li      t0, 4
  vsetvli t1, t0, e32, m1, ta, ma
  vmv.v.i v1, 7                   # v1 = [7,7,7,7]（F2 的基线）

  # ---- F1：整族代表编码 ⇒ cause 2 ----
f1_vfadd:
  .word   0x022190d7              # vfadd.vv  v1, v2, v3
f1_vfmul:
  .word   0x922190d7              # vfmul.vv  v1, v2, v3
f1_vfmerge:
  .word   0x5c2550d7              # vfmerge.vfm v1, v2, fa0, v0
f1_vfmv:
  .word   0x5e05d1d7              # vfmv.v.f  v3, fa1

  # ---- F2：v1 必须仍是 7（非法指令不得写向量寄存器）----
  la      s2, vc
  vse32.v v1, (s2)
  lw      t2, 0(s2)
  li      t3, 7
  bne     t2, t3, bad_side
  lw      t2, 4(s2)
  bne     t2, t3, bad_side
  lw      t2, 8(s2)
  bne     t2, t3, bad_side
  lw      t2, 12(s2)
  bne     t2, t3, bad_side

  # ---- F3：整数向量仍可执行（vadd.vv 1+10 / 4+40）----
  la      s0, va
  la      s3, vb
  li      t0, 4
  vsetvli t1, t0, e32, m1, ta, ma
  vle32.v v1, (s0)
  vle32.v v2, (s3)
  vadd.vv v3, v1, v2
  vse32.v v3, (s2)
  lw      t2, 0(s2)
  li      t3, 11
  bne     t2, t3, bad_int
  lw      t2, 12(s2)
  li      t3, 44
  bne     t2, t3, bad_int

  # ---- F4：陷阱序列（4 笔，cause 2，mtval=编码，mepc=本身）----
  li      t0, 4
  bne     s1, t0, bad_cnt
  la      s7, rec
  ld      t1, 0(s7)
  li      t2, 2
  bne     t1, t2, bad_cause
  ld      t1, 8(s7)
  li      t2, 0x022190d7
  bne     t1, t2, bad_tval
  ld      t1, 16(s7)
  la      t2, f1_vfadd
  bne     t1, t2, bad_mepc
  ld      t1, 24(s7)
  li      t2, 2
  bne     t1, t2, bad_cause
  ld      t1, 32(s7)
  li      t2, 0x922190d7
  bne     t1, t2, bad_tval
  ld      t1, 40(s7)
  la      t2, f1_vfmul
  bne     t1, t2, bad_mepc
  ld      t1, 48(s7)
  li      t2, 2
  bne     t1, t2, bad_cause
  ld      t1, 56(s7)
  li      t2, 0x5c2550d7
  bne     t1, t2, bad_tval
  ld      t1, 64(s7)
  la      t2, f1_vfmerge
  bne     t1, t2, bad_mepc
  ld      t1, 72(s7)
  li      t2, 2
  bne     t1, t2, bad_cause
  ld      t1, 80(s7)
  li      t2, 0x5e05d1d7
  bne     t1, t2, bad_tval
  ld      t1, 88(s7)
  la      t2, f1_vfmv
  bne     t1, t2, bad_mepc

  DONE

# ---- 陷阱处理：记录并跳过 4 B 故障指令（M 态同步异常）-------------------------
  .balign 64
m_handler:
  la      s7, rec
  slli    t0, s1, 1
  add     t0, t0, s1              # t0 = s1*3
  slli    t0, t0, 3               # t0 = s1*24
  add     t0, t0, s7
  csrr    t1, mcause
  sd      t1, 0(t0)
  csrr    t1, mtval
  sd      t1, 8(t0)
  csrr    t1, mepc
  sd      t1, 16(t0)
  addi    s1, s1, 1
  csrr    t1, mepc
  addi    t1, t1, 4
  csrw    mepc, t1
  mret

# ---- 失败分类 ----------------------------------------------------------------
bad_cnt:   FAILC 0x4e          # 'N' 陷阱笔数
bad_cause: FAILC 0x43          # 'C' cause 不是 2
bad_tval:  FAILC 0x54          # 'T' mtval 不是编码
bad_mepc:  FAILC 0x45          # 'E' mepc 不是故障指令
bad_side:  FAILC 0x53          # 'S' 非法指令产生了向量寄存器副作用
bad_int:   FAILC 0x49          # 'I' 整数向量回归
