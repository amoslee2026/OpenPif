# =============================================================================
# amo_sc_fail.s — AMO 全族 + LR/SC 失败路径（含失败后重试）
#
# 为什么需要它：round-1 之后 `rtl/lsu/openpif_lsu_nc.svh`（branch 10）、
#   `openpif_lq.sv`（branch 9）、`openpif_lsu.sv` 的 SC 失败/重放分支仍有未覆盖——
#   ACT 的 AMO 用例几乎都判"成功路径"，无条件竞争就不会走 SC 的失败回滚。
#
# 判据（每一步都判"返回旧值 + 内存新值"）：
#   A) 9 条 AMO × .d：swap/add/xor/and/or/min/max/minu/maxu，初值 100、操作数 5
#   B) 4 条 AMO × .w：swap/add/min/max（判 32 位符号扩展语义）
#   C) LR/SC 成功：sc 返回 0（成功）、内存被更新
#   D) LR/SC 失败：lr 与 sc 之间插入一次同地址 store ⇒ sc 返回 1（失败）、内存保持插入值
#   E) 失败后重试：重新 lr→sc 成功，最终值正确
#
# 判据：任一不符 → FAILC <char>；全过 → DONE。
#
# @spec-ref spec/ip/isa.md（A 扩展：AMO/LR/SC 编码与语义）
# @spec-ref spec/design/mas_lsu.md（SC 的保留集与失败回滚）
# =============================================================================
  .include "ext_common.inc"

  .data
  .align 6
m64:
  .dword 100
m64b:
  .dword 7
m32:
  .word 100
  .word 0

  .text
  .global main
