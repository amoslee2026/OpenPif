# =============================================================================
# l2_evict.s — L2 组相联冲突淘汰（dirty 写回 + retag + 重新填充）
#
# 为什么需要它：`rtl/l2/openpif_l2.sv` 仍有 48 条 FSM 项 + 59 行未覆盖。
#   L2 = 1 MiB = 1024 set × 16 way × 64 B，**按整容量扫**在 VCS `-cm` 下周期不可接受
#   （每行 miss ≈ 30 拍，1 MiB 就要 3×10^5 拍）。本用例改用**同 set 冲突**：
#   同一 set 的相邻行地址相差 64 KB（1024 set × 64 B），所以
#      addr = base + set*64 + way*65536   (way = 0..16)
#   17 条就把 16 路占满并逼出一次淘汰（第 17 条挤掉 way0 的脏行 → 写回）。
#
# 做法（全部数据可验证）：
#   1) 对 64 个 set，各写 17 路（每路值 = set*32 + way）→ 每个 set 至少一次淘汰；
#   2) fence 后逐点回读全部 64×17 个位置（淘汰/写回不得丢数据）；
#   3) 再把 way0 重写一遍（此时它在 L2 里已被挤掉 → 重新填充 + 覆盖写）。
#
# 判据：任一回读不符 → FAILC；全过 → DONE。
#
# @spec-ref spec/ip/cache.md（L2 替换策略 / 脏行写回）
# =============================================================================
  .include "ext_common.inc"

  .equ NSET, 64
  .equ NWAY, 17                 # 16 路 + 1 次强制淘汰
  .equ SETSTRIDE, 64            # 同 set 内的相邻行
  .equ WAYSTRIDE, 65536         # 同一 set 的下一路（1024 × 64 B）

  .bss
  .align 12
evbuf:
  .zero 1310720                 # 64*64 + 17*65536 ≈ 1.25 MiB

  .text
  .global main
main:
  csrc    mstatus, 8
  la      s0, evbuf

  # ---- 1) 写 64 set × 17 way（每 set 至少一次淘汰）--------------------------
  li      s1, 0                 # set
1:
  li      s2, 0                 # way
2:
  slli    t0, s1, 6             # set * 64
  add     t0, t0, s0
  li      t1, WAYSTRIDE
  mul     t2, s2, t1
  add     t0, t0, t2            # + way * 65536
  slli    t3, s1, 5             # 值 = set*32 + way
  add     t3, t3, s2
  sd      t3, 0(t0)
  addi    s2, s2, 1
  li      t1, NWAY
  blt     s2, t1, 2b
  addi    s1, s1, 1
  li      t1, NSET
  blt     s1, t1, 1b
  fence

  # ---- 2) 全量回读 ---------------------------------------------------------
  li      s1, 0
3:
  li      s2, 0
4:
  slli    t0, s1, 6
  add     t0, t0, s0
  li      t1, WAYSTRIDE
  mul     t2, s2, t1
  add     t0, t0, t2
  ld      t3, 0(t0)
  slli    t4, s1, 5
  add     t4, t4, s2
  bne     t3, t4, bad_evict
  addi    s2, s2, 1
  li      t1, NWAY
  blt     s2, t1, 4b
  addi    s1, s1, 1
  li      t1, NSET
  blt     s1, t1, 3b

  # ---- 3) way0 重写（已被挤掉 → 重新填充 + 覆盖）---------------------------
  li      s1, 0
5:
  slli    t0, s1, 6
  add     t0, t0, s0
  li      t3, 0x7a7a
  add     t3, t3, s1
  sd      t3, 0(t0)
  addi    s1, s1, 1
  li      t1, NSET
  blt     s1, t1, 5b
  fence
  li      s1, 0
6:
  slli    t0, s1, 6
  add     t0, t0, s0
  ld      t3, 0(t0)
  li      t4, 0x7a7a
  add     t4, t4, s1
  bne     t3, t4, bad_refill
  addi    s1, s1, 1
  li      t1, NSET
  blt     s1, t1, 6b
  DONE

bad_evict:
  # 调试：打 set 与 way（各 8 个十六进制位）后退出
  mv      a0, s1
  mv      a1, s2
  mv      t5, a0
  li      t6, 28
7:  srl t4, t5, t6
  andi    t4, t4, 0xf
  li      t3, 0x30
  add     t4, t4, t3
  li      t3, 0x39
  ble     t4, t3, 6f
  addi    t4, t4, 7
6:  li      t3, 0x01fffff0
  sb      t4, 0(t3)
  addi    t6, t6, -4
  bgez    t6, 7b
  li      t4, 0x2c
  li      t3, 0x01fffff0
  sb      t4, 0(t3)
  mv      t5, a1
  li      t6, 28
5:  srl t4, t5, t6
  andi    t4, t4, 0xf
  li      t3, 0x30
  add     t4, t4, t3
  li      t3, 0x39
  ble     t4, t3, 4f
  addi    t4, t4, 7
4:  li      t3, 0x01fffff0
  sb      t4, 0(t3)
  addi    t6, t6, -4
  bgez    t6, 5b
  FAILC 0x45       # 'E'

bad_refill: FAILC 0x52       # 'R'
