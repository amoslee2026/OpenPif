# =============================================================================
# bpu_recovery.s — 分支预测器误预测恢复 / 间接跳转 / RAS 深栈 / load-use 分支竞争
#
# 为什么需要它：round-1 之后 `rtl/rename/openpif_rename_top.sv`（branch 15）、
#   `rtl/frontend/*`、`rtl/bpu/*`、`rtl/core/openpif_flush_ctrl.sv` 仍有未覆盖分支——
#   ACT/官方语料的分支流都很规整（循环边界恒定），不会反复打"预测错→冲刷→重取"。
#
# 做法（判据全部是数据可验证的常量）：
#   1) 伪随机条件分支 256 次：xorshift64 的 bit0，方向不可预测；
#   2) 间接跳转 64 次：目标地址从内存表取（数据依赖），3 个目标轮转；
#   3) 递归 8 层（RAS push/pop 配对）：每层 +3 ⇒ 结果必须 == 24；
#   4) 分支紧跟 load（load-use + 预测竞争）128 次：奇偶 2/1 累加 ⇒ 192。
#   5) 伪随机分支的 taken 次数必须落在 [96,160]（256 次里约一半）。
#
# 判据：任一不符 → FAILC <char>；全过 → DONE。
#
# @spec-ref spec/design/mas_bpu.md（BTB/RAS/TAGE 与 mispredict 恢复）
# @spec-ref spec/design/mas_frontend.md（flush 与重定向）
# =============================================================================
  .include "ext_common.inc"

  .equ NLOOP, 256

  .data
  .align 6
acc:
  .dword 0
tbl:
  .dword tgt0, tgt1, tgt2

  .text

# --- 递归 8 层：每层 +3，返回后不再加（结果 = 24）-----------------------------
rec_fn:
  beqz    a1, 1f
  addi    sp, sp, -16
  sd      ra, 8(sp)
  sd      a1, 0(sp)
  addi    a0, a0, 3
  addi    a1, a1, -1
  jal     rec_fn
  ld      a1, 0(sp)
  ld      ra, 8(sp)
  addi    sp, sp, 16
1:
  ret

  .global main
main:
  csrc    mstatus, 8

# ---- 1) 伪随机条件分支 -----------------------------------------------------
  li      s1, 0
  li      s3, 0
  li      s4, 0x2545f4914f6cdd1d   # xorshift64 固定种子（方向序列确定且近似均匀）
1:
  slli    t0, s4, 13
  xor     s4, s4, t0
  srli    t0, s4, 7
  xor     s4, s4, t0
  slli    t0, s4, 17
  xor     s4, s4, t0
  andi    t0, s4, 1            # 0/1
  beqz    t0, 2f
  addi    s3, s3, 1
2:
  addi    s1, s1, 1
  li      t1, NLOOP
  blt     s1, t1, 1b
  li      t1, 96
  blt     s3, t1, bad_rand
  li      t1, 160
  blt     t1, s3, bad_rand

# ---- 2) 间接跳转（目标从内存表取，BTB 学到 3 个交替目标）--------------------
  li      s1, 0
  li      s2, 0
3:
  li      t2, 3
  remu    t0, s1, t2
  slli    t0, t0, 3
  la      t1, tbl
  add     t1, t1, t0
  ld      t1, 0(t1)
  jr      t1

tgt0:
  addi    s2, s2, 1
  j       4f
tgt1:
  addi    s2, s2, 2
  j       4f
tgt2:
  addi    s2, s2, 3
4:
  addi    s1, s1, 1
  li      t2, 64
  blt     s1, t2, 3b
  # 64 次轮转：22 次 tgt0(1) + 21 次 tgt1(2) + 21 次 tgt2(3) = 22+42+63 = 127
  li      t1, 127
  bne     s2, t1, bad_ind

# ---- 3) 递归 8 层（RAS）----------------------------------------------------
  li      a0, 0
  li      a1, 8
  jal     rec_fn
  li      t1, 24
  bne     a0, t1, bad_ras

# ---- 4) 分支紧跟 load（load-use + 预测竞争）--------------------------------
  li      s1, 0
  li      s2, 0
5:
  la      t0, acc
  ld      t0, 0(t0)            # 每次 load 同一地址（命中）+ 依赖分支
  andi    t1, s1, 1
  bnez    t1, 6f
  addi    s2, s2, 2
  j       7f
6:
  addi    s2, s2, 1
7:
  addi    s1, s1, 1
  li      t1, 128
  blt     s1, t1, 5b
  li      t1, 192
  bne     s2, t1, bad_ldbranch
  DONE

bad_rand:      FAILC 0x42    # 'B'
bad_ind:       FAILC 0x49    # 'I'
bad_ras:       FAILC 0x52    # 'R'
bad_ldbranch:  FAILC 0x4c    # 'L'
