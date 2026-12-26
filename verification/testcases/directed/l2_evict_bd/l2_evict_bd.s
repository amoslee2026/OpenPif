# =============================================================================
# l2_evict_bd.s — L2 满组淘汰的边界补充（18 路 / 整行写回 / 混合读写）
#
# 为什么单独一个用例：`l2_evict` 是最小复现（17 路 = 16 路 + 1 次强制淘汰），
#   本用例补三类边界：
#     · NWAY = 18 ⇒ 每个 set 至少两次淘汰（不是「刚好溢出一次」）；
#     · way0 写满 64 B（8 个 8 B 字各不同）⇒ 脏行写回必须回放**整行**，
#       只对首 16 B 的写模型（4 拍写同一窗口）在这里必红；
#     · 混合读写：逐 set「读 way0 → 写 way1 → 回读 way1 → 再读 way0」，
#       读与写之间只隔一条 fence，写回/回填/合并三条路径在同一个小窗口内交替。
#
# 地址：addr = base + set*64 + way*65536（同 L2 set，way 递增 tag），
#   L2 = 1024 set × 16 way × 64 B，way 跨度 = 1024 × 64 B = 64 KiB。
#   值：way0 的第 j 个字 = (set<<8) | (j<<4) | 0xa5；way>=1 = set*64 + way。
#
# 判据：任一回读不符 → FAILC（诊断串 = <set>,<phase>，phase 0xf0=全量回读、
#   0xf1/0xf2/0xf3 = 混合读写的第 1/2/3 次比较）；全过 → DONE。
#
# @spec-ref spec/ip/cache_mmu.md（L2 替换策略 / 脏行写回）
# =============================================================================
  .include "ext_common.inc"

  .equ NSET, 64
  .equ NWAY, 18                 # 16 路 + 2 次强制淘汰
  .equ WAYSTRIDE, 65536

  .bss
  .align 12
bdbuf:
  .zero 1310720                 # 64*64 + 18*65536 ≈ 1.18 MiB

  .text
  .global main
main:
  csrc    mstatus, 8
  la      s0, bdbuf

  # ---- 1) 写：way0 整行 8 个字，way1..17 各 1 个字 -------------------------
  li      s1, 0
1:
  slli    t0, s1, 6             # set*64
  add     t0, t0, s0            # addr(way0)
  li      s3, 0                 # j
2:
  slli    t4, s3, 4             # j<<4
  slli    t5, s1, 8             # set<<8
  add     t4, t4, t5
  li      t5, 0xa5
  add     t4, t4, t5            # 值 = (set<<8)|(j<<4)|0xa5
  slli    t6, s3, 3             # j*8
  add     t5, t0, t6
  sd      t4, 0(t5)
  addi    s3, s3, 1
  li      t5, 8
  blt     s3, t5, 2b

  li      s2, 1
3:
  slli    t0, s1, 6
  add     t0, t0, s0
  li      t1, WAYSTRIDE
  mul     t2, s2, t1
  add     t0, t0, t2
  slli    t3, s1, 6
  add     t3, t3, s2
  sd      t3, 0(t0)
  addi    s2, s2, 1
  li      t1, NWAY
  blt     s2, t1, 3b

  addi    s1, s1, 1
  li      t1, NSET
  blt     s1, t1, 1b
  fence

  # ---- 2) 全量回读（含两个被挤掉的行；way0 查整行）------------------------
  li      s1, 0
4:
  slli    t0, s1, 6
  add     t0, t0, s0
  li      s3, 0
5:
  slli    t4, s3, 4
  slli    t5, s1, 8
  add     t4, t4, t5
  li      t5, 0xa5
  add     t4, t4, t5
  slli    t6, s3, 3
  add     t5, t0, t6
  ld      t3, 0(t5)
  bne     t3, t4, bad_read
  addi    s3, s3, 1
  li      t5, 8
  blt     s3, t5, 5b

  li      s2, 1
6:
  slli    t0, s1, 6
  add     t0, t0, s0
  li      t1, WAYSTRIDE
  mul     t2, s2, t1
  add     t0, t0, t2
  ld      t3, 0(t0)
  slli    t4, s1, 6
  add     t4, t4, s2
  bne     t3, t4, bad_read
  addi    s2, s2, 1
  li      t1, NWAY
  blt     s2, t1, 6b

  addi    s1, s1, 1
  li      t1, NSET
  blt     s1, t1, 4b

  # ---- 3) 混合读写：读 way0 → 写 way1 → 回读 way1 → 再读 way0 -------------
  li      s1, 0
7:
  # 3a) way0 首字回读（way0 是写循环里最早被挤掉的一路）
  slli    t0, s1, 6
  add     t0, t0, s0
  ld      t3, 0(t0)
  slli    t4, s1, 8
  li      t5, 0xa5
  add     t4, t4, t5
  bne     t3, t4, bad_rw0
  # 3b) 覆盖写 way1 → 脏行；它此刻在不在 cache 里由替换顺序决定
  li      t6, WAYSTRIDE
  add     t0, t0, t6
  li      t3, 0x3c3c
  add     t3, t3, s1
  sd      t3, 0(t0)
  fence
  # 3c) 回读 way1
  slli    t0, s1, 6
  add     t0, t0, s0
  li      t6, WAYSTRIDE
  add     t0, t0, t6
  ld      t3, 0(t0)
  li      t4, 0x3c3c
  add     t4, t4, s1
  bne     t3, t4, bad_rw1
  # 3d) way1 的填充可能又挤掉 way0 ⇒ 再读一次 way0 首字
  slli    t0, s1, 6
  add     t0, t0, s0
  ld      t3, 0(t0)
  slli    t4, s1, 8
  li      t5, 0xa5
  add     t4, t4, t5
  bne     t3, t4, bad_rw2
  addi    s1, s1, 1
  li      t1, NSET
  blt     s1, t1, 7b
  DONE

bad_read:
  li      s2, 0xf0
  j       bad_common
bad_rw0:
  li      s2, 0xf1
  j       bad_common
bad_rw1:
  li      s2, 0xf2
  j       bad_common
bad_rw2:
  li      s2, 0xf3
  j       bad_common

  # 诊断：<set>,<phase> 各 8 位十六进制
bad_common:
  mv      t5, s1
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
  mv      t5, s2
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
