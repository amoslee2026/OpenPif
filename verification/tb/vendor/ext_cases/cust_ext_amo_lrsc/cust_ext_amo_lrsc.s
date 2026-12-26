# cust_ext_amo_lrsc.s — A 扩展 LR/SC + MULHSU + C.NOP 缺口用例
#
# 目的
#   参考 TB 全量例的 ISA_AMO 用到了 SC.W，但没有退休 LR.W/LR.D/SC.D；MULHSU 与 C.NOP
#   也没有退休证据（见 reports/verification/isa_cov_baseline.md 的缺口表）。
#   本用例只补这些**矩阵缺口**，不重复 AMO/原子序列的其它组合。
#
# 覆盖点
#   LR.W + SC.W 成功（rd=0）并读回新值
#   LR.D + SC.D 成功
#   SC.D 无保留集（前一条 SC 已清除保留）⇒ rd=1（失败）
#   MULHSU：(-1 × 2) / (-2^63 × 2) / (0x1234…ef0 × 16) 的高 64 位
#   C.NOP：压缩 nop 退休（不改变任何状态）
#
# 期望结果
#   print 流 == "01234"；随后 PASS。
#
# ISA 依据
#   RV64A：Unpriv §8.2（LR/SC 对齐、成功/失败编码；单 hart 下顺序模型）
#   RV64M：Unpriv §7.1（MULHSU = 有符号 × 无符号高半）
#   RV64C：表 3.5 C.NOP
#   spec/design/iss_matrix_isa.md 的 LR.W/LR.D/SC.D/MULHS/C.NOP 行。
#
# 编译/运行：utils/run_vendor_ext.sh --cases cust_ext_amo_lrsc

  .include "ext_common.inc"

  .data
  .align 3
abuf:
  .dword 0, 0

  .text
  .global main
main:
  la      s0, abuf

#------------------------------ 0) LR.W / SC.W ------------------------------
  PRINTCH 0x30                    # '0'
  li      t0, 0x11223344
  sw      t0, 0(s0)
  lr.w    t1, (s0)
  li      t2, 0x55667788
  sc.w    t3, t2, (s0)
  bnez    t3, bad                 # 0 = 成功
  lw      t4, 0(s0)
  bne     t4, t2, bad

#------------------------------ 1) LR.D / SC.D ------------------------------
  PRINTCH 0x31                    # '1'
  li      t0, 0x0123456789abcdef
  sd      t0, 0(s0)
  lr.d    t1, (s0)
  li      t2, 0xfedcba9876543210
  sc.d    t3, t2, (s0)
  bnez    t3, bad
  ld      t4, 0(s0)
  bne     t4, t2, bad

#------------------------------ 2) SC.D 无保留集 -----------------------------
  PRINTCH 0x32                    # '2'
  li      t2, 0x1111
  sc.d    t3, t2, (s0)
  li      s3, 0x61
  beqz    t3, bad                 # 1 = 失败（上一笔 SC 已清保留）
  ld      t4, 0(s0)               # 失败不得写存储 ⇒ 仍是上一笔 SC.D 的值
  li      t5, 0xfedcba9876543210
  li      s3, 0x62
  bne     t4, t5, bad

#------------------------------ 3) MULHSU -----------------------------------
  PRINTCH 0x33                    # '3'
  li      t0, -1
  li      t1, 2
  mulhsu  t2, t0, t1
  li      t4, -1
  bne     t2, t4, bad

  li      t0, 0x8000000000000000  # -2^63
  li      t1, 2
  mulhsu  t2, t0, t1
  li      t4, -1                  # -2^64 的高 64 位 = 全 1
  bne     t2, t4, bad

  li      t0, 0x123456789abcdef0
  li      t1, 16
  mulhsu  t2, t0, t1
  li      t4, 1
  bne     t2, t4, bad

#------------------------------ 4) C.NOP ------------------------------------
  PRINTCH 0x34                    # '4'
  li      t0, 0x5a5a
  c.nop
  c.nop
  li      t1, 0x5a5a
  bne     t0, t1, bad

  DONE

bad:
  li      t0, 0x01fffff0
  sw      s3, 0(t0)
  FAILC 0x21                      # '!'
