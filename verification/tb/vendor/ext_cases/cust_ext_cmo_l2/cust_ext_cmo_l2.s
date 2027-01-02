# cust_ext_cmo_l2.s — th.l2cache.* 整表 CMO 与 L1D/L2 写回交互用例
#
# 目的
#   现有 ext 用例只做 dcache/icache 的 CMO；`th.l2cache.call/iall/ciall`
#   （RTL I-594 的 L2 整表扫描引擎：B_SCAN、clean 写回、invalidate、RETAG）
#   在 core 级 TB 上没有退休证据。本用例在两条 L2 bank 上各造脏行，
#   依次走 clean-all / clean+invalidate-all / invalidate-all，并在每步后
#   从存储器读回校验数据完整性。
#
# 覆盖点
#   0) 三条脏行（跨 bank0/bank1）→ l2cache.call（clean all，行保留）
#   1) 改写 → l2cache.ciall（clean all + invalidate all）→ 读回新值
#   2) 改写 → l2cache.ciall → l2cache.iall（invalidate all，不写回）
#   3) 改写 → dcache.cpa（按行 clean，含 L2）+ l2cache.iall
#   4) icache.ipa（按 PA 行失效）后调用该行代码，验证取指仍正确
#
# 期望结果
#   print 流 == "01234"；随后 PASS。
#
# ISA 依据
#   spec/ip/isa.md §2.10（XTheadCmo 21 条编码与门控）；手册 R3S1 §18.4；
#   rtl/decode/openpif_decode_pkg.sv 的 l2cache 子操作映射（I-594）；
#   rtl/l2/openpif_l2.sv 的整表扫描引擎（B_CMO/B_SCAN）。
#
# 编译/运行：utils/run_vendor_ext.sh --cases cust_ext_cmo_l2

  .include "ext_common.inc"

  .macro TH_CMO op
    .word (0x0b | ((\op) << 20))
  .endm
  .macro TH_CMO_RS1 op, rs1
    .word (0x0b | ((\rs1) << 15) | ((\op) << 20))
  .endm

  .equ C_L2CACHE_CALL,  0x015
  .equ C_L2CACHE_IALL,  0x016
  .equ C_L2CACHE_CIALL, 0x017
  .equ C_DCACHE_CPA,    0x029
  .equ C_DCACHE_IPA,    0x02a
  .equ C_ICACHE_IPA,    0x038

  .data
  .align 6
dbuf:
  .space 256

  .text
  .global main
main:
  la      s0, dbuf

#---------------------- 0) clean-all（行保留） -------------------------------
  PRINTCH 0x30
  li      s8, 0x1111222233334444
  sd      s8, 0(s0)
  li      s8, 0x5555666677778888
  sd      s8, 64(s0)
  li      s8, 0x9999aaaabbbbcccc
  sd      s8, 128(s0)
  TH_CMO  C_L2CACHE_CALL
  # 掉 L1D 副本，读回只能来自 L2（call 不失效 L2 行）
  addi    s9, s0, 64
  addi    s10, s0, 128
  TH_CMO_RS1 C_DCACHE_IPA, 8      # s0
  TH_CMO_RS1 C_DCACHE_IPA, 25     # s9
  TH_CMO_RS1 C_DCACHE_IPA, 26     # s10
  ld      s11, 0(s0)
  li      s3, 0x1111222233334444
  bne     s11, s3, bad
  ld      s11, 0(s9)
  li      s3, 0x5555666677778888
  bne     s11, s3, bad
  ld      s11, 0(s10)
  li      s3, 0x9999aaaabbbbcccc
  bne     s11, s3, bad

#---------------------- 1) clean+invalidate-all -----------------------------
  PRINTCH 0x31
  li      s8, 0x0000111122223333
  sd      s8, 0(s0)
  li      s8, 0x4444555566667777
  sd      s8, 64(s0)
  li      s8, 0x88889999aaaabbbb
  sd      s8, 128(s0)
  TH_CMO  C_L2CACHE_CIALL
  TH_CMO_RS1 C_DCACHE_IPA, 8
  TH_CMO_RS1 C_DCACHE_IPA, 25
  TH_CMO_RS1 C_DCACHE_IPA, 26
  ld      s11, 0(s0)
  li      s3, 0x0000111122223333
  bne     s11, s3, bad
  ld      s11, 0(s9)
  li      s3, 0x4444555566667777
  bne     s11, s3, bad
  ld      s11, 0(s10)
  li      s3, 0x88889999aaaabbbb
  bne     s11, s3, bad

#---------------------- 2) invalidate-all（先 clean 再丢） ------------------
  PRINTCH 0x32
  li      s8, 0xdeadbeefcafef00d
  sd      s8, 64(s0)
  TH_CMO  C_L2CACHE_CIALL          # 保证脏数据已写回
  TH_CMO  C_L2CACHE_IALL           # 丢弃全部行（无脏数据，合法）
  TH_CMO_RS1 C_DCACHE_IPA, 25
  ld      s11, 0(s9)
  li      s3, 0xdeadbeefcafef00d
  bne     s11, s3, bad

#---------------------- 3) 按行 clean（含 L2）+ 整表失效 --------------------
  PRINTCH 0x33
  li      s8, 0x1020304050607080
  sd      s8, 128(s0)
  TH_CMO_RS1 C_DCACHE_CPA, 26      # 单行 clean：脏数据落存储器
  TH_CMO  C_L2CACHE_IALL
  TH_CMO_RS1 C_DCACHE_IPA, 26
  ld      s11, 0(s10)
  li      s3, 0x1020304050607080
  bne     s11, s3, bad

#---------------------- 4) icache.ipa + 取指 ---------------------------------
  PRINTCH 0x34
  la      s4, l2_leaf
  TH_CMO_RS1 C_ICACHE_IPA, 29      # s4 = l2_leaf
  fence.i
  jal     s5, l2_leaf
  li      s3, 0x5a5a
  bne     s5, s3, bad

  DONE

  .align 2
l2_leaf:
  li      a0, 0x5a5a
  ret

bad:
  FAILC   0x21