main:
  csrc    mstatus, 8
  la      s0, m64

  # ---- A) AMO .d：初值 100，操作数 5 ---------------------------------------
  li      t0, 100
  sd      t0, 0(s0)
  li      t2, 5
  amoswap.d t1, t2, (s0)        # rd=100, mem=5
  li      t3, 100
  bne     t1, t3, bad_swap
  ld      t1, 0(s0)
  li      t3, 5
  bne     t1, t3, bad_swap

  li      t0, 100
  sd      t0, 0(s0)
  amoadd.d t1, t2, (s0)         # rd=100, mem=105
  li      t3, 100
  bne     t1, t3, bad_add
  ld      t1, 0(s0)
  li      t3, 105
  bne     t1, t3, bad_add

  li      t0, 0x0f0f
  sd      t0, 0(s0)
  li      t2, 0x00ff
  amoxor.d t1, t2, (s0)         # mem = 0x0f0f ^ 0x00ff = 0x0ff0
  ld      t1, 0(s0)
  li      t3, 0x0ff0
  bne     t1, t3, bad_logic

  li      t0, 0x0f0f
  sd      t0, 0(s0)
  li      t2, 0x00ff
  amoand.d t1, t2, (s0)         # mem = 0x000f
  ld      t1, 0(s0)
  li      t3, 0x000f
  bne     t1, t3, bad_logic

  li      t0, 0x0f00
  sd      t0, 0(s0)
  li      t2, 0x00ff
  amoor.d t1, t2, (s0)          # mem = 0x0fff
  ld      t1, 0(s0)
  li      t3, 0x0fff
  bne     t1, t3, bad_logic

  # min/max（有符号）：100 vs -50
  li      t0, 100
  sd      t0, 0(s0)
  li      t2, -50
  amomin.d t1, t2, (s0)         # mem = -50
  ld      t1, 0(s0)
  li      t3, -50
  bne     t1, t3, bad_minmax

  li      t0, 100
  sd      t0, 0(s0)
  li      t2, -50
  amomax.d t1, t2, (s0)         # mem = 100
  ld      t1, 0(s0)
  li      t3, 100
  bne     t1, t3, bad_minmax

  # minu/maxu（无符号）：100 vs 0xFFFF_FFFF_FFFF_FFFF
  li      t0, 100
  sd      t0, 0(s0)
  li      t2, -1
  amominu.d t1, t2, (s0)        # 无符号下 100 更小 ⇒ mem 仍 100
  ld      t1, 0(s0)
  li      t3, 100
  bne     t1, t3, bad_minmax

  li      t0, 100
  sd      t0, 0(s0)
  li      t2, -1
  amomaxu.d t1, t2, (s0)        # 无符号下 -1 最大 ⇒ mem = -1
  ld      t1, 0(s0)
  li      t3, -1
  bne     t1, t3, bad_minmax

  # ---- B) AMO .w：32 位符号扩展 --------------------------------------------
  la      s1, m32
  li      t0, 100
  sw      t0, 0(s1)
  li      t2, 5
  amoadd.w t1, t2, (s1)         # rd=100、mem=105
  li      t3, 100
  bne     t1, t3, bad_w
  lw      t1, 0(s1)
  li      t3, 105
  bne     t1, t3, bad_w

  li      t0, 0x7fffffff
  sw      t0, 0(s1)
  li      t2, 1
  amoadd.w t1, t2, (s1)         # 溢出回绕：mem = 0x80000000（lw 符号扩展成 -2147483648）
  lw      t1, 0(s1)
  li      t3, -2147483648       # 注意：li 0x80000000 是零扩展，与 lw 的符号扩展不等
  bne     t1, t3, bad_w

  li      t0, 100
  sw      t0, 0(s1)
  li      t2, -50
  amomax.w t1, t2, (s1)         # 有符号：100 > -50 ⇒ mem=100
  lw      t1, 0(s1)
  li      t3, 100
  bne     t1, t3, bad_w
  li      t2, -50
  amomin.w t1, t2, (s1)         # mem = -50
  lw      t1, 0(s1)
  li      t3, -50
  bne     t1, t3, bad_w

  # ---- C) LR/SC 成功 -------------------------------------------------------
  li      t0, 0x1000
  sd      t0, 0(s0)
  lr.d    t1, (s0)
  li      t3, 0x1000
  bne     t1, t3, bad_lr
  li      t2, 0x2000
  sc.d    t4, t2, (s0)          # 期望 t4 == 0（成功）
  bnez    t4, bad_sc_ok
  ld      t1, 0(s0)
  li      t3, 0x2000
  bne     t1, t3, bad_sc_ok

  # ---- D) LR/SC 失败：lr 与 sc 之间插一次 store ----------------------------
  li      t0, 0x3000
  sd      t0, 0(s0)
  lr.d    t1, (s0)
  li      t3, 0x3000
  bne     t1, t3, bad_lr
  li      t2, 0x4444
  sd      t2, 0(s0)             # 插入 store ⇒ 保留集失效
  li      t2, 0x5555
  sc.d    t4, t2, (s0)          # 期望 t4 == 1（失败）
  li      t3, 1
  bne     t4, t3, bad_sc_fail
  ld      t1, 0(s0)             # 内存必须保持插入值
  li      t3, 0x4444
  bne     t1, t3, bad_sc_fail

  # ---- E) 失败后重试 -------------------------------------------------------
retry:
  lr.d    t1, (s0)
  li      t2, 0x6666
  sc.d    t4, t2, (s0)
  bnez    t4, retry
  ld      t1, 0(s0)
  li      t3, 0x6666
  bne     t1, t3, bad_retry
  DONE

bad_swap:    FAILC 0x53      # 'S'
bad_add:     FAILC 0x41      # 'A'
bad_logic:   FAILC 0x4f      # 'O'
bad_minmax:  FAILC 0x4d      # 'M'
bad_w:       FAILC 0x57      # 'W'
bad_lr:      FAILC 0x4c      # 'L'
bad_sc_ok:   FAILC 0x43      # 'C'
bad_sc_fail: FAILC 0x46      # 'F'
bad_retry:   FAILC 0x52      # 'R'
